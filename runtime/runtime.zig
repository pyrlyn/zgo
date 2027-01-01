//! The runtime of a compiled Go program.

pub const abi = @import("abi.zig");
pub const memory = @import("memory.zig");
pub const trace = @import("trace.zig");
pub const goroutine = @import("sched/goroutine.zig");
pub const stack = @import("sched/stack.zig");
pub const Objects = @import("rc/objects.zig").Objects;

comptime {
    _ = @import("arithmetic.zig");
    _ = @import("compare.zig");
    _ = @import("interface.zig");
    _ = memory;
    _ = @import("panic.zig");
    _ = @import("print.zig");
    _ = @import("slice.zig");
    _ = @import("string.zig");
}

test {
    _ = abi;
    _ = memory;
    _ = trace;
    _ = @import("alloc/heap.zig");
    _ = @import("interface.zig");
    _ = @import("print.zig");
    _ = Objects;
    _ = goroutine;
    _ = stack;
}
