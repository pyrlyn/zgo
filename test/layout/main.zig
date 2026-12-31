//! Reads the descriptors of two objects that a test made with zgo, and prints
//! the types like main.go. With an argument it compares two values that Go
//! cannot compare.

const std = @import("std");
const abi = @import("runtime").abi;
const Objects = @import("runtime").rc.Objects;
const Type = abi.Type;

const Table = extern struct { len: u64, types: [1 << 16]*const Type };

extern const zgo_test_types: Table;
extern const zgo_test_again: Table;
extern const zgo_compare_bytes: abi.Comparison;

pub fn main(init: std.process.Init) !void {
    const types = zgo_test_types.types[0..zgo_test_types.len];
    const again = zgo_test_again.types[0..zgo_test_again.len];
    if (init.minimal.args.vector.len > 1) {
        const any = find(types, "interface {}");
        const value = [1]abi.Interface{.{ .table = find(types, "[]int"), .data = &@as(u64, 0) }};
        _ = any.comparison.?.equal(any, &value, &value);
        return;
    }

    if (types.len != again.len) return error.TestUnexpectedResult;
    for (types, again) |a, b| {
        if (a != b) std.process.fatal("two descriptors for {s}", .{a.name.get()});
    }
    try testComparisons(types);
    for (types) |t| try testRelease(t);

    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    for (types, 0..) |t, i| try print(&out.interface, i, t);
    try out.interface.flush();
}

fn find(types: []const *const Type, name: []const u8) *const Type {
    for (types) |t| if (std.mem.eql(u8, t.name.get(), name)) return t;
    std.process.fatal("no type has the name {s}", .{name});
}

fn print(w: *std.Io.Writer, i: usize, t: *const Type) !void {
    try w.print("{d} size {d} align {d} pointers ", .{ i, t.size, t.alignment });
    var words: u64 = 0;
    var references = t.references(t.size);
    while (references.next()) |offset| : (words = offset / abi.word + 1) {
        try w.splatByteAll('0', offset / abi.word - words);
        try w.writeByte('1');
    }
    if (t.comparison) |comparison| {
        try w.writeAll(" comparable");
        if (comparison == &zgo_compare_bytes) try w.writeAll(" bytes");
    }
    if (t.flags.direct) try w.writeAll(" direct");
    if (t.kind == .@"struct") {
        try w.writeAll(" offsets");
        for (t.reflection.?.fields.get()) |field| try w.print(" {d}", .{field.offset});
    }
    try w.print(" name {s} kind {d} package \"{s}\"", .{ t.name.get(), @backingInt(t.kind), t.package.get() });
    for (t.methods.get()) |method| {
        if (t.kind != .interface and method.name.package.len > 0) continue;
        try w.print(" method {s} {s}", .{ method.name.text.get(), method.type.name.get() });
    }
    try w.writeByte('\n');
}

/// An object with values of the type has to release each reference in them once,
/// and nothing else. main.go says whether these are the right ones.
fn testRelease(t: *const Type) !void {
    const count = 3;
    if (t.size == 0 or t.size > 1 << 20) return;
    errdefer std.debug.print("{s}\n", .{t.name.get()});
    var objects: Objects = .{ .budget = std.math.maxInt(u64) };
    const object: [*]usize = @ptrCast(@alignCast(objects.allocate(t, count * t.size).?));
    const words = object[0..@intCast(count * t.size / abi.word)];
    var byte = t.*;
    byte.pointer_bytes = 0;
    const other = @intFromPtr(objects.allocate(&byte, 8).?);
    @memset(words, other);
    var references = t.references(count * t.size);
    while (references.next()) |offset| {
        words[@intCast(offset / abi.word)] = @intFromPtr(objects.allocate(&byte, 8).?);
    }
    objects.release(@intFromPtr(object));
    try std.testing.expectEqual(1, objects.live);
    objects.release(other);
    try std.testing.expectEqual(0, objects.live);
}

const seed = 12345;

