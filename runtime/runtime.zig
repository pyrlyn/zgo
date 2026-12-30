//! The runtime of a compiled Go program.

pub const abi = @import("abi.zig");

comptime {
    _ = @import("arithmetic.zig");
    _ = @import("compare.zig");
    _ = @import("panic.zig");
}

test {
    _ = abi;
    _ = @import("panic.zig");
}
