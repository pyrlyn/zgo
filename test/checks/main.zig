//! Prints what the functions of a package that zgo compiled give or how they
//! panic, like main.go. A test has given them the calling convention of C.

const std = @import("std");
const abi = @import("runtime").abi;
const print = @import("attempt").print;

const Point = extern struct { x: i32, y: i32 };
const Small = extern struct {
    a: i8,
    p: ?*const i64 = null,
    b: bool = false,
    f: f32 = 0,
    half: [3]Point = @splat(.{ .x = 0, .y = 0 }),
    /// Behind a last field without a size.
    end: u8 = 0,
};

fn Slice(comptime T: type) type {
    return extern struct {
        ptr: ?[*]const T = null,
        len: i64 = 0,
        cap: i64 = 0,
    };
}

const Input = extern struct {
    ints: Slice(i64),
    smalls: Slice(Small),
    empties: Slice(u8),
    nothing: Slice(i16) = .{},
    text: abi.String,
    array: *const [5]i16,
    small: *const Small,
    no_array: ?*const [5]i16 = null,
    no_large: ?*const anyopaque = null,
    no_int: ?*const i64 = null,
    anys: [9]abi.Interface,
    shape: abi.Interface,
    no_shape: abi.Interface = .{ .table = null, .data = null },
    bytes: [7]u8,
};

extern fn zgo_test_Index(*const Input, i64, i64) i64;
extern fn zgo_test_Slice(*const Input, i64, i64, i64, i64) i64;
extern fn zgo_test_Pointer(*const Input, i64, i64) i64;
extern fn zgo_test_Assert(*const Input, i64, i64) i64;
extern fn zgo_test_Call(*const Input, i64, i64) i64;
extern fn zgo_test_Dynamic(*const Input, i64, i64) i64;
extern fn zgo_test_Defer(*const Input, i64, i64) i64;
extern fn zgo_test_Range(*const Input, i64, i64) i64;

fn descriptor(comptime name: []const u8) *const abi.Type {
    return @extern(*const abi.Type, .{ .name = "type:" ++ name });
}

fn any(comptime name: []const u8, data: *const anyopaque) abi.Interface {
    return .{ .table = descriptor(name), .data = data };
}

const cases = "example.com/checks/cases.";

const number: i64 = 77;
const half: [3]Point = .{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 }, .{ .x = 5, .y = 6 } };
var ints = [_]i64{ 1, 2, 3, 4, 5 };
var smalls = [_]Small{
    .{ .a = 1, .p = &number, .f = 1.5, .half = half },
    .{ .a = -2, .b = true, .f = -8, .half = .{ .{ .x = 7, .y = 8 }, .{ .x = 9, .y = 10 }, .{ .x = 11, .y = 12 } } },
    .{ .a = 3 },
};
var changed_number = number;
var small: Small = .{ .a = 1, .p = &changed_number, .b = true, .half = half };
var array = [_]i16{ 10, -20, 30, -40, 50 };

pub fn main(init: std.process.Init) !void {
    const int_slice: Slice(i64) = .{ .ptr = &ints, .len = 4, .cap = 5 };
    const text = "text";
    const string: abi.String = .{ .ptr = text, .len = text.len };
    const itab: abi.Itab = .{ .interface = descriptor(cases ++ "Shape"), .type = descriptor("*" ++ cases ++ "Square") };
    const input: Input = .{
        .ints = int_slice,
        .smalls = .{ .ptr = &smalls, .len = 3, .cap = 3 },
        .empties = .{ .ptr = "", .len = 3, .cap = 6 },
        .text = .{ .ptr = "h\xc3\xa9ll\xff", .len = 6 },
        .array = &array,
        .small = &small,
        .anys = .{
            .{ .table = null, .data = null },
            any("int", &@as(i64, 42)),
            any(cases ++ "Point", &Point{ .x = 3, .y = 4 }),
            any("*int64", &number),
            any(cases ++ "One", &number),
            any(cases ++ "Number", &@as(i64, 9)),
            any("string", &string),
            any("[]int64", &int_slice),
            any("[3]int32", &[3]i32{ 1, 2, 3 }),
        },
        .shape = .{ .table = &itab, .data = &@as(i64, 6) },
        .bytes = .{ 1, 2, 3, 4, 5, 6, 200 },
    };

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        _ = switch (std.meta.stringToEnum(enum { Index, Slice, Pointer, Assert, Call, Dynamic, Defer, Range }, args[1]).?) {
            .Index => zgo_test_Index(&input, 0, 4),
            .Slice => zgo_test_Slice(&input, 0, 2, 1, 4),
            .Pointer => zgo_test_Pointer(&input, 0, 0),
            .Assert => zgo_test_Assert(&input, 0, 2),
            .Call => zgo_test_Call(&input, 3, 1),
            .Dynamic => zgo_test_Dynamic(&input, 3, 7),
            .Defer => zgo_test_Defer(&input, 1, 1),
            .Range => zgo_test_Range(&input, 0, 1),
        };
        return;
    }

    for (0..22) |n| for ([_]i64{ std.math.minInt(i64), -1, 0, 1, 2, 3, 4, 5, 9, 200, 1 << 61, std.math.maxInt(i64) }) |i| {
        try attempt("Index", zgo_test_Index, &input, n, .{i});
    };
    const bounds = [_]i64{ -2, 0, 2, 4, 5, 6 };
    for (0..17) |n| for (bounds) |i| for (bounds) |j| for (bounds) |k| {
        if (k != 0) switch (n) {
            0, 1, 5, 6, 13 => {},
            else => continue,
        };
        try attempt("Slice", zgo_test_Slice, &input, n, .{ i, j, k });
    };
    for (0..17) |n| for (0..6) |i| try attempt("Pointer", zgo_test_Pointer, &input, n, .{@as(i64, @intCast(i))});
    for (0..20) |n| for (0..9) |i| try attempt("Assert", zgo_test_Assert, &input, n, .{@as(i64, @intCast(i))});
    for (0..9) |n| for (0..2) |i| try attempt("Range", zgo_test_Range, &input, n, .{@as(i64, @intCast(i))});
    for (0..6) |n| for (0..3) |i| try attempt("Defer", zgo_test_Defer, &input, n, .{@as(i64, @intCast(i))});
    for (0..12) |n| for (0..2) |i| try attempt("Call", zgo_test_Call, &input, n, .{@as(i64, @intCast(i))});
    for (0..19) |n| for (0..9) |i| try attempt("Dynamic", zgo_test_Dynamic, &input, n, .{@as(i64, @intCast(i))});
}

fn attempt(name: []const u8, function: anytype, input: *const Input, n: usize, args: anytype) !void {
    try @import("attempt").attempt(name, .{n} ++ args, result, .{ function, .{ input, @as(i64, @intCast(n)) } ++ args });
}

fn result(function: anytype, args: anytype) void {
    print("{d}\n", .{@call(.auto, function, args)});
}
