//! Goroutines that pass objects through channels, in several threads. With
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

/// What the channels are for.
const reference: abi.Type = descriptor: {
    var t = Object.descriptor;
    t.size = abi.word;
    t.unit = abi.word;
    break :descriptor t;
};

const Channel = opaque {
    extern fn zgo_make_chan(elem: *const abi.Type, cap: i64) callconv(.c) *Channel;
    extern fn zgo_send(c: *Channel, value: *?*Object) callconv(.c) void;
    extern fn zgo_receive(c: *Channel, value: *?*Object) callconv(.c) u32;
    extern fn zgo_close(c: *Channel) callconv(.c) void;
    extern fn zgo_select(cases: [*]abi.SelectCase, count: u64, waits: u32) callconv(.c) extern struct { index: i64, received: u32 };

    fn send(c: *Channel, object: ?*Object) void {
        var value = object;
        zgo_send(c, &value);
    }

    /// Null if the channel is closed.
    fn receive(c: *Channel) ??*Object {
        var value: ?*Object = undefined;
        return if (zgo_receive(c, &value) != 0) value else null;
    }
};

// For package runtime.
extern fn zgo_lock_thread() callconv(.c) void;
extern fn zgo_unlock_thread() callconv(.c) void;
extern fn zgo_set_processors(n: i64) callconv(.c) i64;
extern fn zgo_goroutine_count() callconv(.c) i64;

const waiters = 20;
/// They use a channel in one direction and the next one in the other, whichever is ready.
const selectors = 6;
const rounds = 200;

/// With room for 0 to 3 objects. Each has the same number of goroutines on both sides.
var channels: [16]*Channel = undefined;
var sent: std.atomic.Value(u64) = .init(0);
var received: std.atomic.Value(u64) = .init(0);
/// What is left to do. The last one wakes the first goroutine.
var working: std.atomic.Value(u32) = .init(channels.len * (2 * waiters + selectors));

fn stress(first: ?*anyopaque) void {
    assert(first == null);
    for (&channels, 0..) |*c, i| {
        c.* = .zgo_make_chan(&reference, @intCast(i % 4));
        for (0..waiters) |_| {
            scheduler.spawn(&send, c.*, 0);
            scheduler.spawn(&receive, c.*, 0);
        }
    }
    for (&channels) |*c| {
        for (0..selectors) |_| scheduler.spawn(&exchange, @ptrCast(c), 0);
    }
    scheduler.zgo_end_init();
    const processors = zgo_set_processors(0);
    var i: i64 = 0;
    while (working.load(.acquire) > 0) : (i += 1) {
        scheduler.yield();
        if (@rem(i, 50) == 0) _ = zgo_set_processors(1 + @rem(@divExact(i, 50), 2 * processors));
    }
    for (channels, 0..) |c, n| {
        // What nobody receives.
        for (0..n % 4) |_| c.send(.init(.init(null, 1), 2));
        c.zgo_close();
        memory.objects().release(@intFromPtr(c));
    }
    while (zgo_goroutine_count() > 1) scheduler.yield();
    assert(sent.load(.monotonic) == received.load(.monotonic));
    const left = scheduler.finishObjects() orelse fail("there are other goroutines", .{});
    if (left != 0) fail("{d} objects are left", .{left});
    std.process.exit(0);
}

fn send(argument: ?*anyopaque) void {
    const c: *Channel = @ptrCast(argument);
    const id = goroutine.current().?.id;
    var random: std.Random.Xoroshiro128 = .init(id);
    // Some of these end with their thread.
    if (id % 8 == 0) zgo_lock_thread();
    const thread = std.Thread.getCurrentId();
    for (0..rounds) |_| {
        const list = makeList(&random);
        if (random.random().uintLessThan(u32, 10) == 0) scheduler.yield();
        c.send(list);
        if (id % 8 == 0) assert(std.Thread.getCurrentId() == thread);
        if (id % 24 == 0) {
            zgo_unlock_thread();
            zgo_lock_thread();
        }
    }
    _ = working.fetchSub(1, .release);
}

fn makeList(random: *std.Random.Xoroshiro128) ?*Object {
    var list: ?*Object = null;
    for (0..random.random().uintLessThan(u32, 20)) |_| {
        list = .init(list, random.next());
        _ = sent.fetchAdd(list.?.value, .monotonic);
    }
    return list;
}

fn useList(list: ?*Object) void {
    var next = list;
    while (next) |object| : (next = object.next) _ = received.fetchAdd(object.value, .monotonic);
    if (list) |object| memory.objects().release(@intFromPtr(object));
}

fn exchange(argument: ?*anyopaque) void {
    const out: **Channel = @ptrCast(@alignCast(argument));
    const in = &channels[(out - &channels[0]) ^ 1];
    var random: std.Random.Xoroshiro128 = .init(goroutine.current().?.id);
    var to_send: u32 = rounds;
    var to_receive: u32 = rounds;
    var list = makeList(&random);
    while (to_send > 0 or to_receive > 0) {
        var got: ?*Object = null;
        var cases: [3]abi.SelectCase = .{
            .{ .channel = if (to_send > 0) out.* else null, .value = @ptrCast(&list), .sends = 1, .others = undefined },
            .{ .channel = if (to_receive > 0) in.* else null, .value = @ptrCast(&got), .sends = 0, .others = undefined },
            // Nobody has to choose it.
            .{ .channel = if (to_receive > 0) in.* else null, .value = @ptrCast(&got), .sends = 0, .others = undefined },
        };
        const waits = random.random().boolean();
        const result = Channel.zgo_select(&cases, cases.len, @intFromBool(waits));
        switch (result.index) {
            -1 => {
                assert(!waits);
                scheduler.yield();
            },
            0 => {
                // The channel has its own reference now.
                if (list) |object| memory.objects().release(@intFromPtr(object));
                to_send -= 1;
                list = if (to_send > 0) makeList(&random) else null;
            },
            1, 2 => {
                assert(result.received == 1);
                useList(got);
                to_receive -= 1;
            },
            else => unreachable,
        }
    }
    _ = working.fetchSub(1, .release);
}

fn receive(argument: ?*anyopaque) void {
    const c: *Channel = @ptrCast(argument);
    for (0..rounds) |i| {
        useList(c.receive() orelse fail("the channel is closed", .{}));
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
    for (channels[0..2]) |*c| c.* = .zgo_make_chan(&reference, 0);
    scheduler.spawn(&answer, null, 0);
    for (0..count) |_| {
        channels[0].send(null);
        _ = channels[1].receive();
    }
    std.debug.print("{d} ns to wake a goroutine and wait for its answer\n", .{(now() - start) / count});
    std.process.exit(0);
}

fn end(argument: ?*anyopaque) void {
    const ended: *std.atomic.Value(u32) = @ptrCast(@alignCast(argument));
    _ = ended.fetchAdd(1, .release);
}

fn answer(_: ?*anyopaque) void {
    while (channels[0].receive()) |object| channels[1].send(object);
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
