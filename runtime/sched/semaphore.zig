//! What package sync needs to let goroutines wait: semaphores, which are numbers in the
//! memory of the program, and the lists of `sync.Cond`. Both are known by their address.

const std = @import("std");
const chan = @import("../chan/chan.zig");
const fatal = @import("../panic.zig").fatal;
const goroutine = @import("goroutine.zig");
const scheduler = @import("scheduler.zig");
const Goroutine = goroutine.Goroutine;
const Atomic = std.atomic.Value;
const assert = std.debug.assert;

/// It is in the frame of the function in which the goroutine waits.
const Waiter = struct {
    goroutine: *Goroutine,
    address: usize,
    /// Only for the lists of `sync.Cond`.
    ticket: u32 = 0,
    /// Of those that wait for the same address.
    next: ?*Waiter = null,

    // Only the first one for its address has the following ones.

    last: *Waiter = undefined,
    /// The first one for another address.
    other: ?*Waiter = null,
};

/// Those that wait for some of all addresses.
const Bucket = struct {
    mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
    first: ?*Waiter = null,

    /// Where the bucket refers to the first one for the address. Null is there if there is none.
    fn find(b: *Bucket, address: usize) *?*Waiter {
        var at = &b.first;
        while (at.*) |w| : (at = &w.other) if (w.address == address) break;
        return at;
    }

    fn add(b: *Bucket, new: *Waiter, goes_first: bool) void {
        const at = b.find(new.address);
        const first = at.* orelse {
            new.last = new;
            at.* = new;
            return;
        };
        if (goes_first) {
            new.next = first;
            new.last = first.last;
            new.other = first.other;
            at.* = new;
        } else {
            first.last.next = new;
            first.last = new;
        }
    }

    fn take(at: *?*Waiter) ?*Waiter {
        const w = at.* orelse return null;
        if (w.next) |next| {
            next.last = w.last;
            next.other = w.other;
            at.* = next;
        } else at.* = w.other;
        return w;
    }

    /// Only for the lists of `sync.Cond`.
    fn takeTicket(at: *?*Waiter, ticket: u32) ?*Waiter {
        const first = at.* orelse return null;
        if (first.ticket == ticket) return take(at);
        var before = first;
        while (before.next) |w| : (before = w) if (w.ticket == ticket) {
            before.next = w.next;
            if (first.last == w) first.last = before;
            return w;
        };
        return null;
    }

    fn lock(b: *Bucket) void {
        chan.lockSpinning(&b.mutex);
    }

    fn unlock(b: *Bucket) void {
        b.mutex.unlock();
    }

    fn unlockParked(b: ?*anyopaque) void {
        unlock(@ptrCast(@alignCast(b)));
    }

    /// Stops the goroutine until another one has taken the waiter, and unlocks the bucket.
    fn wait(b: *Bucket, reason: Goroutine.Reason) void {
        scheduler.park(reason, &unlockParked, b);
    }
};

var buckets: [256]Bucket = @splat(.{});

fn bucketOf(address: usize) *Bucket {
    // The semaphores of values in an array are in different buckets.
    return &buckets[(address >> 2) *% 0x9e3779b97f4a7c15 >> 56];
}

fn tryAcquire(semaphore: *Atomic(u32)) bool {
    var value = semaphore.load(.seq_cst);
    while (value > 0) value = semaphore.cmpxchgWeak(value, value - 1, .seq_cst, .seq_cst) orelse return true;
    return false;
}

/// Waits until the number is not 0, and takes 1 from it. `reason` is the distance from
/// `Goroutine.Reason.semaphore`.
export fn zgo_acquire(semaphore: *Atomic(u32), goes_first: i32, reason: u32) callconv(.c) void {
    if (tryAcquire(semaphore)) return;
    const b = bucketOf(@intFromPtr(semaphore));
    b.lock();
    // `zgo_release_semaphore` changes it with the lock.
    if (tryAcquire(semaphore)) return b.unlock();
    var w: Waiter = .{ .goroutine = goroutine.current().?, .address = @intFromPtr(semaphore) };
    b.add(&w, goes_first != 0);
    b.wait(@fromBackingInt(@backingInt(Goroutine.Reason.semaphore) + @as(@typeInfo(Goroutine.Reason).@"enum".tag_type, @intCast(reason))));
}

