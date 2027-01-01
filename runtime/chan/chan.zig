//! Channels. A goroutine that has to wait leaves a note in the channel with the address of
//! its value. Who comes later moves the value between the two goroutines, and the one that
//! waits does not look at the channel again.

const std = @import("std");
const abi = @import("../abi.zig");
const memory = @import("../memory.zig");
const rc = @import("../rc/objects.zig");
const goroutine = @import("../sched/goroutine.zig");
const scheduler = @import("../sched/scheduler.zig");
const Timer = @import("../timer/timer.zig").Timer;
const fail = @import("../panic.zig").failPlain;
const Goroutine = goroutine.Goroutine;
const Type = abi.Type;

/// The object of a channel.
pub const Chan = extern struct {
    /// Room for `cap` elements, or null without any. Those that are not in use are zero, so
    /// the last reference to the channel releases what nobody has received.
    buffer: ?[*]u8 = null,
    /// What sends to it, if it is the channel of a timer. To the program it has no room then.
    timer: ?*Timer = null,
    elem: *const Type,
    cap: u64,
    /// Changes with the lock, but `len` reads it without.
    len: std.atomic.Value(u64) = .init(0),
    /// Where the oldest element is.
    first: u64 = 0,
    /// The thread unlocks it for a goroutine that has parked, and that is not what a mutex
    /// of the system is for. Nobody has it for long.
    mutex: std.atomic.Mutex = .unlocked,
    is_closed: bool = false,
    /// Only one of these has goroutines, apart from those of a `select`.
    senders: List = .{},
    receivers: List = .{},

    /// The first two fields are references.
    const descriptor: Type = .{
        .size = @sizeOf(Chan),
        .unit = @sizeOf(Chan),
        .pointer_bytes = 2 * abi.word,
        .pointers = &.{0b11},
        .hash = 0,
        .alignment = @alignOf(Chan),
        .kind = .@"struct",
        .flags = .{},
        .drop = null,
        .comparison = null,
        .parts = .{},
        .name = .{ .ptr = "runtime.hchan", .len = "runtime.hchan".len },
        .package = .{ .ptr = "runtime", .len = "runtime".len },
        .methods = .{},
        .reflection = null,
    };

    comptime {
        std.debug.assert(@offsetOf(Chan, "buffer") == 0);
        std.debug.assert(@offsetOf(Chan, "timer") == abi.word);
    }

    pub fn lock(c: *Chan) void {
        rc.check(@intFromPtr(c), @sizeOf(Chan));
        lockSpinning(&c.mutex);
    }

    pub fn unlock(c: *Chan) void {
        c.mutex.unlock();
    }

    fn unlockParked(c: ?*anyopaque) void {
        unlock(@ptrCast(@alignCast(c)));
    }

    /// Stops the current goroutine until the other side has used `value`, and unlocks the
    /// channel. Returns whether it has, or has closed the channel.
    fn wait(c: *Chan, list: *List, reason: Goroutine.Reason, value: [*]u8) bool {
        var waiter: Waiter = .{ .goroutine = goroutine.current().?, .value = value };
        list.push(&waiter);
        if (c.timer) |t| t.startWaiting();
        scheduler.park(reason, &unlockParked, c);
        if (c.timer) |t| t.stopWaiting();
        return waiter.is_done;
    }

    /// The address of the element behind `i` others.
    fn at(c: *const Chan, i: u64) [*]u8 {
        // Neither is larger than `cap`.
        const place = c.first + i;
        return c.buffer.? + (if (place < c.cap) place else place - c.cap) * c.elem.size;
    }

    /// Moves a value behind the others.
    fn put(c: *Chan, from: [*]const u8) void {
        const len = c.len.load(.monotonic);
        if (c.buffer != null) c.copy(c.at(len), from);
        c.len.store(len + 1, .monotonic);
    }

    /// Moves the oldest one away.
    fn take(c: *Chan, to: [*]u8) void {
        if (c.buffer != null) {
            c.copy(to, c.at(0));
            if (c.elem.pointer_bytes > 0) @memset(c.at(0)[0..c.elem.size], 0);
        }
        c.first = if (c.first + 1 == c.cap) 0 else c.first + 1;
        c.len.store(c.len.load(.monotonic) - 1, .monotonic);
    }

    /// Releases all elements. Returns whether there were any.
    pub fn drain(c: *Chan) bool {
        c.lock();
        defer c.unlock();
        const len = c.len.load(.monotonic);
        for (0..len) |i| {
            memory.releaseAll(c.elem, c.at(i), c.elem.size);
            @memset(c.at(i)[0..c.elem.size], 0);
        }
        c.len.store(0, .monotonic);
        return len > 0;
    }

    /// The references go with the bytes.
    fn copy(c: *const Chan, to: [*]u8, from: [*]const u8) void {
        @memcpy(to[0..c.elem.size], from);
    }

    fn takeFrom(c: *const Chan, to: [*]u8, sender: *Waiter) void {
        c.copy(to, sender.value);
        if (sender.selection != null) memory.retainAll(c.elem, to, c.elem.size);
        sender.is_done = true;
    }

    // These need the lock, and return null if the goroutine has to wait.

    /// Sends the value, with its references. The channel must not be closed.
    pub fn trySend(c: *Chan, value: [*]const u8) ?Partner {
        if (c.receivers.pop()) |receiver| {
            c.copy(receiver.value, value);
            receiver.is_done = true;
            return .{ .waiter = receiver };
        }
        if (c.len.load(.monotonic) == c.cap) return null;
        c.put(value);
        return .{};
    }

    /// Receives a value, with its references. A closed channel has to wait if it is empty.
    pub fn tryReceive(c: *Chan, to: [*]u8) ?Partner {
        if (c.len.load(.monotonic) > 0) {
            c.take(to);
            const sender = c.senders.pop() orelse return .{};
            // All the room was in use until now.
            const len = c.len.load(.monotonic);
            c.takeFrom(c.at(len), sender);
            c.len.store(len + 1, .monotonic);
            return .{ .waiter = sender };
        }
        const sender = c.senders.pop() orelse return null;
        c.takeFrom(to, sender);
        return .{ .waiter = sender };
    }
};

