//! Goroutines that sleep, and others that use TCP without a thread for each of them: some have
//! deadlines, and some files are closed while goroutines use them.
//! main PROCESSORS

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime");
const abi = runtime.abi;
const goroutine = runtime.goroutine;
const scheduler = runtime.scheduler;
const c = std.c;
const assert = std.debug.assert;

/// As in runtime/entry.zig.
pub const std_options: std.Options = .{ .signal_stack_size = null };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // A lost goroutine does not always look like a deadlock.
    _ = c.alarm(300);
    scheduler.start(.{
        .processors = try std.fmt.parseInt(usize, args[1], 10),
        .stack_size = abi.stack_size.default,
        .first_stack_size = abi.stack_size.default,
    }, &run, null);
}

fn run(_: ?*anyopaque) void {
    scheduler.zgo_end_init();
    useSleepers();
    for (0..rounds) |_| useSockets();
    // All descriptors are free again, so this finds nobody who waits.
    assert(runtime.netpoll.waiters.load(.monotonic) == 0);
    std.process.exit(0);
}

const Group = struct {
    left: std.atomic.Value(usize) = .init(0),

    fn spawn(g: *Group, function: *const fn (?*anyopaque) void, argument: ?*anyopaque) void {
        _ = g.left.fetchAdd(1, .monotonic);
        scheduler.spawn(function, argument, 0);
    }

    fn end(g: *Group) void {
        _ = g.left.fetchSub(1, .release);
    }

    fn wait(g: *Group) void {
        while (g.left.load(.acquire) > 0) zgo_sleep(std.time.ns_per_ms / 2);
    }
};

const ms = std.time.ns_per_ms;

extern fn zgo_sleep(nanoseconds: i64) callconv(.c) void;
extern fn zgo_nanotime() callconv(.c) i64;

// Sleepers.

var sleepers: Group = .{};
var asleep: std.atomic.Value(usize) = .init(0);

fn useSleepers() void {
    const few = sleepMany(100);
    const many = sleepMany(10_000);
    std.debug.print("{d} threads while 100 goroutines sleep, {d} while 10,000 do\n", .{ few, many });
    // Each processor can have needed its thread until now, and some wait for another one.
    if (many > few and many > 2 * scheduler.zgo_set_processors(0) + 3) fail("sleeping goroutines need threads", .{});
}

/// Returns how many threads there are while all sleep.
fn sleepMany(count: usize) usize {
    asleep.store(0, .monotonic);
    const begin = zgo_nanotime();
    for (0..count) |_| sleepers.spawn(&sleepALittle, null);
    while (asleep.load(.monotonic) < count) scheduler.yield();
    zgo_sleep(20 * ms);
    const threads = countThreads();
    sleepers.wait();
    // ThreadSanitizer needs much longer, but one after the other they would sleep for minutes.
    assert(zgo_nanotime() - begin >= 100 * ms);
    return threads;
}

fn sleepALittle(_: ?*anyopaque) void {
    var random = ownRandom();
    const time = random.random().intRangeAtMost(i64, 100 * ms, 200 * ms);
    const begin = zgo_nanotime();
    _ = asleep.fetchAdd(1, .monotonic);
    zgo_sleep(time);
    if (zgo_nanotime() - begin < time) fail("a goroutine has slept for less than {d} ns", .{time});
    sleepers.end();
}

fn countThreads() usize {
    if (builtin.target.os.tag == .linux) {
        const dir = c.opendir("/proc/self/task") orelse fail("no list of threads", .{});
        defer _ = c.closedir(dir);
        var count: usize = 0;
        while (c.readdir(dir)) |entry| count += @intFromBool(entry.name[0] != '.');
        return count;
    }
    var threads: c.mach_port_array_t = undefined;
    var count: c.mach_msg_type_number_t = undefined;
    assert(c.task_threads(c.mach_task_self(), &threads, &count) == 0);
    return count;
}

// Sockets.

const rounds = 5;
const connections = 40;
const bytes = 300_000;

const Descriptor = opaque {
    extern fn zgo_poll_start() callconv(.c) void;
    extern fn zgo_poll_open(fd: u64, errno: *i64) callconv(.c) ?*Descriptor;
    extern fn zgo_poll_close(d: *Descriptor) callconv(.c) void;
    extern fn zgo_poll_reset(d: *Descriptor, mode: i64) callconv(.c) Outcome;
    extern fn zgo_poll_wait(d: *Descriptor, mode: i64) callconv(.c) Outcome;
    extern fn zgo_poll_set_deadline(d: *Descriptor, nanoseconds: i64, mode: i64) callconv(.c) void;
    extern fn zgo_poll_unblock(d: *Descriptor) callconv(.c) void;
};

