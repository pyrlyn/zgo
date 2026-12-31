//! Compares a text with patterns, like LLVM's FileCheck. For golden tests that
//! should not fail when a number or an unrelated line changes.
//!
//! The patterns are in comments, in the order of the matches:
//!
//! - `// CHECK: text`: a line behind the previous match has the text.
//! - `// CHECK-NEXT: text`: the next line has it.
//! - `// CHECK-NOT: text`: no line between the matches around it has it.
//!
//! `[[NAME]]` stands for a word, which is all letters, digits and `_` there.
//! The first one takes any word, and the others have to be the same. In
//! `CHECK-NOT` a name that has no word yet stands for any. A row of spaces is
//! like one space.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// For tests. Prints what does not match.
pub fn expect(patterns: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const problem = try mismatch(arena.allocator(), patterns, text) orelse return;
    std.debug.print("{s}\nin:\n{s}\n", .{ problem, text });
    return error.TestExpectedMatch;
}

const Words = std.StringHashMapUnmanaged([]const u8);
const How = enum { check, next, not };

/// Returns null if everything matches.
fn mismatch(arena: Allocator, patterns: []const u8, text: []const u8) !?[]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var all = std.mem.splitScalar(u8, text, '\n');
    while (all.next()) |line| try lines.append(arena, try oneSpace(arena, line));

    var words: Words = .empty;
    var not: std.ArrayList([]const u8) = .empty;
    // The first line behind the last match.
    var start: usize = 0;
    var found = false;
    var comments = std.mem.splitScalar(u8, patterns, '\n');
    while (comments.next()) |comment| {
        const at = std.mem.find(u8, comment, "// CHECK") orelse continue;
        const rest = comment[at + "// CHECK".len ..];
        const colon = std.mem.findScalar(u8, rest, ':') orelse return "a CHECK without a colon";
        const how: How = if (colon == 0) .check else if (std.mem.eql(u8, rest[0..colon], "-NEXT")) .next else if (std.mem.eql(u8, rest[0..colon], "-NOT")) .not else {
            return try std.fmt.allocPrint(arena, "there is no CHECK{s}", .{rest[0..colon]});
        };
        const pattern = try oneSpace(arena, rest[colon + 1 ..]);
        if (pattern.len == 0) return "a CHECK without a text";
        found = true;
        if (how == .not) {
            try not.append(arena, pattern);
            continue;
        }
        const end = if (how == .next) @min(start + 1, lines.items.len) else lines.items.len;
        const line = for (lines.items[start..end], start..) |line, i| {
            if (try matches(arena, pattern, line, &words, true)) break i;
        } else return try std.fmt.allocPrint(arena, "no match for {s}", .{std.mem.trim(u8, comment, " ")});
        if (try unwanted(arena, not.items, lines.items[start..line], &words)) |problem| return problem;
        not.clearRetainingCapacity();
        start = line + 1;
    }
    if (!found) return "there is no CHECK";
    return unwanted(arena, not.items, lines.items[start..], &words);
}

fn unwanted(arena: Allocator, patterns: []const []const u8, lines: []const []const u8, words: *Words) !?[]const u8 {
    for (patterns) |pattern| for (lines) |line| {
        if (try matches(arena, pattern, line, words, false)) {
            return try std.fmt.allocPrint(arena, "{s} is there: {s}", .{ pattern, line });
        }
    };
    return null;
}

/// Whether some part of the line matches. Keeps the new words if `keep`.
fn matches(arena: Allocator, pattern: []const u8, line: []const u8, words: *Words, keep: bool) !bool {
    for (0..line.len) |start| {
        var new = try words.clone(arena);
        if (!try matchesAt(arena, pattern, line, start, &new)) continue;
        if (keep) words.* = new;
        return true;
    }
    return false;
}

fn matchesAt(arena: Allocator, pattern: []const u8, line: []const u8, start: usize, words: *Words) !bool {
    var at = start;
    var rest = pattern;
    while (rest.len > 0) {
        const name = if (std.mem.cutPrefix(u8, rest, "[[")) |inner| std.mem.cut(u8, inner, "]]") else null;
        if (name) |parts| {
            const end = for (line[at..], at..) |c, i| {
                if (!isWord(c)) break i;
            } else line.len;
            if (end == at or (at > 0 and isWord(line[at - 1]) and at == start)) return false;
            const entry = try words.getOrPut(arena, parts[0]);
            if (!entry.found_existing) entry.value_ptr.* = line[at..end];
            if (!std.mem.eql(u8, entry.value_ptr.*, line[at..end])) return false;
            at = end;
            rest = parts[1];
        } else {
            if (at == line.len or line[at] != rest[0]) return false;
            at += 1;
            rest = rest[1..];
        }
    }
    return true;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn oneSpace(arena: Allocator, line: []const u8) ![]const u8 {
    var words = std.mem.tokenizeAny(u8, line, " \t\r");
    var out: std.ArrayList(u8) = .empty;
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
    }
    return out.items;
}

test "matches and mismatches" {
    const text =
        \\b0(%0: ref borrowed):
        \\    %11: ref owned = retain %0
        \\    ref_store %11, %0
        \\    release %12
        \\    ret ()
    ;
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "// CHECK: retain\n// CHECK: ret ()", null },
        .{ "// CHECK: %[[X]]: ref owned  =  retain %0\n// CHECK-NEXT: ref_store %[[X]],\n// CHECK-NOT: release %[[X]]", null },
        .{ "// CHECK-NOT: load\n// CHECK: b0\n// CHECK-NOT: alloc\n// CHECK: ret (", null },
        .{ "b0: // CHECK: [[A]](%[[B]]:", null },
        .{ "// CHECK: ret (\n// CHECK: retain", "no match for // CHECK: retain" },
        .{ "// CHECK: b0\n// CHECK-NEXT: release", "no match for // CHECK-NEXT: release" },
        .{ "// CHECK: ret (\n// CHECK-NEXT: ret", "no match for // CHECK-NEXT: ret" },
        .{ "// CHECK: %[[X]]: ref owned\n// CHECK: release %[[X]]", "no match for // CHECK: release %[[X]]" },
        .{ "// CHECK: = retain %1", "no match for // CHECK: = retain %1" },
        .{ "// CHECK: b0\n// CHECK-NOT: release %[[X]]\n// CHECK: ret (", "release %[[X]] is there: release %12" },
        .{ "// CHECK-NOT: b[[X]]", "b[[X]] is there: b0(%0: ref borrowed):" },
        .{ "// CHECK: 1[[X]]: ref\n// CHECK: release %1[[X]]", "no match for // CHECK: release %1[[X]]" },
        .{ "// CHEK: b0", "there is no CHECK" },
        .{ "// CHECK-SAME: b0", "there is no CHECK-SAME" },
        .{ "// CHECK b0", "a CHECK without a colon" },
        .{ "// CHECK:", "a CHECK without a text" },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], try mismatch(arena.allocator(), case[0], text));
    }
}