/// Adds 1 to the number, or gives it to the first goroutine that waits. With `hand_off` that
/// one runs at once.
export fn zgo_release_semaphore(semaphore: *Atomic(u32), hand_off: i32) callconv(.c) void {
    const b = bucketOf(@intFromPtr(semaphore));
    b.lock();
    const waiter = Bucket.take(b.find(@intFromPtr(semaphore)));
    if (waiter == null) _ = semaphore.fetchAdd(1, .seq_cst);
    b.unlock();
    // The note is gone as soon as the goroutine runs.
    const w = waiter orelse return;
    scheduler.makeReady(w.goroutine);
    if (hand_off != 0) scheduler.yield();
}

/// The same in the overlay of package sync. Goroutines go on in the order of their tickets.
const Notes = extern struct {
    /// The next ticket.
    wait: Atomic(u32),
    /// The ticket of the next one to go on. It changes with the lock.
    notify: Atomic(u32),
};

/// Waits until it is the turn of the ticket, which the goroutine got from `wait`.
export fn zgo_wait_for_note(notes: *Notes, ticket: u32) callconv(.c) void {
    const b = bucketOf(@intFromPtr(notes));
    b.lock();
    // The numbers can start again from 0.
    if (@as(i32, @bitCast(ticket -% notes.notify.load(.seq_cst))) < 0) return b.unlock();
    var w: Waiter = .{ .goroutine = goroutine.current().?, .address = @intFromPtr(notes), .ticket = ticket };
    b.add(&w, false);
    b.wait(.condition);
}

export fn zgo_notify_one(notes: *Notes) callconv(.c) void {
    if (notes.wait.load(.seq_cst) == notes.notify.load(.seq_cst)) return;
    const b = bucketOf(@intFromPtr(notes));
    b.lock();
    const ticket = notes.notify.load(.seq_cst);
    if (ticket == notes.wait.load(.seq_cst)) return b.unlock();
    notes.notify.store(ticket +% 1, .seq_cst);
    // If it is not there, it has the ticket and does not wait yet. Then it will not.
    const waiter = Bucket.takeTicket(b.find(@intFromPtr(notes)), ticket);
    b.unlock();
    if (waiter) |w| scheduler.makeReady(w.goroutine);
}

export fn zgo_notify_all(notes: *Notes) callconv(.c) void {
    if (notes.wait.load(.seq_cst) == notes.notify.load(.seq_cst)) return;
    const b = bucketOf(@intFromPtr(notes));
    b.lock();
    const at = b.find(@intFromPtr(notes));
    var next = at.*;
    if (next) |first| at.* = first.other;
    notes.notify.store(notes.wait.load(.seq_cst), .seq_cst);
    b.unlock();
    while (next) |w| {
        next = w.next;
        scheduler.makeReady(w.goroutine);
    }
}

/// Whether it can be faster to try again some time than to wait.
export fn zgo_can_spin(tries: i64) callconv(.c) i32 {
    return @intFromBool(tries < 4 and scheduler.areOthersRunning());
}

export fn zgo_spin() callconv(.c) void {
    for (0..30) |_| std.atomic.spinLoopHint();
}

/// Ends the program. It cannot recover from that.
export fn zgo_fatal(ptr: [*]const u8, len: u64) callconv(.c) noreturn {
    fatal("{s}", .{ptr[0..len]});
}

test Bucket {
    var b: Bucket = .{};
    var all: [6]Waiter = undefined;
    for (&all, [_]usize{ 4, 8, 4, 12, 4, 8 }, 0..) |*w, address, i| {
        w.* = .{ .goroutine = undefined, .address = address, .ticket = @intCast(i) };
        b.add(w, false);
    }
    var first: Waiter = .{ .goroutine = undefined, .address = 4, .ticket = 9 };
    b.add(&first, true);
    try std.testing.expectEqual(null, Bucket.take(b.find(16)));
    try std.testing.expectEqual(&first, Bucket.take(b.find(4)));
    // One in the middle, the last one, and then another that comes last.
    try std.testing.expectEqual(&all[2], Bucket.takeTicket(b.find(4), 2));
    try std.testing.expectEqual(&all[4], Bucket.takeTicket(b.find(4), 4));
    try std.testing.expectEqual(null, Bucket.takeTicket(b.find(4), 4));
    b.add(&all[4], false);
    try std.testing.expectEqual(&all[0], Bucket.take(b.find(4)));
    try std.testing.expectEqual(&all[4], Bucket.take(b.find(4)));
    try std.testing.expectEqual(null, Bucket.take(b.find(4)));
    try std.testing.expectEqual(&all[1], Bucket.take(b.find(8)));
    try std.testing.expectEqual(&all[3], Bucket.take(b.find(12)));
    try std.testing.expectEqual(&all[5], Bucket.take(b.find(8)));
    try std.testing.expectEqual(null, b.first);
}
