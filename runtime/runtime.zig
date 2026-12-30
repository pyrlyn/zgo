//! The runtime of a compiled Go program.

pub const abi = @import("abi.zig");

comptime {
    _ = @import("compare.zig");
}

test {
    _ = abi;
}
