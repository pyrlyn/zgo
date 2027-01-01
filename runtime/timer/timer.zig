//! What is behind a `time.Timer` or `time.Ticker`. It calls a function of package time, which
//! starts a goroutine or sends the time to a channel without waiting.
//!
//! The one of a channel is only in the queue while a goroutine waits for the channel. Otherwise
//! whoever uses the channel looks at the time first. So the queue keeps no channel that the
//! program does not need. It has a reference to every other timer.

const std = @import("std");
const abi = @import("../abi.zig");
const chan = @import("../chan/chan.zig");
const fatal = @import("../panic.zig").fatal;
const memory = @import("../memory.zig");
const queue = @import("queue.zig");
const scheduler = @import("../sched/scheduler.zig");
const Chan = chan.Chan;
const Type = abi.Type;
const assert = std.debug.assert;

/// Calls a function of the program. Package runtime has it, and runtime/entry.zig sets it.
pub var callFunction: *const fn (function: *const anyopaque, argument: *const abi.Interface, late: i64) callconv(.c) void = undefined;

pub const Timer = struct {
    /// Of type `func(any, uintptr, int64)`.
    function: *const anyopaque,
    /// Its first argument. Instead of the channel it has null, as the channel refers to the
    /// timer.
    argument: abi.Interface,
    /// A timer that has one does not live longer.
    channel: ?*Chan,
    /// Without the lock only the address is in use.
    queued: queue.Timer,

    // These need the lock of the queue.

    /// When it is due, or 0 if nothing is to happen.
    when: i64 = 0,
    /// For a ticker.
    period: i64 = 0,
    /// How many goroutines wait for the channel.
    waiting: u32 = 0,
    /// Changes whenever the program changes the timer, and then with `sending`, too.
    version: u32 = 0,

    /// Whether a thread is about to send without a period. It does not if the program changes the
    /// timer before. Only the first change may say that it has prevented this, so it ends with
    /// that. Stock Go can say it twice.
    is_sending: std.atomic.Value(bool) = .init(false),
    /// Nobody sends an old time to the channel while the program changes the timer, or after
    /// that.
    sending: std.atomic.Mutex = .unlocked,

    const descriptor: Type = .{
        .size = @sizeOf(Timer),
        .unit = @sizeOf(Timer),
        .pointer_bytes = @max(@offsetOf(Timer, "function"), data_offset) + abi.word,
        .pointers = &.{1 << @divExact(@offsetOf(Timer, "function"), abi.word) | 1 << @divExact(data_offset, abi.word)},
        .hash = 0,
        .alignment = @alignOf(Timer),
        .kind = .@"struct",
        .flags = .{},
        .drop = null,
        .comparison = null,
        .parts = .{},
        .name = .{ .ptr = "runtime.timer", .len = "runtime.timer".len },
        .package = .{ .ptr = "runtime", .len = "runtime".len },
        .methods = .{},
        .reflection = null,
    };
    const data_offset = @offsetOf(Timer, "argument") + @offsetOf(abi.Interface, "data");

    /// Changes when it is due. Returns whether that prevents what the timer was to do.
    fn set(t: *Timer, when: i64, period: i64) bool {
        if (t.channel != null) chan.lockSpinning(&t.sending);
        t.queued.home.lock();
        var was_active = t.when > 0;
        t.when = when;
        t.period = period;
        t.version +%= 1;
        if (t.is_sending.swap(false, .monotonic)) was_active = true;
        const was_queued = t.queued.remove();
        const is_queued = when > 0 and (t.channel == null or t.waiting > 0);
        if (t.channel == null and is_queued and !was_queued) memory.retain(@intFromPtr(t));
        const is_first = is_queued and t.queued.insert(when);
        t.queued.home.unlock();
        if (t.channel) |c| {
            if (c.drain()) was_active = true;
            t.sending.unlock();
        } else if (was_queued and !is_queued) memory.objects().release(@intFromPtr(t));
        if (is_first) scheduler.expect(when);
        return was_active;
    }

    fn runQueued(queued: *queue.Timer, late: i64) void {
        run(@fieldParentPtr("queued", queued), late);
    }

    /// Calls the function and sets the time of the next call. It gets the lock of the queue and
    /// a reference that the queue had, and unlocks.
    fn run(t: *Timer, late: i64) void {
        const version = t.version;
        if (t.channel != null and t.period == 0) t.is_sending.store(true, .monotonic);
        // The goroutine that waits for the channel can go on and forget it.
        if (t.channel) |c| memory.retain(@intFromPtr(c));
        // Those that were missed are not made up for.
        t.when = if (t.period == 0) 0 else t.when +| t.period *| (1 + @divFloor(late, t.period));
        const when = t.when;
        const is_queued = when > 0 and (t.channel == null or t.waiting > 0);
        if (t.channel == null and is_queued) memory.retain(@intFromPtr(t));
        const is_first = is_queued and t.queued.insert(when);
        t.queued.home.unlock();
        if (is_first) scheduler.expect(when);

        const c = t.channel orelse {
            callFunction(t.function, &t.argument, late);
            return memory.objects().release(@intFromPtr(t));
        };
        chan.lockSpinning(&t.sending);
        if (t.version == version) {
            t.is_sending.store(false, .monotonic);
            var argument = t.argument;
            if (argument.data == null) argument.data = c;
            callFunction(t.function, &argument, late);
        }
        t.sending.unlock();
        memory.objects().release(@intFromPtr(c));
    }

    /// Sends what is due. For who looks at the channel next, without its lock.
    pub fn update(t: *Timer) void {
        // Then a thread does.
        if (t.queued.is_queued.load(.monotonic)) return;
        t.queued.home.lock();
        const now = queue.now();
        if (t.queued.is_queued.raw or t.when == 0 or t.when > now) return t.queued.home.unlock();
        t.run(now - t.when);
    }

    /// A goroutine is about to wait for the channel, and has its lock.
    pub fn startWaiting(t: *Timer) void {
        t.queued.home.lock();
        t.waiting += 1;
        const when = t.when;
        const is_first = when > 0 and !t.queued.is_queued.raw and t.queued.insert(when);
        t.queued.home.unlock();
        if (is_first) scheduler.expect(when);
    }

    pub fn stopWaiting(t: *Timer) void {
        t.queued.home.lock();
        defer t.queued.home.unlock();
        t.waiting -= 1;
        if (t.waiting == 0) _ = t.queued.remove();
    }
};