/// For locks that nobody has for long.
pub fn lockSpinning(mutex: *std.atomic.Mutex) void {
    var tries: u32 = 0;
    while (!mutex.tryLock()) : (tries +%= 1) {
        // The one that has the lock can have lost its CPU.
        if (tries % 64 == 63) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
    }
}

/// What an operation that is done has to let go on, if there is something.
pub const Partner = struct {
    waiter: ?*Waiter = null,

    /// Without the lock of any channel.
    pub fn goOn(partner: Partner) void {
        // The note is gone as soon as the goroutine runs.
        if (partner.waiter) |waiter| scheduler.makeReady(waiter.goroutine);
    }
};

/// A goroutine that waits. It is in its stack.
pub const Waiter = extern struct {
    goroutine: *Goroutine,
    /// The value to send, or room for the one to receive.
    value: [*]u8,
    /// Of a `select`, which keeps the references of a value to send.
    selection: ?*Selection = null,
    next: ?*Waiter = null,
    previous: ?*Waiter = null,
    is_done: bool = false,
};

/// A `select` that waits in several lists.
pub const Selection = extern struct {
    /// The first one that somebody has found.
    chosen: std.atomic.Value(?*Waiter) = .init(null),
};

/// The first one waits for the longest time.
pub const List = extern struct {
    first: ?*Waiter = null,
    last: ?*Waiter = null,

    pub fn push(list: *List, waiter: *Waiter) void {
        waiter.next = null;
        waiter.previous = list.last;
        if (list.last) |last| last.next = waiter else list.first = waiter;
        list.last = waiter;
    }

    /// Nobody else gets the same goroutine from another channel.
    fn pop(list: *List) ?*Waiter {
        while (list.first) |waiter| {
            list.remove(waiter);
            const selection = waiter.selection orelse return waiter;
            if (selection.chosen.cmpxchgStrong(null, waiter, .acq_rel, .monotonic) == null) return waiter;
        }
        return null;
    }

    /// Does nothing if the list does not have it any more.
    pub fn remove(list: *List, waiter: *Waiter) void {
        if (waiter.previous == null and list.first != waiter) return;
        if (waiter.previous) |previous| previous.next = waiter.next else list.first = waiter.next;
        if (waiter.next) |next| next.previous = waiter.previous else list.last = waiter.previous;
        waiter.next = null;
        waiter.previous = null;
    }
};