const Outcome = enum(i64) { ready, closing, timeout, not_pollable };

/// What package internal/poll does for a file.
const File = struct {
    fd: c.fd_t,
    descriptor: *Descriptor,
    /// Those that use it, and one until it is closed. The last one closes the file.
    users: std.atomic.Value(u32) = .init(1),

    const Error = error{ Closing, Timeout, Disconnected };

    fn open(fd: c.fd_t) File {
        if (fd < 0) fail("a socket: {t}", .{c.errno(fd)});
        assert(c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(c.O{ .ACCMODE = .RDWR, .NONBLOCK = true }))) == 0);
        var errno: i64 = undefined;
        const d = Descriptor.zgo_poll_open(@intCast(fd), &errno) orelse fail("cannot wait for a socket: {d}", .{errno});
        return .{ .fd = fd, .descriptor = d };
    }

    /// Returns whether the file is not closed yet.
    fn use(file: *File) bool {
        var users = file.users.load(.monotonic);
        while (users & closed == 0) users = file.users.cmpxchgWeak(users, users + 1, .acquire, .monotonic) orelse return true;
        return false;
    }

    fn leave(file: *File) void {
        if (file.users.fetchSub(1, .acq_rel) & ~closed != 1) return;
        file.descriptor.zgo_poll_close();
        assert(c.close(file.fd) == 0);
    }

    const closed: u32 = 1 << 31;

    fn close(file: *File) void {
        assert(file.users.fetchOr(closed, .acquire) & closed == 0);
        file.descriptor.zgo_poll_unblock();
        file.leave();
    }

    /// Calls the function of the system until it does not have to wait.
    fn tryUntilReady(file: *File, mode: u8, comptime call: anytype, args: anytype) Error!usize {
        if (!file.use()) return error.Closing;
        defer file.leave();
        try check(file.descriptor.zgo_poll_reset(mode));
        while (true) {
            const result = @call(.auto, call, .{file.fd} ++ args);
            if (result >= 0) return @intCast(result);
            switch (c.errno(result)) {
                .AGAIN => try check(file.descriptor.zgo_poll_wait(mode)),
                .INTR, .CONNABORTED => {},
                .CONNRESET, .PIPE => return error.Disconnected,
                else => |e| fail("a system call: {t}", .{e}),
            }
        }
    }

    fn check(outcome: Outcome) Error!void {
        return switch (outcome) {
            .ready => {},
            .closing => error.Closing,
            .timeout => error.Timeout,
            .not_pollable => fail("a file cannot be waited for any more", .{}),
        };
    }

    fn read(file: *File, buffer: []u8) Error!usize {
        return file.tryUntilReady('r', c.read, .{ buffer.ptr, buffer.len });
    }

    fn write(file: *File, text: []const u8) Error!void {
        var left = text;
        while (left.len > 0) left = left[try file.tryUntilReady('w', c.write, .{ left.ptr, left.len })..];
    }

    fn setDeadline(file: *File, nanoseconds: i64, mode: i64) void {
        file.descriptor.zgo_poll_set_deadline(nanoseconds, mode);
    }
};

/// What is different for a connection.
const Kind = enum { plain, short_deadlines, changed_deadlines, closed };

