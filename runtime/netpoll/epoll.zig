//! Waits for events of files and sockets on Linux.

const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const netpoll = @import("netpoll.zig");

var queue: c.fd_t = -1;
/// What `interrupt` writes to.
var interrupter: c.fd_t = -1;

/// The `data` of the interrupter. No other event has it.
const interrupt_data = 0;

pub fn open() c.E {
    queue = c.epoll_create1(linux.EPOLL.CLOEXEC);
    if (queue < 0) return c.errno(queue);
    interrupter = c.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (interrupter < 0) return c.errno(interrupter);
    return change(linux.EPOLL.CTL_ADD, interrupter, linux.EPOLL.IN, interrupt_data);
}

/// Reports every change of the file that lets a goroutine go on, and gives `data` with it.
pub fn add(fd: c.fd_t, data: u64) c.E {
    const events = linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.RDHUP | linux.EPOLL.ET;
    return change(linux.EPOLL.CTL_ADD, fd, events, data);
}

pub fn remove(fd: c.fd_t) void {
    // It can fail for a file that is closed already, and that one is gone anyway.
    _ = change(linux.EPOLL.CTL_DEL, fd, 0, 0);
}

/// Ends a `wait`, or the next one.
pub fn interrupt() void {
    const one: u64 = 1;
    // It can only fail because of a signal, or if it has been called very often.
    while (c.errno(c.write(interrupter, @ptrCast(&one), @sizeOf(u64))) == .INTR) {}
}

/// Less than 0 is without a limit. There can be no events before it is over.
pub fn wait(events: *[netpoll.max_events]netpoll.Event, nanoseconds: i64) []netpoll.Event {
    var found: [netpoll.max_events]linux.epoll_event = undefined;
    const milliseconds = std.math.divCeil(i64, nanoseconds, std.time.ns_per_ms) catch unreachable;
    const timeout: c_int = if (nanoseconds < 0) -1 else @intCast(@min(milliseconds, 1_000_000_000));
    const count = c.epoll_wait(queue, &found, found.len, timeout);
    if (count < 0) {
        if (c.errno(count) != .INTR) netpoll.fail("wait for events", c.errno(count));
        return &.{};
    }
    var len: usize = 0;
    for (found[0..@intCast(count)]) |e| {
        if (e.data.u64 == interrupt_data) {
            var times: u64 = undefined;
            _ = c.read(interrupter, @ptrCast(&times), @sizeOf(u64));
            continue;
        }
        const ended = linux.EPOLL.HUP | linux.EPOLL.ERR;
        events[len] = .{
            .data = e.data.u64,
            .reads = e.events & (linux.EPOLL.IN | linux.EPOLL.RDHUP | ended) != 0,
            .writes = e.events & (linux.EPOLL.OUT | ended) != 0,
            .failed = e.events == linux.EPOLL.ERR,
        };
        len += 1;
    }
    return events[0..len];
}

pub fn isOwn(fd: c.fd_t) bool {
    return fd == queue or fd == interrupter;
}

fn change(operation: c_uint, fd: c.fd_t, events: u32, data: u64) c.E {
    var event: linux.epoll_event = .{ .events = events, .data = .{ .u64 = data } };
    return c.errno(c.epoll_ctl(queue, operation, fd, &event));
}
