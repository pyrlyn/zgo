//! Prints what the functions of a package that zgo compiled give for many
//! values, like main.go. A test has given them the calling convention of C.

const std = @import("std");
const Writer = std.Io.Writer;

comptime {
    _ = @import("runtime");
}

extern fn zgo_test_Integer(u64, u64, u64, u64) u64;
extern fn zgo_test_Shift(u64, u64, u64, u64, u64) u64;
extern fn zgo_test_Convert(u64, u64, u64) u64;
extern fn zgo_test_ToFloat(u64, u64, u64) f64;
extern fn zgo_test_FromFloat(u64, u64, u64) u64;
extern fn zgo_test_Large(u64) u64;
extern fn zgo_test_Saturate(u64) u64;
extern fn zgo_test_Float(u64, u64, u64, u64) f64;
extern fn zgo_test_ComplexReal(u64, u64, u64, u64, u64, u64) f64;
extern fn zgo_test_ComplexImag(u64, u64, u64, u64, u64, u64) f64;
extern fn zgo_test_Constant(u64, u64) u64;
extern fn zgo_test_Control(u64, u64) u64;
extern fn zgo_test_Divide(u64, u64) u64;
extern fn zgo_test_Remainder(u64, u64) u64;
extern fn zgo_test_Left(u64, u64) u64;
extern fn zgo_test_Right(u64, u64) u64;

// From operations.mir.
extern fn zgo_test_switch(i64, i64, i64) i64;
extern fn zgo_test_parts(i64, f64) i64;
extern fn zgo_test_shift(i64, i64) i64;
extern fn zgo_test_data(i64) i64;
extern fn zgo_test_counts([*]u8) [*]u8;
extern fn zgo_test_yield(i64) i64;
extern fn zgo_test_unwind(i64, i64) i64;

/// Of libunwind or of the system. A panic needs only these fields of an exception.
extern fn _Unwind_ForcedUnwind(exception: *[8]u64, stop: *const fn (c_int, c_int, u64, *[8]u64, *anyopaque, ?*anyopaque) callconv(.c) c_int, argument: ?*anyopaque) callconv(.c) c_int;
var exception: [8]u64 align(16) = @splat(0);
var notes: u32 = 0;

fn goOn(_: c_int, _: c_int, _: u64, _: *[8]u64, _: *anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    return 0;
}

export fn zgo_test_raise(x: i64, at: i64) callconv(.c) i64 {
    if (x == at) _ = _Unwind_ForcedUnwind(&exception, &goOn, null);
    return 2 * x;
}

export fn zgo_test_note() callconv(.c) void {
    notes += 1;
}

const kinds = 12;
const edges = 16;
const parts = 8;

