//! Prints what the functions of a package that zgo compiled give or how they
//! panic, like main.go. A test has given them the calling convention of C.

const std = @import("std");
const attempt = @import("attempt").attempt;
const print = @import("attempt").print;

const rc = @import("runtime").rc;

pub const counts_added_references = true;

const Text = [8192]u8;
const Function = fn (*Text, i64, i64, i64) callconv(.c) i64;

extern fn zgo_test_Capacity(*Text, i64, i64, i64) i64;
extern fn zgo_test_Slices(*Text, i64, i64, i64) i64;
extern fn zgo_test_Make(*Text, i64, i64, i64) i64;
extern fn zgo_test_Strings(*Text, i64, i64, i64) i64;
extern fn zgo_test_Capacities(*Text, i64) i64;
extern fn zgo_test_Rune(*Text, i64) i64;
extern fn zgo_test_Extremes(*Text, i64, i64, i64) i64;
extern fn zgo_test_Equal(*Text, i64, i64) i64;
extern fn zgo_test_End(*Text, i64, i64, i64) i64;
extern fn zgo_test_Large(*Text, i64, i64) i64;
extern fn zgo_test_Counts(i64, i64) i64;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1) {
        var text: Text = undefined;
        _ = zgo_test_Make(&text, 0, -1, 0);
        return;
    }

    for (0..12) |kind| for ([_]i64{ 0, 1, 2, 5, 17, 100, 255, 256, 257, 1000, 3000 }) |count| {
        for ([_]i64{ 0, 1, 3, 40, 700, 5000 }) |more| try show("Capacity", zgo_test_Capacity, .{ @as(i64, @intCast(kind)), count, more });
    };
    try each("Slices", zgo_test_Slices, 15, 8, 8);
    const lengths = [_]i64{ std.math.minInt(i64), -1, 0, 1, 5, 300, 1 << 50, 1 << 61, std.math.maxInt(i64) };
    for (0..11) |n| for (lengths) |len| for (lengths) |cap| try show("Make", zgo_test_Make, .{ @as(i64, @intCast(n)), len, cap });
    try each("Strings", zgo_test_Strings, 12, 12, 12);
    for ([_]i64{ 0, 1, 7, 8, 9, 31, 32, 33, 500, 512, 513, 1100, 8100, 32000, 32760, 32761, 32768, 32769, 41000 }) |count| {
        try show("Capacities", zgo_test_Capacities, .{count});
    }
    for ([_]i64{
        std.math.minInt(i64), -1,     0,      'a',    0x7f,    0x80,     0x7ff,    0x800,           0xd7ff,
        0xd800,               0xdfff, 0xe000, 0xffff, 0x10000, 0x10ffff, 0x110000, (1 << 32) + 'a', std.math.maxInt(i64),
    }) |x| try show("Rune", zgo_test_Rune, .{x});
    try each("Extremes", zgo_test_Extremes, 8, 8, 4);
    for (0..7) |n| for (0..8) |i| try show("Equal", zgo_test_Equal, .{ @as(i64, @intCast(n)), @as(i64, @intCast(i)) });
    try each("End", zgo_test_End, 8, 9, 9);
    for (0..6) |n| for (0..8) |i| try show("Large", zgo_test_Large, .{ @as(i64, @intCast(n)), @as(i64, @intCast(i)) });
    for (0..10) |n| for (0..12) |i| try show("Counts", counts, .{ @as(i64, @intCast(n)), @as(i64, @intCast(i)) });
}

/// The function says how many references have to be counted, and this shows how
/// many were.
fn counts(text: *Text, n: i64, i: i64) callconv(.c) i64 {
    const before = rc.added;
    const values = zgo_test_Counts(n, i) >> 8;
    return @intCast((std.fmt.bufPrint(text, "{d} {d}", .{ values, rc.added - before }) catch unreachable).len);
}

fn each(name: []const u8, function: *const Function, a: i64, b: i64, c: i64) !void {
    var i: i64 = 0;
    while (i < a) : (i += 1) {
        var j: i64 = 0;
        while (j < b) : (j += 1) {
            var k: i64 = 0;
            while (k < c) : (k += 1) try show(name, function, .{ i, j, k });
        }
    }
}

fn show(name: []const u8, function: anytype, args: anytype) !void {
    try attempt(name, args, result, .{ function, args });
}

fn result(function: anytype, args: anytype) void {
    var text: Text = undefined;
    const len = @call(.auto, function, .{&text} ++ args);
    print("{s}\n", .{text[0..@intCast(len)]});
}
