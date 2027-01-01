//! The root of libzgort-rcdebug.a: the same runtime with the checks of `zgo build -rcdebug`.

pub const checks_references = true;

comptime {
    _ = @import("entry.zig");
}

/// The code of a program calls this before it uses so many bytes at the address.
export fn zgo_check(address: usize, size: u64) callconv(.c) void {
    @import("runtime.zig").rc.check(address, size);
}
