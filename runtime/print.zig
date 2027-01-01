//! The builtins `print` and `println`.

const std = @import("std");
const abi = @import("abi.zig");
const memory = @import("memory.zig");
const Writer = std.Io.Writer;

/// Writes the values of one statement, which those of others do not
/// interrupt. Like stock Go, it ignores errors.
export fn zgo_print(items: [*]const abi.PrintItem, count: u64, line: i32) callconv(.c) void {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    write(&stderr.file_writer.interface, items[0..count], line != 0) catch {};
}

pub fn write(w: *Writer, items: []const abi.PrintItem, line: bool) Writer.Error!void {
    for (items, 0..) |item, i| {
        if (line and i > 0) try w.writeByte(' ');
        const word = item.words[0];
        switch (item.what) {
            .bool => try w.writeAll(if (word != 0) "true" else "false"),
            .int => try w.print("{d}", .{@as(i64, @bitCast(word))}),
            .uint => try w.print("{d}", .{word}),
            .float32 => try writeFloat(w, float32(word)),
            .float64 => try writeFloat(w, @as(f64, @bitCast(word))),
            .complex64 => try writeComplex(w, float32(word), float32(item.words[1])),
            .complex128 => try writeComplex(w, @as(f64, @bitCast(word)), @as(f64, @bitCast(item.words[1]))),
            .string => try w.writeAll(memory.textOf(.{ .ptr = @ptrFromInt(word), .len = item.words[1] })),
            .pointer => try w.print("0x{x}", .{word}),
            .slice => try w.print("[{d}/{d}]0x{x}", .{ item.words[1], item.words[2], word }),
            .interface => try w.print("(0x{x},0x{x})", .{ word, item.words[1] }),
        }
    }
    if (line) try w.writeByte('\n');
}

fn float32(word: u64) f32 {
    return @bitCast(@as(u32, @truncate(word)));
}

/// The shortest number that reads as `x`, as `strconv` formats it with 'g'.
fn writeFloat(w: *Writer, x: anytype) Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll("NaN");
    if (std.math.isInf(x)) return w.writeAll(if (x < 0) "-Inf" else "+Inf");
    var buffer: [std.fmt.float.min_buffer_size]u8 = undefined;
    const text = std.fmt.float.render(&buffer, x, .{ .mode = .scientific }) catch unreachable;
    const number, const exponent_text = std.mem.cutScalar(u8, text, 'e').?;
    const exponent = std.fmt.parseInt(i32, exponent_text, 10) catch unreachable;
    if (exponent >= -4 and exponent < 6) return w.print("{d}", .{x});
    try w.print("{s}e{c}{d:0>2}", .{ number, @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
}

fn writeComplex(w: *Writer, real: anytype, imag: @TypeOf(real)) Writer.Error!void {
    try w.writeByte('(');
    try writeFloat(w, real);
    if (std.math.isNan(imag) or (std.math.isFinite(imag) and !std.math.signbit(imag))) try w.writeByte('+');
    try writeFloat(w, imag);
    try w.writeAll("i)");
}

test "values have the text of stock Go" {
    const Item = abi.PrintItem;
    const text: [3]u8 = "a\x00b".*;
    const items: []const Item = &.{
        .{ .what = .bool, .words = .{ 1, 0, 0 } },
        .{ .what = .string, .words = .{ @intFromPtr(&text), text.len, 0 } },
        .{ .what = .string, .words = .{ 0, 0, 0 } },
        .{ .what = .pointer, .words = .{ 0, 0, 0 } },
        .{ .what = .slice, .words = .{ 0xbeef, 1, 2 } },
        .{ .what = .interface, .words = .{ 0x10, 0x20, 0 } },
    };
    var buffer: [100]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write(&w, items, true);
    try write(&w, items[0..2], false);
    try std.testing.expectEqualStrings("true a\x00b  0x0 [1/2]0xbeef (0x10,0x20)\ntruea\x00b", w.buffered());
}
