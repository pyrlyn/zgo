//! Lets goroutines wait for sockets and other files without a thread. Package internal/poll
//! tries to read or write first, and waits if that is not possible now.

const std = @import("std");
const builtin = @import("builtin");
const fatal = @import("../panic.zig").fatal;
const goroutine = @import("../sched/goroutine.zig");
const lists = @import("../sched/queue.zig");
const lockSpinning = @import("../chan/chan.zig").lockSpinning;
const memory = @import("../memory.zig");
const scheduler = @import("../sched/scheduler.zig");
const timers = @import("../timer/queue.zig");
const Goroutine = goroutine.Goroutine;
const system = if (builtin.target.os.tag == .linux) @import("epoll.zig") else @import("kqueue.zig");

/// How many `wait` returns at once.
pub const max_events = 64;

/// What the system tells of a file.
pub const Event = struct {
    /// A `Name`.
    data: u64,
    reads: bool,
    writes: bool,
    /// It can only tell that there is an error.
    failed: bool,
};

/// An event can be for a file that was closed before.
const Name = packed struct(u64) {
    version: u16,
    address: u48,
};

const Mode = enum(u1) { read, write };

/// What a goroutine is told that waits or wants to. Package internal/poll has the same numbers.
const Outcome = enum(i64) { ready, closing, timeout, not_pollable };

/// A file that goroutines wait for. It is not an object, and is used again for other files.
const Descriptor = struct {
    mutex: std.atomic.Mutex = .unlocked,
    next_free: ?*Descriptor = null,
    fd: std.c.fd_t = -1,
    /// Changes when the file is closed.
    version: u16 = 0,
    is_closing: bool = true,
    has_failed: bool = false,
    sides: [2]Side = .{ .{ .mode = .read }, .{ .mode = .write } },

    const Side = struct {
        mode: Mode,
        state: union(enum) { idle, ready, waiting: *Goroutine } = .idle,
        /// 0 if there is none, and -1 when it is over.
        deadline: i64 = 0,
        timer: timers.Timer = .{ .run = &expire, .home = undefined },

        /// Lets its goroutine go on, if one waits.
        fn stop(side: *Side, is_ready: bool) ?*Goroutine {
            const g = switch (side.state) {
                .waiting => |g| g,
                .ready => return null,
                .idle => null,
            };
            side.state = if (is_ready) .ready else .idle;
            if (g != null) _ = waiters.fetchSub(1, .seq_cst);
            return g;
        }

        /// A deadline can have changed until this has the lock.
        fn expire(t: *timers.Timer, _: i64) void {
            const side: *Side = @fieldParentPtr("timer", t);
            t.home.unlock();
            const d = side.descriptor();
            d.lock();
            const is_over = side.deadline > 0 and side.deadline <= timers.now();
            if (is_over) side.deadline = -1;
            const g = if (is_over) side.stop(false) else null;
            d.unlock();
            if (g) |waiting| scheduler.makeReady(waiting);
        }

        fn descriptor(side: *Side) *Descriptor {
            const sides: *[2]Side = @ptrCast(@as([*]Side, @ptrCast(side)) - @backingInt(side.mode));
            return @alignCast(@fieldParentPtr("sides", sides));
        }

        /// With the lock of the descriptor. Returns when `expect` has to get the new time, or 0.
        fn setDeadline(side: *Side, deadline: i64) i64 {
            side.deadline = deadline;
            side.timer.home.lock();
            defer side.timer.home.unlock();
            _ = side.timer.remove();
            return if (deadline > 0 and side.timer.insert(deadline)) deadline else 0;
        }
    };

    fn lock(d: *Descriptor) void {
        lockSpinning(&d.mutex);
    }

    fn unlock(d: *Descriptor) void {
        d.mutex.unlock();
    }

    fn unlockParked(d: ?*anyopaque) void {
        unlock(@ptrCast(@alignCast(d)));
    }

    /// Why a goroutine cannot wait.
    fn problem(d: *const Descriptor, mode: Mode) ?Outcome {
        if (d.is_closing) return .closing;
        if (d.sides[@backingInt(mode)].deadline < 0) return .timeout;
        // The next write tells what it is.
        if (mode == .read and d.has_failed) return .not_pollable;
        return null;
    }

    /// Waits until the file is ready. Without `always` it can also be closed or too late.
    fn wait(d: *Descriptor, mode: Mode, always: bool) Outcome {
        const side = &d.sides[@backingInt(mode)];
        while (true) {
            d.lock();
            if (!always) if (d.problem(mode)) |outcome| {
                d.unlock();
                return outcome;
            };
            switch (side.state) {
                .idle => {},
                .ready => {
                    side.state = .idle;
                    d.unlock();
                    return .ready;
                },
                .waiting => fatal("runtime: double wait", .{}),
            }
            side.state = .{ .waiting = goroutine.current().? };
            _ = waiters.fetchAdd(1, .seq_cst);
            scheduler.park(.poll, &unlockParked, d);
        }
    }
};

/// How many goroutines wait for a file.
pub var waiters: std.atomic.Value(u32) = .init(0);

var free_mutex: std.atomic.Mutex = .unlocked;
var first_free: ?*Descriptor = null;

/// Before everything else here. It needs a lock, or only one thread.
pub fn start() void {
    const e = system.open();
    if (e != .SUCCESS) fail("make a queue for events", e);
}

/// Ends the `collect` of another thread, or the next one.
pub const interrupt = system.interrupt;

