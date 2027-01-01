//! The runtime of a compiled Go program.

pub const abi = @import("abi.zig");
pub const memory = @import("memory.zig");
pub const trace = @import("trace.zig");
pub const rc = @import("rc/objects.zig");
pub const goroutine = @import("sched/goroutine.zig");
pub const netpoll = @import("netpoll/netpoll.zig");
pub const scheduler = @import("sched/scheduler.zig");
pub const stack = @import("sched/stack.zig");
pub const timer = @import("timer/timer.zig");

comptime {
    _ = @import("arithmetic.zig");
    _ = @import("atomic.zig");
    _ = @import("chan/chan.zig");
    _ = @import("chan/select.zig");
    _ = @import("compare.zig");
    _ = @import("interface.zig");
    _ = @import("map/map.zig");
    _ = memory;
    _ = netpoll;
    _ = @import("panic.zig");
    _ = @import("print.zig");
    _ = @import("reflection.zig");
    _ = scheduler;
    _ = @import("sched/semaphore.zig");
    _ = @import("slice.zig");
    _ = @import("string.zig");
    _ = timer;
}

test {
    _ = abi;
    _ = memory;
    _ = trace;
    _ = @import("alloc/heap.zig");
    _ = @import("interface.zig");
    _ = @import("map/map.zig");
    _ = @import("print.zig");
    _ = @import("random.zig");
    _ = rc;
    _ = goroutine;
    _ = @import("sched/queue.zig");
    _ = @import("sched/semaphore.zig");
    _ = stack;
}
