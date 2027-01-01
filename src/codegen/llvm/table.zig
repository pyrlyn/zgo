//! Makes the tables from which a program finds the functions and lines of its
//! code for a stack trace. runtime/trace.zig reads them.

const std = @import("std");
const abi = @import("abi");
const mir = @import("../../mir/mir.zig");
const lines = @import("lines.zig");
const Place = @import("debug.zig").Place;
const Object = @import("object.zig").Object;
const Allocator = std.mem.Allocator;
const Content = mir.Data.Content;

/// Makes a module with an `abi.FunctionList` that has the symbol `name`, of the
/// functions of `object`, which is that of the module `m`.
pub fn make(arena: Allocator, m: *const mir.Module, object: *const Object, name: []const u8) lines.Error!mir.Module {
    const codes = try lines.read(arena, object.bytes);
    var result: mir.Module = .{ .arena = arena };
    var strings: Strings = .{ .arena = arena };
    const items = try arena.alloc(Content, 2 * object.functions.len);
    for (object.functions, 0..) |f, i| {
        const code = codes.get(f.symbol) orelse return error.BadObject;
        items[2 * i] = .{ .function = try result.addFunction(f.symbol, .{}) };
        items[2 * i + 1] = .{ .bytes = .{ .text = try encode(arena, m, object, &strings, code, f.places) } };
    }
    const functions = try addArray(&result, name, items, object.functions.len);
    try add(&result, name, &.{ .{ .bytes = .{ .text = strings.text.items } }, functions[0], functions[1] });
    return result;
}

/// Adds the `abi.FunctionLists` of a program from the symbols of all lists. An
/// earlier list is right if two have a function, as for the linker.
pub fn addLists(m: *mir.Module, names: []const []const u8) Allocator.Error!void {
    const items = try m.arena.alloc(Content, names.len);
    for (names, items) |name, *item| item.* = .{ .address = .{ .symbol = .{ .name = name } } };
    const symbol = "zgo_functions";
    try add(m, symbol, &try addArray(m, symbol, items, names.len));
}

comptime {
    // The code below writes words in the order of the fields.
    std.debug.assert(@offsetOf(abi.Function, "lines") == 8 and @sizeOf(abi.Function) == 16);
    std.debug.assert(@offsetOf(abi.FunctionList, "functions") == 8 and @sizeOf(abi.FunctionList) == 24);
}

/// Adds data of words.
pub fn add(m: *mir.Module, name: []const u8, words: []const Content) Allocator.Error!void {
    const parts = try m.arena.alloc(mir.Data.Part, words.len);
    for (parts, words, 0..) |*part, value, i| part.* = .{ .offset = i * abi.word, .value = value };
    try m.data.append(m.arena, .{ .name = name, .size = words.len * abi.word, .alignment = abi.word, .parts = parts });
}

/// Adds the memory of an `abi.Slice` with `len` items, and returns the slice.
fn addArray(m: *mir.Module, name: []const u8, words: []const Content, len: usize) Allocator.Error![2]Content {
    const symbol = try std.fmt.allocPrint(m.arena, "{s}$items", .{name});
    try add(m, symbol, words);
    return .{ .{ .address = .{ .symbol = .{ .name = symbol } } }, .{ .int = .{ .type = .i64, .value = @intCast(len) } } };
}

/// Numbers in the format ULEB128: the size of the code, the places with their
/// count, and the rows with theirs. Offsets are from the row before.
fn encode(arena: Allocator, m: *const mir.Module, object: *const Object, strings: *Strings, code: lines.Code, places: []const Place) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try append(arena, &out, &.{ code.size, @intCast(places.len) });
    for (places) |place| try append(arena, &out, &.{
        try strings.add(m.functionAt(place.function).title),
        try strings.add(object.paths[place.file]),
        place.line,
        place.caller,
    });
    try append(arena, &out, &.{@intCast(code.rows.len)});
    var last: u32 = 0;
    for (code.rows) |row| {
        try append(arena, &out, &.{ row.offset - last, row.discriminator });
        last = row.offset;
    }
    return out.items;
}

fn append(arena: Allocator, out: *std.ArrayList(u8), numbers: []const u32) Allocator.Error!void {
    for (numbers) |number| {
        var rest = number;
        while (rest >= 0x80) : (rest >>= 7) try out.append(arena, @as(u8, @truncate(rest)) | 0x80);
        try out.append(arena, @intCast(rest));
    }
}

/// Texts that end with a zero, each once.
const Strings = struct {
    arena: Allocator,
    text: std.ArrayList(u8) = .empty,
    offsets: std.StringHashMapUnmanaged(u32) = .empty,

    fn add(s: *Strings, text: []const u8) Allocator.Error!u32 {
        const entry = try s.offsets.getOrPut(s.arena, text);
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(s.text.items.len);
            try s.text.appendSlice(s.arena, text);
            try s.text.append(s.arena, 0);
        }
        return entry.value_ptr.*;
    }
};
