//! The runtime of a compiled Go program.

pub const abi = @import("abi.zig");
pub const trace = @import("trace.zig");
pub const Objects = @import("rc/objects.zig").Objects;

comptime {
    _ = @import("arithmetic.zig");
    _ = @import("compare.zig");
    _ = @import("interface.zig");
    _ = @import("memory.zig");
    _ = @import("panic.zig");
    _ = @import("print.zig");
    _ = @import("slice.zig");
    _ = @import("string.zig");
}

test {
    _ = abi;
    _ = trace;
    _ = @import("memory.zig");
    _ = @import("alloc/heap.zig");
    _ = @import("interface.zig");
    _ = @import("print.zig");
    _ = Objects;
}
