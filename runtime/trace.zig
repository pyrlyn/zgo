//! Stack traces of the functions of Go, from the tables that the compiler makes
//! of them and the frame pointers, which all of them keep.

const std = @import("std");
const abi = @import("abi.zig");
const Writer = std.Io.Writer;

/// The functions of the program, which entry.zig sets.
pub var functions: abi.FunctionLists = .{};
/// The frame pointer of `main`, where traces end. A program without it, such as
/// those of tests, has no traces.
pub var last_frame: usize = 0;

/// Prints the calls that led to the frame `first`, as an uncaught panic does.
pub fn print(w: *Writer, first: usize) Writer.Error!void {
    if (last_frame == 0) return;
    try w.writeAll("\ngoroutine 1 [running]:\n");
    var frame = first;
    while (frame != 0 and frame < last_frame) {
        const saved: *const [2]usize = @ptrFromInt(frame);
        // The call is before the address to which it returns.
        if (find(saved[1] - 1)) |found| try found.print(w);
        // The stack grows down.
        if (saved[0] <= frame) break;
        frame = saved[0];
    }
}

const Found = struct {
    strings: [*:0]const u8,
    lines: [*]const u8,
    offset: u32,

    /// Prints the function, and before it those whose calls are inlined there.
    fn print(found: Found, w: *Writer) Writer.Error!void {
        var r: Decoder = .{ .next = found.lines };
        _ = r.int(); // The size of the code.
        const place_count = r.int();
        const places = r;
        for (0..place_count) |_| _ = Place.read(&r);

        var number: u32 = 0;
        var start: u32 = 0;
        for (0..r.int()) |_| {
            start += r.int();
            const next = r.int();
            if (start > found.offset) break;
            number = next;
        }
        while (number != 0) {
            var all = places;
            for (1..number) |_| _ = Place.read(&all);
            const place: Place = .read(&all);
            try w.print("{s}(...)\n\t{s}:{d}", .{ found.string(place.function), found.string(place.file), place.line });
            if (place.caller == 0) try w.print(" +0x{x}", .{found.offset + 1});
            try w.writeByte('\n');
            number = place.caller;
        }
    }

    fn string(found: Found, offset: u32) []const u8 {
        return std.mem.span(found.strings[offset..]);
    }
};

/// The function with the code at `address`.
fn find(address: usize) ?Found {
    for (functions.get()) |list| for (list.functions.get()) |function| {
        const start = @intFromPtr(function.code);
        if (address < start) continue;
        var r: Decoder = .{ .next = function.lines };
        const offset = address - start;
        if (offset < r.int()) return .{ .strings = list.strings, .lines = function.lines, .offset = @intCast(offset) };
    };
    return null;
}

/// Where a call is.
const Place = struct {
    /// Offsets in the strings of the list.
    function: u32,
    file: u32,
    line: u32,
    /// The number of the place, from 1, of the call that is inlined, or 0.
    caller: u32,

    fn read(r: *Decoder) Place {
        return .{ .function = r.int(), .file = r.int(), .line = r.int(), .caller = r.int() };
    }
};

/// Reads numbers in the format ULEB128.
const Decoder = struct {
    next: [*]const u8,

    fn int(d: *Decoder) u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        while (true) : (shift += 7) {
            const byte = d.next[0];
            d.next += 1;
            result |= @as(u32, byte & 0x7f) << shift;
            if (byte < 0x80) return result;
        }
    }
};