/// Takes all out of a queue at the end of the program, as it has references.
pub fn forget(q: *queue.Queue) void {
    q.lock();
    defer q.unlock();
    while (q.first()) |queued| {
        _ = queued.remove();
        if (queued.run != &Timer.runQueued) continue;
        const t: *Timer = @fieldParentPtr("queued", queued);
        if (t.channel == null) memory.objects().release(@intFromPtr(t));
    }
}

// Package runtime calls the following functions.

/// The channel is the argument, too, and nobody has used it before.
export fn zgo_make_timer(function: *const anyopaque, argument: *const abi.Interface, channel: ?*Chan) callconv(.c) *Timer {
    const t: *Timer = @ptrCast(@alignCast(memory.allocate(&Timer.descriptor, @sizeOf(Timer))));
    t.* = .{ .function = function, .argument = argument.*, .channel = channel, .queued = .{ .run = &Timer.runQueued, .home = scheduler.ownTimers() } };
    if (channel) |c| {
        if (c.cap == 0) fatal("invalid timer channel: no capacity", .{});
        if (t.argument.data == @as(?*const anyopaque, c)) t.argument.data = null;
        c.timer = t;
        memory.retain(@intFromPtr(t));
    }
    memory.retain(@intFromPtr(function));
    if (t.argument.data) |data| memory.retain(@intFromPtr(data));
    return t;
}

/// The result of this one and the next is 1 if the timer was active.
export fn zgo_set_timer(t: *Timer, when: i64, period: i64) callconv(.c) i64 {
    if (when <= 0) fatal("timer when must be positive", .{});
    if (period < 0) fatal("timer period must be non-negative", .{});
    return @intFromBool(t.set(when, period));
}

export fn zgo_stop_timer(t: *Timer) callconv(.c) i64 {
    return @intFromBool(t.set(0, 0));
}
