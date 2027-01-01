//! What has to happen at a certain time, in the order in which it will. Threads of the
//! scheduler look whether the first of it is due (see docs/timers.md).

const std = @import("std");
const builtin = @import("builtin");
const goroutine = @import("../sched/goroutine.zig");
const lockSpinning = @import("../chan/chan.zig").lockSpinning;
const scheduler = @import("../sched/scheduler.zig");
const assert = std.debug.assert;

/// Later than everything that happens.
pub const never = std.math.maxInt(i64);

const Tree = std.Treap(Key, Key.order);

const Key = struct {
    when: i64,
    /// Of the timer, for those at the same time.
    address: usize,

    fn order(a: Key, b: Key) std.math.Order {
        const by_time = std.math.order(a.when, b.when);
        return if (by_time == .eq) std.math.order(a.address, b.address) else by_time;
    }
};

/// Every processor of the scheduler has one. Its thread looks at it most, but all can.
pub const Queue = struct {
    /// When the first one is due, or `never`. It changes with the lock.
    next: std.atomic.Value(i64) = .init(never),
    mutex: std.atomic.Mutex = .unlocked,
    tree: Tree = .{},

    pub fn lock(q: *Queue) void {
        lockSpinning(&q.mutex);
    }

    pub fn unlock(q: *Queue) void {
        q.mutex.unlock();
    }

    /// The first one, with the lock.
    pub fn first(q: *const Queue) ?*Timer {
        return @fieldParentPtr("node", q.tree.getMin() orelse return null);
    }

    /// Does what is due. The thread has a processor.
    pub fn runDue(q: *Queue) void {
        while (true) {
            const next = q.next.load(.monotonic);
            // A program without timers needs no clock.
            if (next == never) return;
            const time = now();
            if (next > time) return;
            // Else another thread does this, or finds it later.
            if (!q.mutex.tryLock()) return;
            const t = q.first();
            if (t == null or t.?.node.key.when > time) return q.unlock();
            const late = time - t.?.node.key.when;
            _ = t.?.remove();
            t.?.run(t.?, late);
        }
    }
};

pub const Timer = struct {
    /// What happens then, `late` nanoseconds after the time. The timer is not in the queue any
    /// more. It is called with the lock, and unlocks. A thread calls it on its own stack, so it
    /// cannot park.
    run: *const fn (t: *Timer, late: i64) void,
    /// The queue that it is always in, so that its lock is the one of the timer, too.
    home: *Queue,
    node: Tree.Node = undefined,
    /// Whether it is in the queue. It changes with the lock.
    is_queued: std.atomic.Value(bool) = .init(false),

    /// Puts it in the queue, with the lock. If the result is true, `scheduler.expect` has to
    /// follow, without the lock.
    pub fn insert(t: *Timer, when: i64) bool {
        assert(!t.is_queued.raw);
        scheduler.watch();
        const q = t.home;
        const at = @min(when, never - 1);
        var entry = q.tree.getEntryFor(.{ .when = at, .address = @intFromPtr(t) });
        entry.set(&t.node);
        t.is_queued.store(true, .monotonic);
        if (at >= q.next.raw) return false;
        // `rest` of the scheduler relies on the order of this one.
        q.next.store(at, .seq_cst);
        return true;
    }

    /// With the lock. Returns whether it was in the queue.
    pub fn remove(t: *Timer) bool {
        if (!t.is_queued.raw) return false;
        const q = t.home;
        var entry = q.tree.getEntryForExisting(&t.node);
        entry.set(null);
        t.is_queued.store(false, .monotonic);
        if (t.node.key.when == q.next.raw) q.next.store(if (q.tree.getMin()) |node| node.key.when else never, .seq_cst);
        return true;
    }
};

/// Nanoseconds since some time in the past. It is the clock of stock Go, which stands still
/// while a Mac sleeps.
pub fn now() i64 {
    var time: std.c.timespec = undefined;
    const clock: std.c.clockid_t = if (builtin.target.os.tag.isDarwin()) .UPTIME_RAW else .MONOTONIC;
    assert(std.c.clock_gettime(clock, &time) == 0);
    return @as(i64, @intCast(time.sec)) * std.time.ns_per_s + @as(i64, @intCast(time.nsec));
}

/// A goroutine that sleeps. It is in its stack.
const Sleeper = struct {
    timer: Timer,
    goroutine: *goroutine.Goroutine,
    when: i64,

    fn start(argument: ?*anyopaque) void {
        const s: *Sleeper = @ptrCast(@alignCast(argument));
        // The sleeper is gone as soon as another thread has found it.
        const when = s.when;
        const q = s.timer.home;
        q.lock();
        const is_first = s.timer.insert(when);
        q.unlock();
        if (is_first) scheduler.expect(when);
    }

    fn wake(t: *Timer, _: i64) void {
        const s: *Sleeper = @fieldParentPtr("timer", t);
        t.home.unlock();
        scheduler.makeReady(s.goroutine);
    }
};

// Package runtime calls the following functions.

export fn zgo_sleep(nanoseconds: i64) callconv(.c) void {
    if (nanoseconds <= 0) return;
    var sleeper: Sleeper = .{ .timer = .{ .run = &Sleeper.wake, .home = scheduler.ownTimers() }, .goroutine = goroutine.current().?, .when = now() +| nanoseconds };
    scheduler.park(.sleep, &Sleeper.start, &sleeper);
}

export fn zgo_nanotime() callconv(.c) i64 {
    return now();
}
