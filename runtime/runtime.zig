//! The runtime of a compiled Go program.

pub const abi = @import("abi.zig");

comptime {
    _ = @import("arithmetic.zig");
    _ = @import("compare.zig");
}

test {
    _ = abi;
}