fn expect(t: *const Type, equal: bool, a: *const anyopaque, b: *const anyopaque) !void {
    const comparison = t.comparison.?;
    errdefer std.debug.print("{s}\n", .{t.name.get()});
    try std.testing.expectEqual(equal, comparison.equal(t, a, b));
    try std.testing.expectEqual(equal, comparison.hash(t, a, seed) == comparison.hash(t, b, seed));
    try std.testing.expect(comparison.hash(t, a, seed) != comparison.hash(t, a, seed + 1));
}

fn string(text: []const u8) abi.String {
    return .{ .ptr = text.ptr, .len = text.len };
}

fn testComparisons(types: []const *const Type) !void {
    // Equal texts at different addresses.
    var text = "text".*;
    const s1 = string("text");
    const s2 = string(&text);
    const s3 = string("texts");
    const empty: abi.String = .{ .ptr = undefined, .len = 0 };
    const string_type = find(types, "string");
    try expect(string_type, true, &s1, &s2);
    try expect(string_type, false, &s1, &s3);
    try expect(string_type, false, &s1, &empty);
    try expect(string_type, true, &empty, &string(""));

    const nan = std.math.nan(f64);
    const float_type = find(types, "float64");
    try expect(float_type, true, &@as(f64, 0.0), &@as(f64, -0.0));
    try expect(float_type, false, &nan, &nan);
    const complex_type = find(types, "complex64");
    try expect(complex_type, true, &[2]f32{ 1, -0.0 }, &[2]f32{ 1, 0 });
    try expect(complex_type, false, &[2]f32{ 1, 2 }, &[2]f32{ 1, 3 });

    // Padding and blank fields do not count.
    const Padded = extern struct { a: u8, padding: [3]u8 = @splat(0), b: u32, blank: u32 = 0, c: abi.String, d: [2]abi.String };
    const padded_type = find(types, "struct { a uint8; b int32; _ int32; c string; d [2]string }");
    try std.testing.expectEqual(@sizeOf(Padded), padded_type.size);
    const p: Padded = .{ .a = 1, .b = 2, .c = s1, .d = .{ s1, s3 } };
    var other = p;
    other.padding = @splat(9);
    other.blank = 9;
    other.c = s2;
    try expect(padded_type, true, &p, &other);
    other.d[1] = s1;
    try expect(padded_type, false, &p, &other);
    other = p;
    other.b = 3;
    try expect(padded_type, false, &p, &other);

    const int_type = find(types, "int");
    const pointer_type = find(types, "*int");
    const any_type = find(types, "interface {}");
    // Constants of their own could have one address.
    const numbers = [_]u64{ 1, 1, 2 };
    const one = &numbers[0];
    const again = &numbers[1];
    const two = &numbers[2];
    const nil: abi.Interface = .{ .table = null, .data = null };
    const int: abi.Interface = .{ .table = int_type, .data = one };
    try expect(any_type, true, &nil, &nil);
    try expect(any_type, false, &nil, &int);
    try expect(any_type, true, &int, &abi.Interface{ .table = int_type, .data = again });
    try expect(any_type, false, &int, &abi.Interface{ .table = int_type, .data = two });
    // The same bytes, but another type.
    try expect(any_type, false, &int, &abi.Interface{ .table = find(types, "uint"), .data = one });
    // The data word of these is the value.
    try expect(any_type, false, &abi.Interface{ .table = pointer_type, .data = one }, &abi.Interface{ .table = pointer_type, .data = again });
    try expect(any_type, true, &abi.Interface{ .table = pointer_type, .data = one }, &abi.Interface{ .table = pointer_type, .data = one });

    const error_type = find(types, "error");
    const itab: abi.Itab = .{ .interface = error_type, .type = int_type };
    try expect(error_type, true, &abi.Interface{ .table = &itab, .data = one }, &abi.Interface{ .table = &itab, .data = again });
    try expect(error_type, false, &abi.Interface{ .table = &itab, .data = one }, &nil);
}
