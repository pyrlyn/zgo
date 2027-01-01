//! Goroutines that wake each other and pass objects on, in several threads. With
//! `switch` it prints what some things cost instead.
//! main PROCESSORS [switch]

const std = @import("std");
const runtime = @import("runtime");
const goroutine = runtime.goroutine;
const memory = runtime.memory;
const scheduler = runtime.scheduler;
const Goroutine = goroutine.Goroutine;
const abi = runtime.abi;
const assert = std.debug.assert;

/// As in runtime/entry.zig.
pub const std_options: std.Options = .{ .signal_stack_size = null };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const function: *const fn (?*anyopaque) void = if (args.len > 2) &measure else &stress;
    // A lost goroutine does not always look like a deadlock.
    _ = std.c.alarm(300);
    scheduler.start(.{
        .processors = try std.fmt.parseInt(usize, args[1], 10),
        .stack_size = abi.stack_size.default,
        .first_stack_size = abi.stack_size.default,
    }, function, null);
}

/// Like a channel for one object. Nil ends it.
const Mailbox = struct {
    /// The thread unlocks it for a goroutine that has parked, and that is not what a mutex
    /// of the system is for.
    mutex: std.atomic.Mutex = .unlocked,
    object: ?*Object = null,
    is_full: bool = false,
    /// Those that wait for the change of `is_full`.
    senders: List = .{},
    receivers: List = .{},

    const List = struct {
        items: [waiters]*Goroutine = undefined,
        len: usize = 0,

        fn push(list: *List, g: *Goroutine) void {
            list.items[list.len] = g;
            list.len += 1;
        }

        fn pop(list: *List) ?*Goroutine {
            if (list.len == 0) return null;
            list.len -= 1;
            return list.items[list.len];
        }
    };

    fn lock(m: *Mailbox) void {
        while (!m.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(m: ?*anyopaque) void {
        const mailbox: *Mailbox = @ptrCast(@alignCast(m));
        mailbox.mutex.unlock();
    }

    fn send(m: *Mailbox, object: ?*Object) void {
        m.lock();
        while (m.is_full) {
            m.senders.push(goroutine.current().?);
            scheduler.park(.runnable, &unlock, m);
            m.lock();
        }
        m.object = object;
        m.is_full = true;
        const other = m.receivers.pop();
        unlock(m);
        if (other) |g| scheduler.makeReady(g);
    }

    fn receive(m: *Mailbox) ?*Object {
        m.lock();
        while (!m.is_full) {
            m.receivers.push(goroutine.current().?);
            scheduler.park(.runnable, &unlock, m);
            m.lock();
        }
        const object = m.object;
        m.is_full = false;
        const other = m.senders.pop();
        unlock(m);
        if (other) |g| scheduler.makeReady(g);
        return object;
    }
};

const Object = struct {
    next: ?*Object,
    value: u64,

    const descriptor: abi.Type = descriptor: {
        var t = memory.no_references;
        t.size = @sizeOf(Object);
        t.unit = @sizeOf(Object);
        t.pointer_bytes = abi.word;
        t.pointers = &.{1};
        t.alignment = abi.word;
        break :descriptor t;
    };

    fn init(next: ?*Object, value: u64) *Object {
        const object: *Object = @ptrCast(@alignCast(memory.allocate(&descriptor, @sizeOf(Object))));
        object.* = .{ .next = next, .value = value };
        return object;
    }
};

// For package runtime.
extern fn zgo_lock_thread() callconv(.c) void;
extern fn zgo_unlock_thread() callconv(.c) void;
extern fn zgo_set_processors(n: i64) callconv(.c) i64;
extern fn zgo_goroutine_count() callconv(.c) i64;

const mailboxes = 16;
/// Of each kind, for each mailbox.
const waiters = 20;
const rounds = 200;

var boxes: [mailboxes]Mailbox = @splat(.{});
var sent: std.atomic.Value(u64) = .init(0);
var received: std.atomic.Value(u64) = .init(0);
/// What is left to do. The last one wakes the first goroutine.
var working: std.atomic.Value(u32) = .init(2 * mailboxes * waiters);

fn stress(first: ?*anyopaque) void {
    assert(first == null);
    for (&boxes) |*box| for (0..waiters) |_| {
        scheduler.spawn(&send, box, 0);
        scheduler.spawn(&receive, box, 0);
    };
    scheduler.zgo_end_init();
    const processors = zgo_set_processors(0);
    var i: i64 = 0;
    while (working.load(.acquire) > 0) : (i += 1) {
        scheduler.yield();
        if (@rem(i, 50) == 0) _ = zgo_set_processors(1 + @rem(@divExact(i, 50), 2 * processors));
    }
    while (zgo_goroutine_count() > 1) scheduler.yield();
    assert(sent.load(.monotonic) == received.load(.monotonic));
    const left = scheduler.finishObjects() orelse fail("there are other goroutines", .{});
    if (left != 0) fail("{d} objects are left", .{left});
    std.process.exit(0);
}

fn send(argument: ?*anyopaque) void {
    const box: *Mailbox = @ptrCast(@alignCast(argument));
    const id = goroutine.current().?.id;
    var random: std.Random.Xoroshiro128 = .init(id);
    // Some of these end with their thread.
    if (id % 8 == 0) zgo_lock_thread();
    const thread = std.Thread.getCurrentId();
    for (0..rounds) |_| {
        var list: ?*Object = null;
        for (0..random.random().uintLessThan(u32, 20)) |_| {
            list = .init(list, random.next());
            _ = sent.fetchAdd(list.?.value, .monotonic);
        }
        if (random.random().uintLessThan(u32, 10) == 0) scheduler.yield();
        box.send(list);
        if (id % 8 == 0) assert(std.Thread.getCurrentId() == thread);
        if (id % 24 == 0) {
            zgo_unlock_thread();
            zgo_lock_thread();
        }
    }
    _ = working.fetchSub(1, .release);
}

fn receive(argument: ?*anyopaque) void {
    const box: *Mailbox = @ptrCast(@alignCast(argument));
    for (0..rounds) |i| {
        const list = box.receive();
        var next = list;
        while (next) |object| : (next = object.next) _ = received.fetchAdd(object.value, .monotonic);
        if (list) |object| memory.objects().release(@intFromPtr(object));
        // One that never waits for others.
        if (i == rounds / 2) scheduler.spawn(&shortLived, null, 0);
    }
    _ = working.fetchSub(1, .release);
}

fn shortLived(_: ?*anyopaque) void {
    memory.objects().release(@intFromPtr(Object.init(.init(null, 1), 2)));
}

fn measure(_: ?*anyopaque) void {
    scheduler.zgo_end_init();
    const count = 1_000_000;
    var start = now();
    for (0..count) |_| scheduler.yield();
    std.debug.print("{d} ns to let others run\n", .{(now() - start) / count});

    var ended: std.atomic.Value(u32) = .init(0);
    start = now();
    for (0..count) |i| {
        scheduler.spawn(&end, &ended, 0);
        // At most 100 at a time.
        while (i + 1 - ended.load(.acquire) >= 100) scheduler.yield();
    }
    while (ended.load(.acquire) < count) scheduler.yield();
    std.debug.print("{d} ns to start a goroutine that ends\n", .{(now() - start) / count});

    start = now();
    scheduler.spawn(&answer, null, 0);
    for (0..count) |_| {
        boxes[0].send(null);
        _ = boxes[1].receive();
    }
    std.debug.print("{d} ns to wake a goroutine and wait for its answer\n", .{(now() - start) / count});
    std.process.exit(0);
}

fn end(argument: ?*anyopaque) void {
    const ended: *std.atomic.Value(u32) = @ptrCast(@alignCast(argument));
    _ = ended.fetchAdd(1, .release);
}

fn answer(_: ?*anyopaque) void {
    while (true) {
        _ = boxes[0].receive();
        boxes[1].send(null);
    }
}

fn now() u64 {
    var time: std.c.timespec = undefined;
    assert(std.c.clock_gettime(.MONOTONIC, &time) == 0);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format ++ "\n", args);
    std.process.exit(1);
}
