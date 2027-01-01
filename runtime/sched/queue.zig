//! Goroutines that can run, in the order in which they will.

const std = @import("std");
const Goroutine = @import("goroutine.zig").Goroutine;
const assert = std.debug.assert;
const testing = std.testing;

/// For one owner, which adds goroutines at the end. Every thread can take them from the
/// start, without a lock. It is the queue of stock Go's scheduler.
pub const Queue = struct {
    /// The number of the first one, and the one behind the last. They only grow, and wrap.
    head: std.atomic.Value(u32) = .init(0),
    tail: std.atomic.Value(u32) = .init(0),
    /// A thread can read a place while the owner already uses it for another goroutine, and
    /// finds out when it changes `head`.
    items: [capacity]std.atomic.Value(?*Goroutine) = @splat(.init(null)),

    pub const capacity = 256;

    /// Only for the owner. False if the queue is full.
    pub fn push(q: *Queue, g: *Goroutine) bool {
        const tail = q.tail.load(.monotonic);
        if (tail -% q.head.load(.acquire) >= capacity) return false;
        q.items[tail % capacity].store(g, .monotonic);
        // `wake` and `sleep` of the scheduler rely on the order of this one.
        q.tail.store(tail +% 1, .seq_cst);
        return true;
    }

    /// Only for the owner.
    pub fn pop(q: *Queue) ?*Goroutine {
        var head = q.head.load(.acquire);
        while (head != q.tail.load(.monotonic)) {
            const g = q.items[head % capacity].load(.monotonic);
            head = q.head.cmpxchgWeak(head, head +% 1, .acq_rel, .acquire) orelse return g;
        }
        return null;
    }

    /// Moves the first half to the end of an empty queue, whose owner calls this, and returns
    /// one of them.
    pub fn steal(q: *Queue, to: *Queue) ?*Goroutine {
        const end = to.tail.load(.monotonic);
        assert(end == to.head.load(.monotonic));
        while (true) {
            const head = q.head.load(.acquire);
            const len = q.tail.load(.acquire) -% head;
            const count = len - len / 2;
            if (count == 0) return null;
            // The two are not from the same moment.
            if (count > capacity / 2) continue;
            for (0..count) |i| {
                const g = q.items[(head +% @as(u32, @intCast(i))) % capacity].load(.monotonic);
                to.items[(end +% @as(u32, @intCast(i))) % capacity].store(g, .monotonic);
            }
            if (q.head.cmpxchgStrong(head, head +% count, .acq_rel, .monotonic) != null) continue;
            to.tail.store(end +% (count - 1), .seq_cst);
            return to.items[(end +% (count - 1)) % capacity].load(.monotonic);
        }
    }

    pub fn isEmpty(q: *const Queue) bool {
        // First the one that others change, so that a goroutine that is there is not missed.
        const head = q.head.load(.seq_cst);
        return q.tail.load(.seq_cst) == head;
    }
};

/// Without a limit, for one thread at a time. But all can look whether there is something.
pub const List = struct {
    first: ?*Goroutine = null,
    last: ?*Goroutine = null,
    len: std.atomic.Value(usize) = .init(0),

    pub fn push(list: *List, g: *Goroutine) void {
        g.next = null;
        if (list.last) |last| last.next = g else list.first = g;
        list.last = g;
        // `rest` of the scheduler relies on the order.
        list.len.store(list.len.raw + 1, .seq_cst);
    }

    pub fn pop(list: *List) ?*Goroutine {
        const g = list.first orelse return null;
        list.first = g.next;
        if (list.first == null) list.last = null;
        list.len.store(list.len.raw - 1, .monotonic);
        return g;
    }
};

/// Goroutines for tests that never run.
fn testGoroutines(comptime count: usize) [count]Goroutine {
    @setEvalBranchQuota(1000 + 2 * count);
    var all: [count]Goroutine = undefined;
    for (&all, 1..) |*g, id| g.id = id;
    return all;
}

test "a queue keeps the order and can be full" {
    var q: Queue = .{};
    // The numbers wrap.
    q.head = .init(std.math.maxInt(u32) - 100);
    q.tail = q.head;
    var all = testGoroutines(Queue.capacity + 1);
    for (all[0..Queue.capacity]) |*g| try testing.expect(q.push(g));
    try testing.expect(!q.push(&all[Queue.capacity]));
    try testing.expectEqual(&all[0], q.pop().?);
    try testing.expect(q.push(&all[Queue.capacity]));

    var other: Queue = .{};
    // The last one of the half.
    try testing.expectEqual(&all[Queue.capacity / 2], q.steal(&other).?);
    for (all[1 .. Queue.capacity / 2]) |*g| try testing.expectEqual(g, other.pop().?);
    try testing.expect(other.isEmpty());
    for (all[Queue.capacity / 2 + 1 ..]) |*g| try testing.expectEqual(g, q.pop().?);
    try testing.expect(q.isEmpty());
    try testing.expectEqual(null, q.pop());
    try testing.expectEqual(null, q.steal(&other));
}

test "a list keeps the order" {
    var list: List = .{};
    var all = testGoroutines(3);
    for (0..2) |_| {
        for (&all) |*g| list.push(g);
        try testing.expectEqual(3, list.len.raw);
        for (&all) |*g| try testing.expectEqual(g, list.pop().?);
        try testing.expectEqual(null, list.pop());
    }
}

/// Each thread has a queue and takes from all.
const Stress = struct {
    queues: [4]Queue = @splat(.{}),
    all: [count]Goroutine = testGoroutines(count),
    seen: [count]std.atomic.Value(u32) = @splat(.init(0)),
    left: std.atomic.Value(u32) = .init(count),

    const count = 20_000;

    fn run(stress: *Stress, thread: usize) void {
        const own = &stress.queues[thread];
        // The first one makes all.
        var next: usize = if (thread == 0) 0 else count;
        var from = thread;
        while (stress.left.load(.monotonic) > 0) {
            while (next < count and own.push(&stress.all[next])) next += 1;
            const g = own.pop() orelse other: {
                from = (from + 1) % stress.queues.len;
                if (from == thread) continue;
                break :other stress.queues[from].steal(own) orelse continue;
            };
            _ = stress.seen[g.id - 1].fetchAdd(1, .monotonic);
            _ = stress.left.fetchSub(1, .monotonic);
        }
    }
};

test "threads take each goroutine once" {
    const stress = try testing.allocator.create(Stress);
    defer testing.allocator.destroy(stress);
    stress.* = .{};
    var threads: [stress.queues.len]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try .spawn(.{}, Stress.run, .{ stress, i });
    for (threads) |thread| thread.join();
    for (&stress.seen) |*seen| try testing.expectEqual(1, seen.load(.monotonic));
}
