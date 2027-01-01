//! The root of libzgort-rcdebug.a: the same runtime with the checks of `zgo build -rcdebug`.

const entry = @import("entry.zig");

pub const checks_references = true;
pub const std_options = entry.std_options;

/// The code of a program calls this before it uses so many bytes at the address.
export fn zgo_check(address: usize, size: u64) callconv(.c) void {
    @import("runtime.zig").rc.check(address, size);
}
