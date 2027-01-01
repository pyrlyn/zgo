//! Goroutines that wait in calls of the system, while others go on.
//! main PROCESSORS

const std = @import("std");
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
    processors = try std.fmt.parseInt(usize, args[1], 10);
    // A lost goroutine does not always look like a deadlock.
    _ = c.alarm(300);
    scheduler.start(.{
        .processors = processors,
        .stack_size = abi.stack_size.default,
        .first_stack_size = abi.stack_size.default,
    }, &run, null);
}

var processors: usize = undefined;

extern fn zgo_sleep(nanoseconds: i64) callconv(.c) void;
extern fn zgo_lock_thread() callconv(.c) void;
extern fn zgo_unlock_thread() callconv(.c) void;

fn run(_: ?*anyopaque) void {
    scheduler.zgo_end_init();
    for ([_]*const fn () void{ &scheduler.beginCall, &scheduler.beginWaitingCall }) |begin| {
        for (0..20) |_| waitForPipes(begin);
    }
    mixCalls();
    waitAlone();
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
        while (g.left.load(.acquire) > 0) scheduler.yield();
    }
};

const Pipe = struct {
    ends: [2]c.fd_t,
    begin: *const fn () void,

    fn open(begin: *const fn () void) Pipe {
        var p: Pipe = .{ .ends = undefined, .begin = begin };
        assert(c.pipe(&p.ends) == 0);
        return p;
    }

    fn close(p: *const Pipe) void {
        for (p.ends) |end| assert(c.close(end) == 0);
    }

    fn read(p: *const Pipe) u8 {
        var byte: [1]u8 = undefined;
        p.begin();
        const len = c.read(p.ends[0], &byte, 1);
        scheduler.endCall();
        assert(len == 1);
        return byte[0];
    }

    fn write(p: *const Pipe, byte: u8) void {
        scheduler.beginCall();
        const len = c.write(p.ends[1], &.{byte}, 1);
        scheduler.endCall();
        assert(len == 1);
    }
};

// More goroutines wait than there are processors.

var waiting: std.atomic.Value(usize) = .init(0);
var readers: Group = .{};
var workers: Group = .{};

fn waitForPipes(begin: *const fn () void) void {
    const all = std.heap.page_allocator.alloc(Pipe, processors + 10) catch unreachable;
    defer std.heap.page_allocator.free(all);
    for (all) |*pipe| pipe.* = .open(begin);
    waiting.store(0, .monotonic);
    for (all) |*pipe| readers.spawn(&readOne, pipe);
    while (waiting.load(.monotonic) < all.len) scheduler.yield();
    // All of them need a thread of their own now, and these still run.
    for (0..100) |_| workers.spawn(&work, null);
    workers.wait();
    assert(readers.left.load(.monotonic) == all.len);
    for (all) |*pipe| pipe.write(7);
    readers.wait();
    for (all) |*pipe| pipe.close();
}

fn readOne(argument: ?*anyopaque) void {
    const pipe: *const Pipe = @ptrCast(@alignCast(argument));
    _ = waiting.fetchAdd(1, .monotonic);
    assert(pipe.read() == 7);
    readers.end();
}

fn work(_: ?*anyopaque) void {
    for (0..10) |_| scheduler.yield();
    workers.end();
}

// Calls of any length, in goroutines that also use the heap, sleep and keep their threads.

fn mixCalls() void {
    for (0..64) |_| workers.spawn(&callOften, null);
    for (0..200) |i| {
        // The number of processors changes, too.
        _ = scheduler.zgo_set_processors(@intCast(i % processors + 1));
        zgo_sleep(std.time.ns_per_ms);
    }
    _ = scheduler.zgo_set_processors(@intCast(processors));
    workers.wait();
}

fn callOften(_: ?*anyopaque) void {
    var source: std.Random.Xoroshiro128 = .init(goroutine.current().?.id);
    const random = source.random();
    for (0..300) |i| {
        const keeps_thread = random.uintLessThan(u32, 4) == 0;
        if (keeps_thread) zgo_lock_thread();
        const thread = std.Thread.getCurrentId();
        const time: c.timespec = .{ .sec = 0, .nsec = switch (random.uintLessThan(u32, 20)) {
            0 => 2 * std.time.ns_per_ms,
            1...4 => 50 * std.time.ns_per_us,
            else => 0,
        } };
        if (random.boolean()) scheduler.beginCall() else scheduler.beginWaitingCall();
        if (time.nsec > 0) _ = c.nanosleep(&time, null);
        scheduler.endCall();
        // The processor is that of the thread.
        const objects = runtime.memory.objects();
        objects.release(@intFromPtr(runtime.memory.allocate(&byte_type, 100)));
        if (random.uintLessThan(u32, 8) == 0) zgo_sleep(random.intRangeAtMost(i64, 1, 100_000));
        if (i % 3 == 0) scheduler.yield();
        if (keeps_thread) {
            assert(std.Thread.getCurrentId() == thread);
            zgo_unlock_thread();
        }
    }
    workers.end();
}

const byte_type: abi.Type = .{
    .size = 1,
    .unit = 1,
    .pointer_bytes = 0,
    .pointers = &.{},
    .hash = 0,
    .alignment = 1,
    .kind = .uint8,
    .flags = .{},
    .drop = null,
    .comparison = null,
    .parts = .{},
    .name = .{ .ptr = "uint8", .len = "uint8".len },
    .package = .{ .ptr = "", .len = 0 },
    .methods = .{},
    .reflection = null,
};

/// It is no deadlock if nothing but a call of the system can end.
fn waitAlone() void {
    scheduler.beginWaitingCall();
    _ = c.nanosleep(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms }, null);
    scheduler.endCall();
}
