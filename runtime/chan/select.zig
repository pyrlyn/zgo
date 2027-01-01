//! A `select` looks at its channels in a random order and does the first operation that
//! is possible. If there is none, it waits in the lists of all channels, and whoever comes first
//! chooses the case. It has the locks of all channels whenever it looks at them, and gets
//! these in the order of the addresses, so that no two goroutines wait for each other's.

const std = @import("std");
const abi = @import("../abi.zig");
const memory = @import("../memory.zig");
const channels = @import("chan.zig");
const goroutine = @import("../sched/goroutine.zig");
const scheduler = @import("../sched/scheduler.zig");
const Chan = channels.Chan;
const Waiter = channels.Waiter;

/// An `abi.SelectCase`.
const Case = extern struct {
    channel: ?*Chan,
    value: [*]u8,
    sends: u64,
    /// The numbers of other cases: the ones that have this place in the two orders.
    looked_at: u32,
    locked: u32,
    waiter: Waiter,

    comptime {
        std.debug.assert(@sizeOf(Case) == @sizeOf(abi.SelectCase));
        for (.{ "channel", "value", "sends" }) |name| std.debug.assert(@offsetOf(Case, name) == @offsetOf(abi.SelectCase, name));
    }

    fn list(case: *const Case, c: *Chan) *channels.List {
        return if (case.sends != 0) &c.senders else &c.receivers;
    }
};

const Cases = struct {
    all: []Case,

    /// Puts the cases in both orders.
    fn order(cases: Cases) void {
        for (cases.all, 0..) |*case, i| {
            const other = &cases.all[scheduler.randomBelow(@intCast(i + 1))];
            case.looked_at = other.looked_at;
            other.looked_at = @intCast(i);
            case.locked = @intCast(i);
        }
        std.sort.heapContext(0, cases.all.len, cases);
    }

    pub fn lessThan(cases: Cases, a: usize, b: usize) bool {
        return @intFromPtr(cases.lockedAt(a)) < @intFromPtr(cases.lockedAt(b));
    }

    pub fn swap(cases: Cases, a: usize, b: usize) void {
        std.mem.swap(u32, &cases.all[a].locked, &cases.all[b].locked);
    }

    /// Those without a channel come first.
    fn lockedAt(cases: Cases, i: usize) ?*Chan {
        return cases.all[cases.all[i].locked].channel;
    }

    fn lock(cases: Cases) void {
        var last: ?*Chan = null;
        for (0..cases.all.len) |i| {
            const c = cases.lockedAt(i);
            if (c != last) c.?.lock();
            last = c;
        }
    }

    /// Nothing here can be used again after the last one, as the goroutine can go on then.
    fn unlock(cases: Cases) void {
        var last: ?*Chan = null;
        for (0..cases.all.len) |i| {
            const c = cases.lockedAt(i);
            if (c == last) continue;
            if (last) |before| before.unlock();
            last = c;
        }
        if (last) |c| c.unlock();
    }

    fn unlockParked(cases: ?*anyopaque) void {
        unlock(@as(*const Cases, @ptrCast(@alignCast(cases))).*);
    }
};

/// Returned in two registers on every target.
const Result = extern struct {
    /// Of the case, or -1 if none was possible.
    index: i64,
    /// 1 if it has received a value that was sent.
    received: u32 = 0,
};

/// There are less than 2^16 cases, as in stock Go.
export fn zgo_select(first: [*]Case, count: u64, waits: u32) callconv(.c) Result {
    var cases: Cases = .{ .all = first[0..count] };
    for (cases.all) |*case| if (case.channel) |c| if (c.timer) |t| t.update();
    cases.order();
    cases.lock();
    for (cases.all) |place| {
        const case = &cases.all[place.looked_at];
        const c = case.channel orelse continue;
        const is_closed = c.is_closed;
        const partner = if (case.sends == 0)
            c.tryReceive(case.value)
        else if (!is_closed)
            c.trySend(case.value)
        else
            null;
        if (partner == null and !is_closed) continue;
        // The function keeps its own references.
        if (partner != null and case.sends != 0) memory.retainAll(c.elem, case.value, c.elem.size);
        cases.unlock();
        if (partner) |p| p.goOn() else if (case.sends != 0) channels.failClosed();
        return .{ .index = place.looked_at, .received = @intFromBool(partner != null and case.sends == 0) };
    }
    if (waits == 0) {
        cases.unlock();
        return .{ .index = -1 };
    }

    var selection: channels.Selection = .{};
    for (cases.all) |*case| if (case.channel) |c| {
        case.waiter = .{ .goroutine = goroutine.current().?, .value = case.value, .selection = &selection };
        case.list(c).push(&case.waiter);
        if (c.timer) |t| t.startWaiting();
    };
    scheduler.park(.select, &Cases.unlockParked, &cases);
    cases.lock();
    for (cases.all) |*case| if (case.channel) |c| case.list(c).remove(&case.waiter);
    cases.unlock();
    for (cases.all) |*case| if (case.channel) |c| if (c.timer) |t| t.stopWaiting();
    const waiter = selection.chosen.load(.acquire).?;
    const case: *Case = @fieldParentPtr("waiter", waiter);
    if (case.sends != 0 and !waiter.is_done) channels.failClosed();
    return .{
        .index = @intCast(@divExact(@intFromPtr(case) - @intFromPtr(first), @sizeOf(Case))),
        .received = @intFromBool(waiter.is_done and case.sends == 0),
    };
}