/// Waits until something happens, or for so long, and returns the goroutines that can go on.
/// Less than 0 is without a limit. It can also return too early.
pub fn collect(nanoseconds: i64) lists.List {
    var list: lists.List = .{};
    var buffer: [max_events]Event = undefined;
    for (system.wait(&buffer, nanoseconds)) |event| {
        const name: Name = @bitCast(event.data);
        const d: *Descriptor = @ptrFromInt(name.address);
        d.lock();
        defer d.unlock();
        if (d.version != name.version) continue;
        d.has_failed = event.failed;
        if (event.reads) if (d.sides[0].stop(true)) |g| list.push(g);
        if (event.writes) if (d.sides[1].stop(true)) |g| list.push(g);
    }
    return list;
}

pub fn fail(what: []const u8, e: std.c.E) noreturn {
    std.debug.print("fatal error: runtime: cannot {s}: {t}\n", .{ what, e });
    std.process.exit(2);
}

fn takeFree() *Descriptor {
    lockSpinning(&free_mutex);
    defer free_mutex.unlock();
    if (first_free == null) {
        const block = std.heap.page_allocator.create([64]Descriptor) catch memory.outOfMemory();
        for (block) |*d| {
            d.* = .{ .next_free = first_free };
            first_free = d;
        }
    }
    const d = first_free.?;
    first_free = d.next_free;
    return d;
}

fn giveFree(d: *Descriptor) void {
    lockSpinning(&free_mutex);
    defer free_mutex.unlock();
    d.next_free = first_free;
    first_free = d;
}

fn modeOf(mode: i64) Mode {
    return if (mode == 'r') .read else .write;
}

// Package runtime calls the following functions, for package internal/poll. That makes sure that
// at most one goroutine reads and one writes, and closes when nobody does.

export fn zgo_poll_start() callconv(.c) void {
    scheduler.watch();
}

export fn zgo_poll_is_own(fd: u64) callconv(.c) i64 {
    return @intFromBool(system.isOwn(std.math.cast(std.c.fd_t, fd) orelse return 0));
}

/// Returns null and the number of the error if the system cannot wait for the file.
export fn zgo_poll_open(fd: u64, errno: *i64) callconv(.c) ?*Descriptor {
    const d = takeFree();
    d.lock();
    d.fd = @intCast(fd);
    d.is_closing = false;
    d.has_failed = false;
    for (&d.sides) |*side| {
        side.state = .idle;
        side.deadline = 0;
        side.timer.home = scheduler.ownTimers();
    }
    const name: Name = .{ .version = d.version, .address = @intCast(@intFromPtr(d)) };
    d.unlock();
    const e = system.add(d.fd, @bitCast(name));
    errno.* = @backingInt(e);
    if (e == .SUCCESS) return d;
    giveFree(d);
    return null;
}

/// After `zgo_poll_unblock`, and before the file is closed.
export fn zgo_poll_close(d: *Descriptor) callconv(.c) void {
    d.lock();
    if (!d.is_closing) fatal("runtime: close polldesc w/o unblock", .{});
    for (d.sides) |side| if (side.state == .waiting) fatal("runtime: blocked goroutine on closing polldesc", .{});
    d.version +%= 1;
    d.unlock();
    system.remove(d.fd);
    giveFree(d);
}

/// Before a goroutine tries to read or write, so that what happens from now on counts.
export fn zgo_poll_reset(d: *Descriptor, mode: i64) callconv(.c) Outcome {
    d.lock();
    defer d.unlock();
    if (d.problem(modeOf(mode))) |outcome| return outcome;
    d.sides[@backingInt(modeOf(mode))].state = .idle;
    return .ready;
}

export fn zgo_poll_wait(d: *Descriptor, mode: i64) callconv(.c) Outcome {
    return d.wait(modeOf(mode), false);
}

/// For when the system goes on with what the goroutine does not want any more.
export fn zgo_poll_wait_canceled(d: *Descriptor, mode: i64) callconv(.c) void {
    _ = d.wait(modeOf(mode), true);
}

/// So many nanoseconds from now for 'r', 'w' or the sum of both. 0 is without a deadline.
export fn zgo_poll_set_deadline(d: *Descriptor, nanoseconds: i64, mode: i64) callconv(.c) void {
    d.lock();
    if (d.is_closing) return d.unlock();
    const deadline = if (nanoseconds > 0) timers.now() +| nanoseconds else @max(nanoseconds, -1);
    var expected: i64 = 0;
    var stopped: [2]?*Goroutine = @splat(null);
    for (&d.sides, &stopped) |*side, *g| {
        if (mode != 'r' + 'w' and modeOf(mode) != side.mode) continue;
        expected = @max(expected, side.setDeadline(deadline));
        if (deadline < 0) g.* = side.stop(false);
    }
    d.unlock();
    if (expected > 0) scheduler.expect(expected);
    for (stopped) |g| if (g) |waiting| scheduler.makeReady(waiting);
}

/// Lets those go on that wait. Nobody can wait after that.
export fn zgo_poll_unblock(d: *Descriptor) callconv(.c) void {
    d.lock();
    if (d.is_closing) fatal("runtime: unblock on closing polldesc", .{});
    d.is_closing = true;
    var stopped: [2]?*Goroutine = undefined;
    for (&d.sides, &stopped) |*side, *g| {
        _ = side.setDeadline(0);
        g.* = side.stop(false);
    }
    d.unlock();
    for (stopped) |g| if (g) |waiting| scheduler.makeReady(waiting);
}
