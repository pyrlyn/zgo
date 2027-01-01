//! The ways to compare and hash values, for the descriptors of types.

const std = @import("std");
const abi = @import("abi.zig");
const memory = @import("memory.zig");
const rc = @import("rc/objects.zig");
const Comparison = abi.Comparison;
const Type = abi.Type;
const Wyhash = std.hash.Wyhash;
const fail = @import("panic.zig").fail;

comptime {
    for (std.enums.values(Comparison.How)) |how| {
        const functions = Functions(how);
        @export(&Comparison{ .equal = functions.equal, .hash = functions.hash }, .{ .name = how.symbol() });
    }
}

fn Functions(comptime how: Comparison.How) type {
    return switch (how) {
        .bytes => Bytes,
        .string => String,
        .float32 => Float(f32),
        .float64 => Float(f64),
        .any => Interface(false),
        .interface => Interface(true),
        .parts => Parts,
    };
}

/// Whether values of the type, which can be compared, are compared like this.
pub fn is(t: *const Type, comptime how: Comparison.How) bool {
    return t.comparison.?.equal == &Functions(how).equal;
}

/// The type of what is in the value and has no hash, so that hashing it would panic.
pub fn unhashable(t: *const Type, value: *const anyopaque) ?*const Type {
    inline for (.{ .any, .interface }) |how| if (is(t, how)) {
        const in = Functions(how);
        const dynamic = in.dynamicType(value) orelse return null;
        return if (dynamic.comparison == null) dynamic else unhashable(dynamic, in.data(dynamic, value));
    };
    if (is(t, .parts)) for (t.parts.get()) |part| {
        const part_type = part.type orelse continue;
        for (0..part.count) |i| {
            if (unhashable(part_type, Parts.at(value, part.offset + i * part_type.size))) |found| return found;
        }
    };
    return null;
}

/// 1 if the values are equal. Panics if they have interfaces with values that
/// cannot be compared.
export fn zgo_equal(t: *const Type, a: *const anyopaque, b: *const anyopaque) callconv(.c) i32 {
    rc.check(@intFromPtr(a), t.size);
    rc.check(@intFromPtr(b), t.size);
    return @intFromBool(t.comparison.?.equal(t, a, b));
}

const Bytes = struct {
    fn equal(t: *const Type, a: *const anyopaque, b: *const anyopaque) callconv(.c) bool {
        return std.mem.eql(u8, bytes(a, t.size), bytes(b, t.size));
    }

    fn hash(t: *const Type, value: *const anyopaque, seed: u64) callconv(.c) u64 {
        return Wyhash.hash(seed, bytes(value, t.size));
    }
};

pub const String = struct {
    pub fn equal(_: *const Type, a: *const anyopaque, b: *const anyopaque) callconv(.c) bool {
        return std.mem.eql(u8, get(a), get(b));
    }

    pub fn hash(_: *const Type, value: *const anyopaque, seed: u64) callconv(.c) u64 {
        return Wyhash.hash(seed, get(value));
    }

    fn get(value: *const anyopaque) []const u8 {
        return memory.textOf(as(abi.String, value).*);
    }
};

fn Float(comptime F: type) type {
    return struct {
        fn equal(_: *const Type, a: *const anyopaque, b: *const anyopaque) callconv(.c) bool {
            return as(F, a).* == as(F, b).*;
        }

        fn hash(_: *const Type, value: *const anyopaque, seed: u64) callconv(.c) u64 {
            // Both zeros are equal, and adding makes them the same. NaNs are
            // not equal to anything, so any number is right. With different
            // ones, a map with many NaNs stays fast.
            const f = as(F, value).* + 0.0;
            if (f != f) {
                nans +%= 1;
                return Wyhash.hash(seed, std.mem.asBytes(&nans));
            }
            return Wyhash.hash(seed, std.mem.asBytes(&f));
        }

        threadlocal var nans: u64 = 0;
    };
}

fn Interface(comptime has_methods: bool) type {
    return struct {
        fn equal(_: *const Type, a: *const anyopaque, b: *const anyopaque) callconv(.c) bool {
            const t = dynamicType(a) orelse return dynamicType(b) == null;
            if (dynamicType(b) != t) return false;
            const comparison = t.comparison orelse fail("comparing uncomparable type {s}", .{t.name.get()});
            return comparison.equal(t, data(t, a), data(t, b));
        }

        fn hash(_: *const Type, value: *const anyopaque, seed: u64) callconv(.c) u64 {
            const t = dynamicType(value) orelse return seed;
            const comparison = t.comparison orelse fail("hash of unhashable type {s}", .{t.name.get()});
            return comparison.hash(t, data(t, value), seed ^ t.hash);
        }

        fn dynamicType(value: *const anyopaque) ?*const Type {
            const table = as(abi.Interface, value).table orelse return null;
            return if (has_methods) as(abi.Itab, table).type else as(Type, table);
        }

        fn data(t: *const Type, value: *const anyopaque) *const anyopaque {
            const interface = as(abi.Interface, value);
            return if (t.flags.direct) @ptrCast(&interface.data) else interface.data.?;
        }
    };
}

const Parts = struct {
    fn equal(t: *const Type, a: *const anyopaque, b: *const anyopaque) callconv(.c) bool {
        for (t.parts.get()) |part| {
            const part_type = part.type orelse {
                if (!std.mem.eql(u8, bytes(at(a, part.offset), part.count), bytes(at(b, part.offset), part.count))) return false;
                continue;
            };
            for (0..part.count) |i| {
                const offset = part.offset + i * part_type.size;
                if (!part_type.comparison.?.equal(part_type, at(a, offset), at(b, offset))) return false;
            }
        }
        return true;
    }

    fn hash(t: *const Type, value: *const anyopaque, seed: u64) callconv(.c) u64 {
        var result = seed;
        for (t.parts.get()) |part| {
            const part_type = part.type orelse {
                result = Wyhash.hash(result, bytes(at(value, part.offset), part.count));
                continue;
            };
            for (0..part.count) |i| {
                result = part_type.comparison.?.hash(part_type, at(value, part.offset + i * part_type.size), result);
            }
        }
        return result;
    }

    fn at(value: *const anyopaque, offset: u64) *const anyopaque {
        return bytes(value, offset + 1)[offset..].ptr;
    }
};

fn as(comptime T: type, value: *const anyopaque) *const T {
    return @ptrCast(@alignCast(value));
}

fn bytes(value: *const anyopaque, len: u64) []const u8 {
    return @as([*]const u8, @ptrCast(value))[0..len];
}
