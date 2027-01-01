//! Waits for events of files and sockets on systems with kqueue.

const std = @import("std");
const c = std.c;
const netpoll = @import("netpoll.zig");
const assert = std.debug.assert;

var queue: c.fd_t = -1;

/// The number of the event that `interrupt` makes.
const interrupt_id = 0;

pub fn open() c.E {
    queue = c.kqueue();
    if (queue < 0) return c.errno(queue);
    // A program that this one starts must not have it.
    _ = c.fcntl(queue, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    return change(&.{event(interrupt_id, c.EVFILT.USER, c.EV.ADD | c.EV.CLEAR, 0, 0)});
}

/// Reports every change of the file that lets a goroutine go on, and gives `data` with it. The
/// system forgets the file when it is closed.
pub fn add(fd: c.fd_t, data: u64) c.E {
    const flags = c.EV.ADD | c.EV.CLEAR;
    const ident: usize = @intCast(fd);
    return change(&.{ event(ident, c.EVFILT.READ, flags, 0, data), event(ident, c.EVFILT.WRITE, flags, 0, data) });
}

pub fn remove(_: c.fd_t) void {}

/// Ends a `wait`, or the next one.
pub fn interrupt() void {
    assert(change(&.{event(interrupt_id, c.EVFILT.USER, 0, c.NOTE.TRIGGER, 0)}) == .SUCCESS);
}

/// Less than 0 is without a limit. There can be no events before it is over.
pub fn wait(events: *[netpoll.max_events]netpoll.Event, nanoseconds: i64) []netpoll.Event {
    var found: [netpoll.max_events]c.Kevent = undefined;
    const timeout: c.timespec = .{
        // A larger one can be an error.
        .sec = @intCast(@min(@divFloor(@max(nanoseconds, 0), std.time.ns_per_s), 1_000_000)),
        .nsec = @intCast(@mod(@max(nanoseconds, 0), std.time.ns_per_s)),
    };
    const count = c.kevent(queue, &found, 0, &found, found.len, if (nanoseconds < 0) null else &timeout);
    if (count < 0) {
        if (c.errno(count) != .INTR) netpoll.fail("wait for events", c.errno(count));
        return &.{};
    }
    var len: usize = 0;
    for (found[0..@intCast(count)]) |e| {
        if (e.filter == c.EVFILT.USER) continue;
        const is_read = e.filter == c.EVFILT.READ;
        events[len] = .{
            .data = e.udata,
            .reads = is_read,
            // Some systems do not report that a pipe cannot be written any more.
            .writes = !is_read or e.flags & c.EV.EOF != 0,
            .failed = e.flags == c.EV.ERROR,
        };
        len += 1;
    }
    return events[0..len];
}

pub fn isOwn(fd: c.fd_t) bool {
    return fd == queue;
}

fn event(ident: usize, filter: anytype, flags: anytype, note: u32, data: u64) c.Kevent {
    return .{ .ident = ident, .filter = filter, .flags = flags, .fflags = note, .data = 0, .udata = data };
}

fn change(changes: []const c.Kevent) c.E {
    var none: [0]c.Kevent = .{};
    return c.errno(c.kevent(queue, changes.ptr, @intCast(changes.len), &none, 0, null));
}
