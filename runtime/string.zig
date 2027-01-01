//! What generated code calls for strings. The address of an empty string can
//! be anything, also null.

const std = @import("std");
const unicode = std.unicode;
const abi = @import("abi.zig");
const memory = @import("memory.zig");
const rc = @import("rc/objects.zig");
const slices = @import("slice.zig");
const Grown = slices.Grown;
const fail = @import("panic.zig").fail;

fn get(ptr: ?[*]const u8, len: u64) []const u8 {
    return memory.textOf(.{ .ptr = ptr, .len = len });
}

/// Below 0, 0 or above 0, like the order of the strings.
export fn zgo_compare_strings(a: ?[*]const u8, a_len: u64, b: ?[*]const u8, b_len: u64) callconv(.c) i32 {
    return switch (std.mem.order(u8, get(a, a_len), get(b, b_len))) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// The elements of a new `[]byte`, with the capacity that an `append` would give it.
export fn zgo_make_bytes(len: i64) callconv(.c) Grown {
    if (len < 0 or len > memory.max_size) fail("makeslice: len out of range", .{});
    const cap = slices.roundUp(@intCast(len), false);
    return .{ .ptr = memory.allocate(&memory.no_references, cap), .cap = cap };
}

/// The index of the first such byte, or -1.
export fn zgo_index_byte(ptr: ?[*]const u8, len: u64, byte: u64) callconv(.c) i64 {
    return if (std.mem.findScalar(u8, get(ptr, len), @intCast(byte))) |i| @intCast(i) else -1;
}

export fn zgo_concat(parts: [*]const abi.String, count: u64) callconv(.c) abi.String {
    var len: u64 = 0;
    var last: abi.String = .{};
    for (parts[0..count]) |part| {
        len += part.len;
        if (part.len > 0) last = part;
    }
    // Strings do not change, so there can be one for both.
    if (len == last.len) {
        memory.retain(@intFromPtr(last.ptr));
        return last;
    }
    const all = memory.allocate(&memory.no_references, len);
    var at: u64 = 0;
    for (parts[0..count]) |part| {
        @memcpy(all[at..], memory.textOf(part));
        at += part.len;
    }
    return .{ .ptr = all, .len = len };
}

const Rune = struct { rune: u21, len: u3 };

/// The first character of a text that is not empty. A byte that belongs to
/// none is U+FFFD.
fn decode(text: []const u8) Rune {
    const wrong: Rune = .{ .rune = unicode.replacement_character, .len = 1 };
    const len = unicode.utf8ByteSequenceLength(text[0]) catch return wrong;
    if (len > text.len) return wrong;
    return .{ .rune = unicode.utf8Decode(text[0..len]) catch return wrong, .len = len };
}

/// Appends the character, or U+FFFD if there is none with this number.
fn encode(rune: i64, to: *[4]u8) u3 {
    const valid = std.math.cast(u21, rune) orelse unicode.replacement_character;
    return unicode.utf8Encode(valid, to) catch unicode.utf8Encode(unicode.replacement_character, to) catch unreachable;
}

/// Returned in two registers on every target.
const Next = extern struct { rune: i32, next: u64 };

/// The character at `i`, and the index of the one behind it.
export fn zgo_decode_rune(ptr: ?[*]const u8, len: u64, i: u64) callconv(.c) Next {
    const found = decode(get(ptr, len)[i..]);
    return .{ .rune = found.rune, .next = i + found.len };
}

export fn zgo_string_to_bytes(ptr: ?[*]const u8, len: u64) callconv(.c) Grown {
    const cap = slices.roundUp(len, false);
    const bytes = memory.allocate(&memory.no_references, cap);
    @memcpy(bytes, get(ptr, len));
    return .{ .ptr = bytes, .cap = cap };
}

export fn zgo_bytes_to_string(ptr: ?[*]const u8, len: u64) callconv(.c) [*]const u8 {
    const bytes = memory.allocate(&memory.no_references, len);
    @memcpy(bytes, get(ptr, len));
    return bytes;
}

export fn zgo_count_runes(ptr: ?[*]const u8, len: u64) callconv(.c) u64 {
    var rest = get(ptr, len);
    var count: u64 = 0;
    while (rest.len > 0) : (count += 1) rest = rest[decode(rest).len..];
    return count;
}

/// `count` is what `zgo_count_runes` says.
export fn zgo_string_to_runes(ptr: ?[*]const u8, len: u64, count: u64) callconv(.c) Grown {
    const size = slices.roundUp(count * @sizeOf(i32), false);
    const new = memory.allocate(&memory.no_references, size);
    const runes: [*]i32 = @ptrCast(@alignCast(new));
    var rest = get(ptr, len);
    for (runes[0..count]) |*rune| {
        const found = decode(rest);
        rune.* = found.rune;
        rest = rest[found.len..];
    }
    return .{ .ptr = new, .cap = size / @sizeOf(i32) };
}

export fn zgo_runes_to_string(ptr: ?[*]const i32, len: u64) callconv(.c) abi.String {
    const runes = (abi.Slice(i32){ .ptr = ptr, .len = len }).get();
    rc.check(@intFromPtr(ptr), len * @sizeOf(i32));
    var buffer: [4]u8 = undefined;
    var size: u64 = 0;
    for (runes) |rune| size += encode(rune, &buffer);
    const text = memory.allocate(&memory.no_references, size);
    var at: u64 = 0;
    for (runes) |rune| {
        const n = encode(rune, &buffer);
        @memcpy(text[at..], buffer[0..n]);
        at += n;
    }
    return .{ .ptr = text, .len = size };
}

export fn zgo_rune_to_string(rune: i64) callconv(.c) abi.String {
    var buffer: [4]u8 = undefined;
    const len = encode(rune, &buffer);
    const text = memory.allocate(&memory.no_references, len);
    @memcpy(text, buffer[0..len]);
    return .{ .ptr = text, .len = len };
}
