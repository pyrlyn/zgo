//! What generated code calls for slices. An address without elements can be
//! anything, also null.

const std = @import("std");
const abi = @import("abi.zig");
const memory = @import("memory.zig");
const rc = @import("rc/objects.zig");
const fail = @import("panic.zig").fail;
const Type = abi.Type;

/// The elements of `make([]T, len, cap)`.
export fn zgo_make_slice(elem: *const Type, len: i64, cap: i64) callconv(.c) [*]u8 {
    // Stock Go prefers the length, as `make([]T, n)` has no other number.
    if (bytesOf(elem, len) == null) fail("makeslice: len out of range", .{});
    const bytes = bytesOf(elem, cap);
    if (bytes == null or cap < len) fail("makeslice: cap out of range", .{});
    return memory.allocate(elem, bytes.?);
}

/// Null if no object can have so many elements.
fn bytesOf(elem: *const Type, count: i64) ?u64 {
    if (count < 0) return null;
    const bytes = std.math.mul(u64, elem.size, @intCast(count)) catch return null;
    return if (bytes > memory.max_size) null else bytes;
}

/// Returned in two registers on every target.
pub const Grown = extern struct { ptr: [*]const u8, cap: u64 };

/// The elements of a slice, with room for `count` more than its length. This
/// takes over the caller's reference to the old ones.
export fn zgo_grow(elem: *const Type, old: ?[*]u8, len: u64, cap: u64, count: u64) callconv(.c) Grown {
    // Both lengths are below 2^63, so the sum fits.
    const new_len = std.math.cast(i64, len + count) orelse tooLong(old);
    defer memory.objects().release(@intFromPtr(old));
    if (elem.size == 0) return .{ .ptr = memory.allocate(elem, 0), .cap = @intCast(new_len) };
    const wanted = bytesOf(elem, newCapacity(new_len, @intCast(cap))) orelse tooLong(old);
    const new_cap = roundUp(wanted, elem.pointer_bytes > 0) / elem.size;
    const new = memory.allocate(elem, new_cap * elem.size);
    if (len > 0) {
        rc.check(@intFromPtr(old), len * elem.size);
        const elements = old.?[0 .. len * elem.size];
        @memcpy(new, elements);
        if (elem.pointer_bytes > 0) {
            // The new array takes the references if nobody else has the old one.
            if (rc.isUnique(@intFromPtr(old))) @memset(elements, 0) else memory.retainAll(elem, new, elements.len);
        }
    }
    return .{ .ptr = new, .cap = new_cap };
}

/// Nothing that is deferred here runs after a panic.
fn tooLong(old: ?[*]u8) noreturn {
    memory.objects().release(@intFromPtr(old));
    fail("growslice: len out of range", .{});
}

/// Twice as many elements, and for long slices closer to a quarter more.
/// Programs can see the capacity, so all of this is as in stock Go.
fn newCapacity(new_len: i64, old_cap: i64) i64 {
    // The capacity has no limit if the elements have no size.
    if (new_len > old_cap *| 2) return new_len;
    const threshold = 256;
    if (old_cap < threshold) return old_cap * 2;
    var cap = old_cap;
    while (cap < new_len) cap +|= @divFloor(cap +| 3 * threshold, 4);
    return cap;
}

/// The size of the object that stock Go would make.
pub fn roundUp(size: u64, has_references: bool) u64 {
    // Stock Go keeps the type of these in front of them.
    const header: u64 = if (has_references and size > 512) 8 else 0;
    if (size > size_classes[size_classes.len - 1] - 8) return std.mem.alignForward(u64, size, 8192);
    for (size_classes) |class| if (class >= size + header) return class - header;
    unreachable;
}

/// `internal/runtime/gc.SizeClassToSize`
const size_classes = [_]u16{
    0,    8,    16,   24,    32,    48,    64,    80,    96,    112,   128,   144,   160,   176,   192,   208,   224,
    240,  256,  288,  320,   352,   384,   416,   448,   480,   512,   576,   640,   704,   768,   896,   1024,  1152,
    1280, 1408, 1536, 1792,  2048,  2304,  2688,  3072,  3200,  3456,  4096,  4864,  5376,  6144,  6528,  6784,  6912,
    8192, 9472, 9728, 10240, 10880, 12288, 13568, 14336, 16384, 18432, 19072, 20480, 21760, 24576, 27264, 28672, 32768,
};

/// For elements with references. Both can be in one array and overlap.
pub export fn zgo_copy(elem: *const Type, to: ?[*]usize, from: ?[*]const usize, count: u64) callconv(.c) void {
    if (count == 0 or to.? == from.?) return;
    rc.check(@intFromPtr(to), count * elem.size);
    rc.check(@intFromPtr(from), count * elem.size);
    const words = count * elem.size / abi.word;
    const is_backward = @intFromPtr(to.?) > @intFromPtr(from.?);
    // No reference is in memory without its count, not even for a moment.
    for (0..words) |n| {
        const i = if (is_backward) words - 1 - n else n;
        const new = from.?[i];
        if (elem.isReference(i)) {
            memory.retain(new);
            const old = to.?[i];
            to.?[i] = new;
            memory.objects().release(old);
        } else to.?[i] = new;
    }
}

/// The same for a source to which the caller gives up its reference. If that was
/// the only one, the elements move.
export fn zgo_move(elem: *const Type, to: ?[*]usize, from: ?[*]usize, count: u64) callconv(.c) void {
    defer memory.objects().release(@intFromPtr(from));
    if (!rc.isUnique(@intFromPtr(from))) return zgo_copy(elem, to, from, count);
    rc.check(@intFromPtr(to), count * elem.size);
    rc.check(@intFromPtr(from), count * elem.size);
    for (0..count * elem.size / abi.word) |i| {
        const old = to.?[i];
        to.?[i] = from.?[i];
        from.?[i] = 0;
        if (elem.isReference(i)) memory.objects().release(old);
    }
}

/// The same for elements that get the zero value.
export fn zgo_clear(elem: *const Type, elements: ?[*]usize, count: u64) callconv(.c) void {
    rc.check(@intFromPtr(elements), count * elem.size);
    for (0..count * elem.size / abi.word) |i| {
        const old = elements.?[i];
        elements.?[i] = 0;
        if (elem.isReference(i)) memory.objects().release(old);
    }
}

/// Panics if `len` values of this size cannot be at the address.
export fn zgo_check_unsafe(address: u64, len: i64, size: u64, is_string: u32) callconv(.c) void {
    const what = if (is_string != 0) "String" else "Slice";
    const bytes = std.math.mul(u64, size, @bitCast(len)) catch std.math.maxInt(u64);
    // The memory ends before address 0.
    const fits = len >= 0 and bytes <= -%address;
    if (len < 0 or (!fits and address != 0)) fail("unsafe.{s}: len out of range", .{what});
    if (address == 0 and len > 0) fail("unsafe.{s}: ptr is nil and len is not zero", .{what});
}