const Connection = struct {
    kind: Kind,
    client: File,
    server: File,
    timeouts: std.atomic.Value(u32) = .init(0),

    /// Sends back what it gets.
    fn serve(argument: ?*anyopaque) void {
        const connection: *Connection = @ptrCast(@alignCast(argument));
        defer group.end();
        defer connection.server.close();
        var buffer: [10_000]u8 = undefined;
        while (true) {
            const len = connection.server.read(&buffer) catch |e| return connection.mustBeClosed(e);
            if (len == 0) return;
            connection.server.write(buffer[0..len]) catch |e| return connection.mustBeClosed(e);
        }
    }

    fn mustBeClosed(connection: *const Connection, e: File.Error) void {
        if (connection.kind != .closed or e == error.Timeout) fail("a connection that is {t} ended: {t}", .{ connection.kind, e });
    }

    fn send(argument: ?*anyopaque) void {
        const connection: *Connection = @ptrCast(@alignCast(argument));
        defer group.end();
        var random = ownRandom();
        var buffer: [20_000]u8 = undefined;
        var sent: usize = 0;
        while (sent < bytes) {
            const len = @min(random.random().intRangeAtMost(usize, 1, buffer.len), bytes - sent);
            for (buffer[0..len], sent..) |*byte, i| byte.* = byteAt(i);
            connection.client.write(buffer[0..len]) catch |e| return connection.mustBeClosed(e);
            sent += len;
            if (random.random().uintLessThan(u32, 4) == 0) zgo_sleep(random.random().intRangeAtMost(i64, 1, 2 * ms));
            // On a slow machine there can be something to read each time that a deadline is over.
            if (sent < bytes and bytes - sent <= buffer.len) switch (connection.kind) {
                .short_deadlines, .changed_deadlines => while (connection.timeouts.load(.monotonic) == 0) zgo_sleep(ms),
                .plain, .closed => {},
            };
        }
    }

    fn receive(argument: ?*anyopaque) void {
        const connection: *Connection = @ptrCast(@alignCast(argument));
        defer group.end();
        defer if (connection.kind != .closed) connection.client.close();
        var buffer: [7_000]u8 = undefined;
        var received: usize = 0;
        while (received < bytes) {
            if (connection.kind == .short_deadlines) connection.client.setDeadline(ms / 4, 'r');
            const len = connection.client.read(&buffer) catch |e| {
                if (e != error.Timeout or connection.kind == .closed or connection.kind == .plain) return connection.mustBeClosed(e);
                _ = connection.timeouts.fetchAdd(1, .monotonic);
                connection.client.setDeadline(0, 'r');
                continue;
            };
            if (len == 0) return connection.mustBeClosed(error.Disconnected);
            for (buffer[0..len], received..) |byte, i| if (byte != byteAt(i)) fail("byte {d} is wrong", .{i});
            received += len;
        }
    }

    /// Changes or closes a file that others use.
    fn disturb(argument: ?*anyopaque) void {
        const connection: *Connection = @ptrCast(@alignCast(argument));
        defer group.end();
        var random = ownRandom();
        if (connection.kind == .closed) {
            zgo_sleep(random.random().intRangeAtMost(i64, 0, 20 * ms));
            return connection.client.close();
        }
        for (0..100) |_| {
            if (!connection.client.use()) return;
            defer connection.client.leave();
            // The one in the past is over at once.
            connection.client.setDeadline(random.random().intRangeAtMost(i64, -ms, ms), 'r');
            // No deadline for a write is ever over.
            connection.client.setDeadline(random.random().intRangeAtMost(i64, 100_000 * ms, 200_000 * ms), 'w');
            zgo_sleep(ms / 10);
        }
    }
};

fn byteAt(i: usize) u8 {
    return @truncate(i *% 31 +% i / 256);
}

var group: Group = .{};

fn useSockets() void {
    Descriptor.zgo_poll_start();
    var listener: File = .open(c.socket(c.AF.INET, c.SOCK.STREAM, 0));
    var address: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    var size: c.socklen_t = @sizeOf(c.sockaddr.in);
    assert(c.bind(listener.fd, @ptrCast(&address), size) == 0);
    assert(c.getsockname(listener.fd, @ptrCast(&address), &size) == 0);
    assert(c.listen(listener.fd, connections) == 0);

    // Nobody connects.
    listener.setDeadline(2 * ms, 'r');
    if (accept(&listener)) |_| unreachable else |e| assert(e == error.Timeout);
    if (accept(&listener)) |_| unreachable else |e| assert(e == error.Timeout);
    listener.setDeadline(0, 'r' + 'w');

    const all = std.heap.page_allocator.alloc(Connection, connections) catch unreachable;
    defer std.heap.page_allocator.free(all);
    for (all, 0..) |*connection, i| {
        // The listener has room for it, so this does not wait.
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
        if (c.connect(fd, @ptrCast(&address), size) != 0) fail("cannot connect", .{});
        connection.* = .{
            .kind = @fromBackingInt(@intCast(i % @typeInfo(Kind).@"enum".field_names.len)),
            .client = .open(fd),
            .server = .open(@intCast(accept(&listener) catch unreachable)),
        };
    }
    for (all) |*connection| {
        group.spawn(&Connection.serve, connection);
        group.spawn(&Connection.receive, connection);
        group.spawn(&Connection.send, connection);
        if (connection.kind == .changed_deadlines or connection.kind == .closed) group.spawn(&Connection.disturb, connection);
    }
    // It is closed while a goroutine waits for it.
    group.spawn(&acceptUntilClosed, &listener);
    zgo_sleep(ms);
    listener.close();
    group.wait();
    for (all) |*connection| switch (connection.kind) {
        .short_deadlines, .changed_deadlines => if (connection.timeouts.load(.monotonic) == 0) fail("no deadline was over", .{}),
        .plain, .closed => {},
    };
}

fn accept(listener: *File) File.Error!usize {
    return listener.tryUntilReady('r', c.accept, .{ null, null });
}

fn acceptUntilClosed(listener: ?*anyopaque) void {
    if (accept(@ptrCast(@alignCast(listener)))) |_| unreachable else |e| assert(e == error.Closing);
    group.end();
}

fn ownRandom() std.Random.Xoroshiro128 {
    return .init(goroutine.current().?.id);
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}