pub fn main(init: std.process.Init) !void {
    var buffer: [1 << 16]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    const w = &out.interface;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        const y: u64 = @bitCast(@as(i64, -1));
        try w.print("{d}\n", .{switch (std.meta.stringToEnum(enum { Divide, Remainder, Left, Right }, args[1]).?) {
            .Divide => zgo_test_Divide(1, 0),
            .Remainder => zgo_test_Remainder(1, 0),
            .Left => zgo_test_Left(1, y),
            .Right => zgo_test_Right(1, y),
        }});
        try w.flush();
        return;
    }

    try each(w, "Integer", zgo_test_Integer, .{ kinds, 19, edges, edges });
    try each(w, "Shift", zgo_test_Shift, .{ kinds, kinds, 2, edges, 20 });
    try each(w, "Convert", zgo_test_Convert, .{ kinds, kinds, edges });
    try each(w, "ToFloat", zgo_test_ToFloat, .{ 10, 2, edges });
    try each(w, "FromFloat", zgo_test_FromFloat, .{ 2, kinds, 14 });
    try each(w, "Large", zgo_test_Large, .{6});
    try each(w, "Float", zgo_test_Float, .{ 2, 11, edges, edges });
    for (0..2) |single| for (0..8) |op| for (0..parts) |a| for (0..parts) |b| for (0..parts) |c| for (0..parts) |d| {
        const list: []const u64 = &.{ single, op, a, b, c, d };
        try line(w, "ComplexReal", list, zgo_test_ComplexReal(single, op, a, b, c, d));
        try line(w, "ComplexImag", list, zgo_test_ComplexImag(single, op, a, b, c, d));
    };
    try each(w, "Constant", zgo_test_Constant, .{ 22, 256 });
    for (0..22) |i| for (0..4) |v| try line(w, "Constant", &.{ i, v }, zgo_test_Constant(i, (v << 62) + v));
    try each(w, "Control", zgo_test_Control, .{ 9, 20 });
    try w.flush();

    // Not what stock Go gives on every processor.
    const saturated: []const i64 = &.{ std.math.maxInt(i64), std.math.minInt(i64), 0, -1, 255, -128, 1, 0 };
    for (saturated, 0..) |expected, i| {
        const actual: i64 = @bitCast(zgo_test_Saturate(i));
        if (actual != expected) std.process.fatal("Saturate {d}: {d} instead of {d}", .{ i, actual, expected });
    }

    // What docs/mir.md says about operations that Go's numbers do not need.
    try std.testing.expectEqual(1, zgo_test_switch(-5, 1, 2));
    try std.testing.expectEqual(2, zgo_test_switch(3, 1, 2));
    try std.testing.expectEqual(1, zgo_test_switch(4, 1, 2));
    try std.testing.expectEqual(1, zgo_test_switch(4, 2, 1));
    try std.testing.expectEqual(1, zgo_test_switch(5, 1, 2));
    try std.testing.expectEqual(2, zgo_test_switch(9, 1, 2));
    try std.testing.expectEqual(7 - 3, zgo_test_parts(-3, 7.5));
    try std.testing.expectEqual(2_064_192, zgo_test_shift(0x81, 9));
    for (1..3) |i| try std.testing.expectEqual(@as(i64, @intCast(1000 + 5 * i - 2 + 's' + 30)), zgo_test_data(5));
    try std.testing.expectEqual(5, zgo_test_yield(5));
    try std.testing.expectEqual(4 * 5 * 1001, zgo_test_unwind(5, 9));
    try std.testing.expectEqual(0, notes);
    for (1..4) |i| {
        try std.testing.expectEqual(-3 * 4 * 1001, zgo_test_unwind(9, 4));
        try std.testing.expectEqual(i, notes);
    }

    const memory = @import("runtime").memory;
    const object = memory.allocate(&memory.no_references, 8);
    try std.testing.expectEqual(object, zgo_test_counts(object));
    memory.objects().release(@intFromPtr(object));
    try std.testing.expectEqual(1, memory.objects().live);
    memory.objects().release(@intFromPtr(object));
    try std.testing.expectEqual(0, memory.objects().live);
}

/// Calls the function with every list of numbers below the limits.
fn each(w: *Writer, name: []const u8, function: anytype, limits: anytype) !void {
    const count = limits.len;
    var args: [count]u64 = @splat(0);
    while (true) {
        var tuple: std.meta.ArgsTuple(@TypeOf(function)) = undefined;
        inline for (&tuple, args) |*element, arg| element.* = arg;
        try line(w, name, &args, @call(.auto, function, tuple));
        var i: usize = count;
        while (i > 0) : (i -= 1) {
            args[i - 1] += 1;
            if (args[i - 1] < @as([count]u64, limits)[i - 1]) break;
            args[i - 1] = 0;
        }
        if (i == 0) return;
    }
}

fn line(w: *Writer, name: []const u8, args: []const u64, result: anytype) !void {
    try w.print("{s} [", .{name});
    for (args, 0..) |arg, i| try w.print("{s}{d}", .{ if (i > 0) " " else "", arg });
    const bits: u64 = if (@TypeOf(result) != f64)
        result
    else if (std.math.isNan(result))
        1 // The bits of a NaN depend on the processor.
    else
        @bitCast(result);
    try w.print("] = {x}\n", .{bits});
}
