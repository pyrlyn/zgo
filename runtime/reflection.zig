//! What the overlay calls for values whose type only the run of the program shows. Generated
//! code calls other functions, because it has no references to descriptors.

const abi = @import("abi.zig");
const memory = @import("memory.zig");
const interface = @import("interface.zig");
const slice = @import("slice.zig");
const Type = abi.Type;

/// The address of a new zero value.
export fn zgo_new_value(t: *const Type) callconv(.c) [*]u8 {
    return memory.allocate(t, t.size);
}

/// Gives a variable the value of another one.
export fn zgo_assign(t: *const Type, to: [*]u8, from: [*]const u8) callconv(.c) void {
    if (t.pointer_bytes > 0) return slice.zgo_copy(t, @ptrCast(@alignCast(to)), @ptrCast(@alignCast(from)), 1);
    @memmove(to[0..t.size], from[0..t.size]);
}

/// The table of a type that has all methods of an interface.
export fn zgo_methods(i: *const Type, t: *const Type) callconv(.c) *const abi.Itab {
    return interface.zgo_itab(i, t).?;
}
