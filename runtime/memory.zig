//! Objects on the heap. Nothing is freed until T20.

const std = @import("std");
const abi = @import("abi.zig");
const heap = @import("alloc/heap.zig");
const Type = abi.Type;

/// What a program can address. No object is larger.
pub const max_size = 1 << 48;

/// The scheduler (T31) will give each P one. Until then a program has one thread.
var cache: heap.Cache = .{};

/// Every object without a size has this address.
var nothing: u8 = 0;

/// Of strings, and of slices that the runtime makes for bytes and runes.
pub const no_references: Type = .{
    .size = 1,
    .unit = 1,
    .pointer_bytes = 0,
    .pointers = null,
    .hash = 0,
    .alignment = 1,
    .kind = .uint8,
    .flags = .{},
    .drop = null,
    .comparison = null,
    .parts = .{},
    .name = .{},
    .package = .{},
    .methods = .{},
    .reflection = null,
};

/// A new object with so many bytes for values of the type, all zero.
pub fn allocate(t: *const Type, size: u64) [*]u8 {
    if (size == 0) return @ptrCast(&nothing);
    if (size > max_size) outOfMemory();
    const len = @sizeOf(abi.Header) + size;
    const memory = cache.allocate(len) orelse outOfMemory();
    const bytes: [*]u8 = @ptrFromInt(memory.address);
    if (!memory.is_zero) @memset(bytes[0..len], 0);
    const header: *abi.Header = @ptrCast(@alignCast(bytes));
    header.* = .{ .count = 1, .type = t };
    return bytes + @sizeOf(abi.Header);
}

pub fn outOfMemory() noreturn {
    std.debug.print("fatal error: runtime: out of memory\n", .{});
    std.process.exit(2);
}

// Generated code calls the following function.

export fn zgo_alloc(t: *const Type, count: u64) callconv(.c) [*]u8 {
    return allocate(t, std.math.mul(u64, t.size, count) catch outOfMemory());
}