export fn zgo_make_chan(elem: *const Type, cap: i64) callconv(.c) *Chan {
    const bytes = if (cap < 0) null else std.math.mul(u64, elem.size, @intCast(cap)) catch null;
    if (bytes == null or bytes.? > memory.max_size) fail("makechan: size out of range", .{});
    const c: *Chan = @ptrCast(@alignCast(memory.allocate(&Chan.descriptor, @sizeOf(Chan))));
    c.* = .{ .elem = elem, .cap = @intCast(cap) };
    if (bytes.? > 0) c.buffer = memory.allocate(elem, bytes.?);
    return c;
}

/// Takes the value from memory, with its references.
export fn zgo_send(channel: ?*Chan, value: [*]u8) callconv(.c) void {
    const c = channel orelse scheduler.block(.send_to_nil);
    c.lock();
    if (c.is_closed) {
        c.unlock();
        failSend(c, value);
    }
    if (c.trySend(value)) |partner| {
        c.unlock();
        return partner.goOn();
    }
    if (!c.wait(&c.senders, .send, value)) failSend(c, value);
}

fn failSend(c: *const Chan, value: [*]const u8) noreturn {
    memory.releaseAll(c.elem, value, c.elem.size);
    failClosed();
}

pub fn failClosed() noreturn {
    fail("send on closed channel", .{});
}

/// Writes the value to memory that has none, with its references. That is the zero value if
/// the result is 0, as the channel is closed and empty.
export fn zgo_receive(channel: ?*Chan, value: [*]u8) callconv(.c) u32 {
    const c = channel orelse scheduler.block(.receive_from_nil);
    if (c.timer) |t| t.update();
    c.lock();
    if (c.tryReceive(value)) |partner| {
        c.unlock();
        partner.goOn();
        return 1;
    }
    if (!c.is_closed) return @intFromBool(c.wait(&c.receivers, .receive, value));
    c.unlock();
    @memset(value[0..c.elem.size], 0);
    return 0;
}

export fn zgo_close(channel: ?*Chan) callconv(.c) void {
    const c = channel orelse fail("close of nil channel", .{});
    c.lock();
    if (c.is_closed) {
        c.unlock();
        fail("close of closed channel", .{});
    }
    c.is_closed = true;
    // They have zero values now, or panic.
    var waiting: List = .{};
    while (c.receivers.pop()) |receiver| {
        @memset(receiver.value[0..c.elem.size], 0);
        waiting.push(receiver);
    }
    while (c.senders.pop()) |sender| waiting.push(sender);
    c.unlock();
    var next = waiting.first;
    while (next) |waiter| {
        next = waiter.next;
        // A `select` looks whether it still has to remove it from a list.
        waiter.next = null;
        waiter.previous = null;
        scheduler.makeReady(waiter.goroutine);
    }
}

export fn zgo_chan_len(channel: ?*const Chan) callconv(.c) u64 {
    const c = channel orelse return 0;
    rc.check(@intFromPtr(c), @sizeOf(Chan));
    return if (c.timer == null) c.len.load(.monotonic) else 0;
}

export fn zgo_chan_cap(channel: ?*const Chan) callconv(.c) u64 {
    const c = channel orelse return 0;
    rc.check(@intFromPtr(c), @sizeOf(Chan));
    return if (c.timer == null) c.cap else 0;
}
