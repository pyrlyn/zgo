//! Tests of the text form, the verifier and the analyses.

const std = @import("std");
const mir = @import("mir.zig");
const static = @import("static.zig");
const match = @import("match.zig");
const Graph = @import("../graph.zig").Graph;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Op = mir.Op;
const Tag = std.meta.Tag(Op);
const Value = mir.Value;

test {
    _ = match;
}

fn print(arena: Allocator, m: *const mir.Module) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try mir.write(m, &out.writer);
    return out.written();
}

fn parse(arena: Allocator, text: []const u8) !mir.Module {
    var problem: mir.Problem = .{};
    return mir.parse(arena, text, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
}

fn read(arena: Allocator, text: []const u8) !mir.Module {
    const m = try parse(arena, text);
    var problem: mir.Problem = .{};
    mir.verify(testing.allocator, &m, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
    return m;
}

// The text form

/// Checks that two things are the same, however the types are numbered.
fn expectSame(a: *const mir.Module, b: *const mir.Module, x: anytype, y: @TypeOf(x)) error{TestExpectedEqual}!void {
    const T = @TypeOf(x);
    if (T == mir.Type) {
        const left = a.aggregateOf(x) orelse return testing.expectEqual(x, y);
        const right = b.aggregateOf(y) orelse return error.TestExpectedEqual;
        return expectSame(a, b, left, right);
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names) |name| try expectSame(a, b, @field(x, name), @field(y, name)),
        .@"union" => {
            try testing.expectEqual(std.meta.activeTag(x), std.meta.activeTag(y));
            switch (x) {
                inline else => |payload, tag| try expectSame(a, b, payload, @field(y, @tagName(tag))),
            }
        },
        .pointer => {
            try testing.expectEqual(x.len, y.len);
            for (x, y) |l, r| try expectSame(a, b, l, r);
        },
        else => try testing.expectEqual(x, y),
    }
}

fn expectSameModule(a: *const mir.Module, b: *const mir.Module) !void {
    try testing.expectEqual(a.counted, b.counted);
    try expectSame(a, b, a.files.items, b.files.items);
    try expectSame(a, b, a.data.items, b.data.items);
    try testing.expectEqual(a.functions.items.len, b.functions.items.len);
    for (a.functions.items, b.functions.items) |f, g| {
        try testing.expectEqualStrings(f.name, g.name);
        try expectSame(a, b, f.signature, g.signature);
        try testing.expectEqual(f.shared, g.shared);
        try testing.expectEqualStrings(f.title, g.title);
        try testing.expectEqual(f.framed, g.framed);
        try testing.expectEqual(f.pos, g.pos);
        try expectSame(a, b, f.values.items, g.values.items);
        try expectSame(a, b, f.variables.items, g.variables.items);
        try testing.expectEqual(f.blocks.items.len, g.blocks.items.len);
        for (f.blocks.items, g.blocks.items) |x, y| {
            try expectSame(a, b, x.params, y.params);
            try expectSame(a, b, x.instructions.items, y.instructions.items);
        }
    }
}

/// Makes modules that the verifier would not accept, to try the text of every
/// operation with any contents.
const Random = struct {
    b: mir.Builder,
    random: std.Random,

    fn any(r: Random, comptime T: type) Allocator.Error!T {
        const arena = r.b.module.arena;
        const f = r.b.module.functionAt(r.b.function);
        switch (T) {
            void => {},
            Value => return @fromBackingInt(r.random.uintLessThan(u32, @intCast(f.values.items.len))),
            mir.BlockIndex, mir.FunctionIndex => return @fromBackingInt(r.random.uintLessThan(u32, 3)),
            Op.FloatBits => return @fromBackingInt(r.random.int(u64)),
            i64 => return r.random.int(i64) >> r.random.int(u6),
            u32 => return r.random.int(u32) >> r.random.int(u5),
            bool => return r.random.boolean(),
            mir.Kind => return r.random.enumValue(mir.Kind),
            []const u8 => {
                const bytes = try arena.alloc(u8, r.random.uintLessThan(usize, 6));
                r.random.bytes(bytes);
                return bytes;
            },
            mir.Type => {
                const pick = r.random.uintLessThan(u32, mir.Type.first + 4);
                if (pick < mir.Type.first) return @fromBackingInt(pick);
                if (pick % 2 == 0) return r.b.module.aggregateType(.{ .array = .{ .len = r.random.int(u8), .elem = try r.any(mir.Type) } });
                const parts = try arena.alloc(mir.Type, r.random.uintLessThan(usize, 3));
                for (parts) |*part| part.* = try r.any(mir.Type);
                return r.b.module.aggregateType(.{ .@"struct" = parts });
            },
            else => switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    var result: T = undefined;
                    inline for (info.field_names) |name| @field(result, name) = try r.any(@FieldType(T, name));
                    return result;
                },
                .pointer => |info| {
                    const items = try arena.alloc(info.child, r.random.uintLessThan(usize, 4));
                    for (items) |*item| item.* = try r.any(info.child);
                    return items;
                },
                else => @compileError("no " ++ @typeName(T)),
            },
        }
    }
};

test "the text of any operation gives the same operation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(58);
    const random = prng.random();
    for (0..100) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var m: mir.Module = .{ .arena = arena, .counted = random.boolean() };
        // The names of functions are different.
        for ([_][]const u8{ "main.f", "", "a \"b\"\n// \\\xff" }) |name| {
            const f = try m.addFunction(name, .{});
            var r: Random = .{ .b = .{ .module = &m, .function = f }, .random = random };
            m.functionAt(f).signature = try r.any(mir.Signature);
            m.functionAt(f).shared = random.boolean();
            m.functionAt(f).title = try r.any([]const u8);
            m.functionAt(f).framed = random.boolean();
            m.functionAt(f).pos = try r.any(mir.Position);
        }
        for (0..3) |_| try m.files.append(arena, try (Random{ .b = .{ .module = &m, .function = @fromBackingInt(0) }, .random = random }).any([]const u8));
        for (0..2) |i| {
            var r: Random = .{ .b = .{ .module = &m, .function = @fromBackingInt(@intCast(i)) }, .random = random };
            for (0..3) |_| {
                const one = try r.b.module.arena.dupe(mir.Typed, &.{try some(&r)});
                _ = try r.b.startBlock(one);
                inline for (@typeInfo(Op).@"union".field_names) |name| {
                    r.b.pos = if (random.boolean()) .{} else try r.any(mir.Position);
                    const results = try arena.alloc(mir.Typed, random.uintLessThan(usize, 3));
                    for (results) |*result| result.* = try some(&r);
                    _ = try r.b.add(@unionInit(Op, name, try r.any(@FieldType(Op, name))), results);
                }
            }
            const variables = try r.any([]const mir.Variable);
            try m.functionAt(r.b.function).variables.appendSlice(arena, variables);
        }
        const text = try print(arena, &m);
        const again = try parse(arena, text);
        try expectSameModule(&m, &again);
        try testing.expectEqualStrings(text, try print(arena, &again));
    }
}

fn some(r: *Random) !mir.Typed {
    return r.any(mir.Typed);
}

test "wrong texts are errors in a line" {
    const Case = struct { []const u8, usize, []const u8 };
    for ([_]Case{
        .{ "// nothing\nfn", 2, "expected \"func\", \"data\" or \"file\"" },
        .{ "file 1 \"a\"", 1, "the files have the numbers 0, 1 and so on" },
        .{ "file 0 a", 1, "expected a string" },
        .{ "file 0 \"a", 1, "expected a string" },
        .{ "file 0 \"\\q\"", 1, "the string has a wrong escape sequence" },
        .{ "file 0 \"a\" b", 1, "expected the end of the line" },
        .{ "func f()", 1, "expected a symbol" },
        .{ "func @\"f\"()\n\nfunc @\"f\"()", 3, "the function has a second definition" },
        .{ "func @\"f\"() {\n}", 2, "the function has no blocks" },
        .{ "func @\"f\"() {\nyield\n}", 2, "expected a block" },
        .{ "func @\"f\"() {\nb1:\n}", 2, "the blocks have the numbers 0, 1 and so on" },
        .{ "func @\"f\"() {\nb0:\n", 3, "expected \"}\"" },
        .{ "func @\"f\"() {\nb0:\nfrob\n}", 3, "there is no operation \"frob\"" },
        .{ "func @\"f\"() {\nb0:\nbr to 1\n}", 3, "expected \"b\" and a number" },
        .{ "func @\"f\"() {\nb0:\nbr b1\n}", 3, "expected \"to \"" },
        .{ "func @\"f\"() {\nb0:\ncall @\"g\", ()\n}", 3, "there is no function \"g\"" },
        .{ "func @\"f\"() {\nb0(%99999999: i8):\n}", 2, "the function has too many values" },
        .{ "func @\"f\"() {\nb0(%0: i8 none):\n}", 2, "a value without references has no kind" },
        .{ "func @\"f\"() {\nb0(%0: i7):\n}", 2, "there is no type \"i7\"" },
        .{ "func @\"f\"(" ++ @as([200 * 5]u8, @bitCast(@as([200][5]u8, @splat("[1 x ".*)))), 1, "the type is too deep" },
        .{ "func @\"f\"() {\nb0:\n%0: i8 = int 9223372036854775808\n}", 3, "expected a number" },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        errdefer std.debug.print("{s}\n", .{case[0]});
        var problem: mir.Problem = .{};
        try testing.expectError(error.BadMir, mir.parse(arena.allocator(), case[0], &problem));
        try testing.expectEqualStrings(case[2], problem.text);
        try testing.expectEqual(case[1], problem.line);
    }
}

// The verifier

/// Uses every operation.
const every_operation = @embedFile("testdata/every-operation.mir");

test "every operation can be right" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const m = try read(arena.allocator(), every_operation);
    var seen: std.EnumSet(Tag) = .empty;
    for (m.functions.items) |f| for (f.blocks.items) |block| for (block.instructions.items) |in| seen.insert(in.op);
    for (std.enums.values(Tag)) |tag| {
        errdefer std.debug.print("{t}\n", .{tag});
        try testing.expect(seen.contains(tag));
    }
    const again = try parse(arena.allocator(), try print(arena.allocator(), &m));
    try expectSameModule(&m, &again);
}

/// Each line that starts with `=== ` has the problem of the text behind it. If
/// that has no function or data, it is the rest of a block that starts with `before`.
/// A `ret` can be missing.
const broken = @embedFile("testdata/broken.mir");

const before =
    \\func @"g"(ref borrowed, i64) -> (ref owned, i64)
    \\func @"quiet"(i64) nounwind
    \\func @"f"(i64, f64, ref borrowed, ref owned, ref unmanaged, {i64, ref} owned, ptr, i8) {
    \\b0(%0: i64, %1: f64, %2: ref borrowed, %3: ref owned, %4: ref unmanaged, %5: {i64, ref} owned, %6: ptr, %7: i8):
    \\
;

fn completed(arena: Allocator, text: []const u8) ![]const u8 {
    for ([_][]const u8{ "func", "data", "counted" }) |start| if (std.mem.startsWith(u8, text, start)) return text;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var last: []const u8 = "";
    while (lines.next()) |line| last = line;
    var words = std.mem.tokenizeScalar(u8, last, ' ');
    const tag = std.meta.stringToEnum(Tag, words.next() orelse "") orelse .yield;
    const end = if (@backingInt(tag) >= @backingInt(Tag.br)) "}\n" else "ret ()\n}\n";
    return std.mem.concat(arena, u8, &.{ before, text, end });
}

test "every rule has a module that breaks it" {
    var cases = std.mem.tokenizeSequence(u8, broken, "=== ");
    while (cases.next()) |case| {
        const expected, const text = std.mem.cutScalar(u8, case, '\n').?;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        errdefer std.debug.print("{s}", .{case});
        const m = try parse(arena.allocator(), try completed(arena.allocator(), text));
        var problem: mir.Problem = .{};
        try testing.expectError(error.BadMir, mir.verify(testing.allocator, &m, &problem));
        try testing.expectEqualStrings(expected, problem.text);
    }

    // Every message of the verifier is there, or in the next test.
    var messages = std.mem.splitSequence(u8, @embedFile("verify.zig"), "v.fail(\"");
    _ = messages.first();
    while (messages.next()) |rest| {
        var parts = std.mem.tokenizeAny(u8, rest[0..std.mem.find(u8, rest, "\", .{").?], "{}");
        const longest = longest: {
            var longest: []const u8 = "";
            while (parts.next()) |part| if (part.len > longest.len) {
                longest = part;
            };
            break :longest longest;
        };
        errdefer std.debug.print("no test has \"{s}\"\n", .{longest});
        const other = [_][]const u8{ "there is no function ", " has no type", "something else has the name" };
        for (other) |message| {
            if (std.mem.eql(u8, longest, message)) break;
        } else try testing.expect(std.mem.find(u8, broken, longest) != null);
    }
}

test "modules that no text can give" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var m: mir.Module = .{ .arena = arena.allocator() };
    var b: mir.Builder = .{ .module = &m, .function = try m.addFunction("f", .{}) };
    _ = try b.startBlock(&.{});
    _ = try b.addOne(.{ .function = .{ .function = @fromBackingInt(0) } }, .{ .type = .ptr });
    try b.end(.{ .ret = .{ .values = &.{} } });
    var problem: mir.Problem = .{};
    try mir.verify(testing.allocator, &m, &problem);

    const instructions = m.functions.items[0].blocks.items[0].instructions.items;
    instructions[0].op.function.function = @fromBackingInt(1);
    try testing.expectError(error.BadMir, mir.verify(testing.allocator, &m, &problem));
    try testing.expectEqualStrings("@\"f\", b0, operation 0 (function): there is no function 1", problem.text);
    instructions[0].op = .{ .call = .{ .function = @fromBackingInt(7), .args = &.{} } };
    try testing.expectError(error.BadMir, mir.verify(testing.allocator, &m, &problem));
    try testing.expectEqualStrings("@\"f\", b0, operation 0 (call): there is no function 7", problem.text);
    const nowhere: mir.Edge = .{ .block = @fromBackingInt(1) };
    b.function = try m.addFunction("h", .{ .params = &.{.{ .type = .ptr }} });
    _ = try b.startBlock(&.{.{ .type = .ptr }});
    try b.end(.{ .invoke = .{ .function = @fromBackingInt(9), .args = &.{}, .to = nowhere, .unwind = .{ .block = @fromBackingInt(2) } } });
    for (0..2) |_| {
        _ = try b.startBlock(&.{});
        try b.end(.@"unreachable");
    }
    instructions[0].op = .yield;
    instructions[0].results = &.{};
    try testing.expectError(error.BadMir, mir.verify(testing.allocator, &m, &problem));
    try testing.expectEqualStrings("@\"h\", b0, operation 0 (invoke): there is no function 9", problem.text);

    instructions[0].results = &.{@fromBackingInt(5)};
    try testing.expectError(error.BadMir, mir.verify(testing.allocator, &m, &problem));
    try testing.expectEqualStrings("@\"f\", b0, operation 0 (yield): %5 has no type", problem.text);

    _ = try m.addFunction("g", .{});
    _ = try m.addFunction("g", .{});
    for (m.functions.items) |*f| f.blocks = .empty;
    try testing.expectError(error.BadMir, mir.verify(testing.allocator, &m, &problem));
    try testing.expectEqualStrings("@\"g\": something else has the name", problem.text);
}

test "the verifier runs after each pass" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const passes = struct {
        fn nothing(_: Allocator, _: *mir.Module) Allocator.Error!void {}
        fn breakIt(_: Allocator, m: *mir.Module) Allocator.Error!void {
            _ = m.functions.items[0].blocks.items[0].instructions.pop();
        }
    };
    var m = try parse(arena.allocator(), "func @\"f\"() {\nb0:\nyield\nret ()\n}");
    var problem: mir.Problem = .{};
    try mir.runPasses(testing.allocator, &m, &.{.{ .name = "nothing", .run = passes.nothing }}, &problem);
    if (@import("builtin").mode != .debug) return;
    try testing.expectError(error.BadMir, mir.runPasses(testing.allocator, &m, &.{
        .{ .name = "nothing", .run = passes.nothing },
        .{ .name = "break", .run = passes.breakIt },
    }, &problem));
    try testing.expectEqualStrings("after break: @\"f\", b0, operation 0 (yield): only the last operation leaves the block, and it has to", problem.text);
}

// The analyses

test "liveness in random functions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(59);
    const random = prng.random();
    for (0..500) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var m: mir.Module = .{ .arena = arena };
        var b: mir.Builder = .{ .module = &m, .function = try m.addFunction("f", .{}) };
        const f = m.functionAt(b.function);
        const count = random.intRangeAtMost(u32, 2, 7);
        // First the blocks, which are all reached, and then the uses.
        for (0..count) |i| {
            _ = try b.startBlock(if (i == 0) &.{} else &.{.{ .type = .i1 }});
            for (0..random.uintLessThan(usize, 3)) |_| _ = try b.addOne(.{ .int = .{ .value = 0 } }, .{ .type = .i1 });
        }
        const successors = try arena.alloc([]const u32, count);
        for (successors, 0..) |*all, i| {
            const list = try arena.alloc(u32, 2);
            list[0] = @intCast(@min(i + 1, count - 1));
            list[1] = random.intRangeLessThan(u32, 1, count);
            all.* = list;
        }
        const graph: Graph = try .init(arena, successors);
        for (0..count) |i| {
            b.block = @fromBackingInt(@intCast(i));
            const c = try b.addOne(.{ .int = .{ .value = 0 } }, .{ .type = .i1 });
            var usable: std.ArrayList(Value) = .empty;
            for (f.blocks.items, 0..) |block, j| {
                if (!graph.dominates(@intCast(j), @intCast(i))) continue;
                try usable.appendSlice(arena, block.params);
                for (block.instructions.items) |in| try usable.appendSlice(arena, in.results);
            }
            try testing.expect(usable.items.len > 0);
            const args = try arena.alloc(Value, 1);
            args[0] = usable.items[random.uintLessThan(usize, usable.items.len)];
            const to = successors[i];
            try b.end(.{ .cond_br = .{
                .condition = if (random.boolean()) c else usable.items[random.uintLessThan(usize, usable.items.len)],
                .then = .{ .block = @fromBackingInt(to[0]), .args = args },
                .@"else" = .{ .block = @fromBackingInt(to[1]), .args = args },
            } });
        }
        var problem: mir.Problem = .{};
        mir.verify(testing.allocator, &m, &problem) catch |err| {
            std.debug.print("{f}\n{s}", .{ problem, try print(arena, &m) });
            return err;
        };

        const live: mir.Liveness = try .init(arena, f, graph, null);
        for (0..f.values.items.len) |i| {
            const value: Value = @fromBackingInt(@intCast(i));
            for (0..count) |block| {
                errdefer std.debug.print("%{d} in b{d} of\n{s}", .{ i, block, print(arena, &m) catch "" });
                const in = try usedBefore(arena, f, successors, @intCast(block), value);
                try testing.expectEqual(in, std.mem.findScalar(Value, live.in[block].items, value) != null);
                const out = for (successors[block]) |to| {
                    if (try usedBefore(arena, f, successors, to, value)) break true;
                } else false;
                try testing.expectEqual(out, std.mem.findScalar(Value, live.out[block].items, value) != null);
            }
        }
    }
}

/// Whether there is a way from the start of the block to a use of the value
/// that does not go through its definition.
fn usedBefore(arena: Allocator, f: *const mir.Function, successors: []const []const u32, start: u32, value: Value) !bool {
    const visited = try arena.alloc(bool, successors.len);
    @memset(visited, false);
    var stack: std.ArrayList(u32) = .empty;
    try stack.append(arena, start);
    next: while (stack.pop()) |i| {
        if (visited[i]) continue;
        visited[i] = true;
        const block = f.blocks.items[i];
        if (std.mem.findScalar(Value, block.params, value) != null) continue;
        for (block.instructions.items) |in| {
            var uses: std.ArrayList(Value) = .empty;
            try in.op.uses(arena, &uses);
            if (std.mem.findScalar(Value, uses.items, value) != null) return true;
            if (std.mem.findScalar(Value, in.results, value) != null) continue :next;
        }
        try stack.appendSlice(arena, successors[i]);
    }
    return false;
}

// The note

test "docs/mir.md has every operation, and its example is right" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const note = try std.Io.Dir.cwd().readFileAlloc(testing.io, "docs/mir.md", arena, .unlimited);
    for (std.enums.values(Tag)) |tag| {
        errdefer std.debug.print("{t}\n", .{tag});
        // A table has a row that starts with the name.
        var lines = std.mem.splitScalar(u8, note, '\n');
        const row = while (lines.next()) |line| {
            const names = std.mem.cutScalar(u8, std.mem.cutPrefix(u8, line, "| ") orelse continue, '|') orelse continue;
            // Alone, or with the operands behind it.
            if (std.mem.find(u8, names[0], try std.fmt.allocPrint(arena, "`{t}`", .{tag})) != null) break line;
            if (std.mem.find(u8, names[0], try std.fmt.allocPrint(arena, "`{t} ", .{tag})) != null) break line;
        } else null;
        try testing.expect(row != null);
    }
    var examples = std.mem.tokenizeSequence(u8, note, "```mir\n");
    _ = examples.next();
    var count: usize = 0;
    while (examples.next()) |rest| : (count += 1) {
        _ = try read(arena, std.mem.cut(u8, rest, "```").?[0]);
    }
    try testing.expect(count > 0);
}

// Counts

/// Behind each line that starts with `=== ` is a module without counts, and behind
/// `---` the same one with them.
const counting = "src/mir/testdata/counting.mir";

test "where counts are" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, counting, arena, .unlimited);
    var cases = std.mem.tokenizeSequence(u8, text, "=== ");
    while (cases.next()) |case| {
        const name, const both = std.mem.cutScalar(u8, case, '\n').?;
        errdefer std.debug.print("{s}\n", .{name});
        const before_it, const expected = std.mem.cut(u8, both, "---\n") orelse .{ both, "" };
        var m = try read(arena, before_it);
        try mir.ownership.insert(testing.allocator, &m);
        const actual = try print(arena, &m);
        try testing.expectEqualStrings(expected, actual);
        _ = try read(arena, actual);
    }
}

test "functions that preserve" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var m = try read(arena,
        \\func @"known"() nounwind
        \\func @"unknown"() nounwind
        \\func @"reads"(ref borrowed) -> (i64) nounwind {
        \\b0(%0: ref borrowed):
        \\%1: i64 = load %0
        \\call @"known", ()
        \\ret (%1)
        \\}
        \\func @"makes"(ref borrowed) -> (ref owned) nounwind {
        \\b0(%0: ref borrowed):
        \\%1: i64 = int 8
        \\%2: ref owned = alloc @"t", {ref, ref}, %1, 0
        \\%3: ref borrowed = offset %2, %1
        \\ref_store %0, %3
        \\ret (%2)
        \\}
        \\func @"writes"(ref borrowed) nounwind {
        \\b0(%0: ref borrowed):
        \\%1: ref unmanaged = zero
        \\ref_store %1, %0
        \\ret ()
        \\}
        \\func @"calls"() nounwind {
        \\b0:
        \\call @"unknown", ()
        \\ret ()
        \\}
        \\func @"repeats"(ref borrowed, i1) nounwind {
        \\b0(%0: ref borrowed, %1: i1):
        \\call @"repeats", (%0, %1)
        \\ret ()
        \\}
        \\func @"repeats to write"(ref borrowed, i1) nounwind {
        \\b0(%0: ref borrowed, %1: i1):
        \\call @"repeats to write", (%0, %1)
        \\call @"writes", (%0)
        \\ret ()
        \\}
        \\
    );
    var program: mir.borrow.Program = .{ .arena = arena };
    try program.functions.put(arena, "known", .{ .preserves = true, .owns = &.{} });
    try program.infer(testing.allocator, &m);
    for (m.functions.items, [_]bool{ true, false, true, true, false, false, true, false }) |f, expected| {
        errdefer std.debug.print("{s}\n", .{f.name});
        try testing.expectEqual(expected, f.signature.preserves);
        if (f.blocks.items.len > 0) try testing.expectEqual(expected, program.functions.get(f.name).?.preserves);
    }
}

test "functions that own parameters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first one calls itself, as for a tree. `other` comes from a later module.
    const text =
        \\func @"other"(ref borrowed) nounwind
        \\func @"insert"(ref borrowed, i64) -> (ref owned) nounwind {
        \\b0(%0: ref borrowed, %1: i64):
        \\%2: ref unmanaged = zero
        \\%3: i1 = eq %0, %2
        \\cond_br %3, then b1, else b2
        \\b1:
        \\%4: i64 = int 1
        \\%5: ref owned = alloc @"t", {ref, ref}, %4, 0
        \\ret (%5)
        \\b2:
        \\%6: ref borrowed = load %0
        \\%7: ref owned = call @"insert", (%6, %1)
        \\ref_store %7, %0
        \\ret (%0)
        \\}
        \\func @"first"(ref borrowed, i1) -> (ref owned) nounwind {
        \\b0(%0: ref borrowed, %1: i1):
        \\%2: ref borrowed = load %0
        \\cond_br %1, then b1, else b2
        \\b1:
        \\ret (%0)
        \\b2:
        \\ret (%2)
        \\}
        \\func @"same"(ref borrowed) -> (ref owned) nounwind {
        \\b0(%0: ref borrowed):
        \\ret (%0)
        \\}
        \\func @"address"() -> (ptr) nounwind {
        \\b0:
        \\%0: ptr = function @"same"
        \\ret (%0)
        \\}
        \\
    ;
    for ([_]bool{ false, true }) |has_addresses| {
        var m = try read(arena, text);
        var program: mir.borrow.Program = .{ .arena = arena };
        if (has_addresses) try program.addAddresses(&m);
        try program.infer(testing.allocator, &m);
        for (m.functions.items[1..4], [_]mir.Kind{ .owned, .borrowed, if (has_addresses) .borrowed else .owned }) |f, expected| {
            errdefer std.debug.print("{s}\n", .{f.name});
            try testing.expectEqual(expected, f.signature.params[0].kind);
        }

        // A module that calls them, and one that has the function with an unknown caller.
        var next = try read(arena,
            \\func @"insert"(ref borrowed, i64) -> (ref owned) nounwind
            \\func @"other"(ref borrowed) -> (ref owned) nounwind {
            \\b0(%0: ref borrowed):
            \\%1: i64 = int 1
            \\%2: ref owned = call @"insert", (%0, %1)
            \\ret (%2)
            \\}
            \\
        );
        try program.infer(testing.allocator, &next);
        try testing.expectEqual(.owned, next.functions.items[0].signature.params[0].kind);
        try testing.expectEqual(.borrowed, next.functions.items[1].signature.params[0].kind);
    }
}

test "why objects are on the heap" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, "src/mir/testdata/objects.mir", arena, .unlimited);
    const common, const rest = std.mem.cut(u8, text, "=== ").?;
    var cases = std.mem.tokenizeSequence(u8, rest, "=== ");
    while (cases.next()) |case| {
        const name, const both = std.mem.cutScalar(u8, case, '\n').?;
        errdefer std.debug.print("{s}\n", .{name});
        const code, const expected = std.mem.cut(u8, both, "---\n").?;
        var m = try read(arena, try std.mem.concat(arena, u8, &.{ common, code }));
        var program: mir.escape.Program = .{ .arena = arena };
        var decisions: std.ArrayList(mir.escape.Decision) = .empty;
        try mir.escape.run(testing.allocator, &program, &m, &decisions);
        var actual: std.Io.Writer.Allocating = .init(arena);
        for (decisions.items) |decision| {
            if (decision.leak) |leak| try actual.writer.print("{s}: {f}\n", .{ decision.what, leak.reason }) else try actual.writer.print("{s}: stack\n", .{decision.what});
        }
        try testing.expectEqualStrings(expected, actual.written());
        // The result is right before and after the counts.
        _ = try read(arena, try print(arena, &m));
        try mir.ownership.insert(testing.allocator, &m);
        _ = try read(arena, try print(arena, &m));
    }
}

test "functions that no panic leaves" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var program: mir.unwind.Program = .{ .arena = arena };
    var first = try read(arena,
        \\func @"quiet"(i64) -> (i64) nounwind
        \\func @"loud"() noreturn
        \\func @"calls itself"(i64) -> (i64) {
        \\b0(%0: i64):
        \\invoke @"other", (%0), to b1, unwind b2
        \\b1(%1: i64):
        \\invoke @"quiet", (%1), to b3(%0), unwind b2
        \\b2:
        \\resume
        \\b3(%2: i64, %3: i64):
        \\%4: i64 = add %2, %3
        \\ret (%4)
        \\}
        \\func @"other"(i64) -> (i64) {
        \\b0(%0: i64):
        \\invoke @"calls itself", (%0), to b1, unwind b2
        \\b1(%1: i64):
        \\ret (%1)
        \\b2:
        \\resume
        \\}
        \\func @"handles"() {
        \\b0:
        \\invoke @"loud", (), to b1, unwind b2
        \\b1:
        \\unreachable
        \\b2:
        \\ret ()
        \\}
        \\func @"panics"() {
        \\b0:
        \\invoke @"handles", (), to b1, unwind b3
        \\b1:
        \\invoke @"loud", (), to b2, unwind b3
        \\b2:
        \\unreachable
        \\b3:
        \\resume
        \\}
    );
    try mir.unwind.run(testing.allocator, &program, &first);
    try testing.expectEqualStrings(
        \\func @"quiet"(i64) -> (i64) nounwind
        \\
        \\func @"loud"() noreturn
        \\
        \\func @"calls itself"(i64) -> (i64) nounwind {
        \\b0(%0: i64):
        \\    %1: i64 = call @"other", (%0)
        \\    %5: i64 = call @"quiet", (%1)
        \\    br to b1(%5, %0)
        \\b1(%2: i64, %3: i64):
        \\    %4: i64 = add %2, %3
        \\    ret (%4)
        \\}
        \\
        \\func @"other"(i64) -> (i64) nounwind {
        \\b0(%0: i64):
        \\    %1: i64 = call @"calls itself", (%0)
        \\    ret (%1)
        \\}
        \\
        \\func @"handles"() nounwind {
        \\b0:
        \\    invoke @"loud", (), to b1, unwind b2
        \\b1:
        \\    unreachable
        \\b2:
        \\    ret ()
        \\}
        \\
        \\func @"panics"() {
        \\b0:
        \\    call @"handles", ()
        \\    invoke @"loud", (), to b1, unwind b2
        \\b1:
        \\    unreachable
        \\b2:
        \\    resume
        \\}
        \\
    , try print(arena, &first));
    // Another module only has the names.
    var second = try read(arena,
        \\func @"handles"()
        \\func @"panics"()
        \\func @"f"() nounwind {
        \\b0:
        \\ret ()
        \\}
    );
    try mir.unwind.run(testing.allocator, &program, &second);
    for (second.functions.items, [_]bool{ true, false, true }) |f, is_quiet| try testing.expectEqual(is_quiet, f.signature.nounwind);
}

test "counts in random functions are right" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(21);
    for (0..4000) |i| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var m: mir.Module = .{ .arena = arena };
        try addRandomFunction(&m, prng.random());
        if (i % 3 == 0) {
            var ways: mir.unwind.Program = .{ .arena = arena };
            try mir.unwind.run(testing.allocator, &ways, &m);
        }
        const text = try print(arena, &m);
        errdefer std.debug.print("{s}\n", .{text});
        _ = try read(arena, text);
        var program: mir.borrow.Program = .{ .arena = arena };
        try program.infer(testing.allocator, &m);
        if (i % 2 == 0) {
            var flows: mir.escape.Program = .{ .arena = arena };
            try mir.escape.run(testing.allocator, &flows, &m, null);
            _ = try read(arena, try print(arena, &m));
        }
        try mir.ownership.insert(testing.allocator, &m);
        const counted = try print(arena, &m);
        errdefer std.debug.print("{s}\n", .{counted});
        _ = try read(arena, counted);
    }
}

test "every loop and every recursion lets other goroutines run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before_it =
        \\func @"a"(i1) nounwind {
        \\b0(%0: i1):
        \\call @"b", (%0)
        \\br to b1
        \\b1:
        \\cond_br %0, then b1, else b2
        \\b2:
        \\ret ()
        \\}
        \\func @"b"(i1) nounwind {
        \\b0(%0: i1):
        \\call @"a", (%0)
        \\call @"c", (%0)
        \\ret ()
        \\}
        \\func @"c"(i1) nounwind {
        \\b0(%0: i1):
        \\call @"d", (%0)
        \\ret ()
        \\}
        \\func @"d"(i1) nounwind
    ;
    var m = try read(arena, before_it);
    try mir.polls.insert(testing.allocator, &m);
    const places = [_][]const bool{ &.{ false, true, false }, &.{true}, &.{false} };
    for (places, m.functions.items[0..places.len]) |expected, f| {
        for (expected, f.blocks.items) |is_expected, block| try testing.expectEqual(is_expected, block.instructions.items[0].op == .yield);
    }

    var prng: std.Random.DefaultPrng = .init(31);
    for (0..2000) |_| {
        _ = arena_state.reset(.retain_capacity);
        m = .{ .arena = arena };
        try addRandomFunction(&m, prng.random());
        try mir.polls.insert(testing.allocator, &m);
        _ = try read(arena, try print(arena, &m));
        const f = for (m.functions.items) |*f| {
            if (f.blocks.items.len > 0) break f;
        } else unreachable;
        // Without the blocks that have one, each block can come after all that lead to it.
        const successors = try f.successors(arena);
        const left = try arena.alloc(bool, successors.len);
        for (left, f.blocks.items) |*is_left, block| is_left.* = block.instructions.items[0].op != .yield;
        var changed = true;
        while (changed) {
            changed = false;
            for (successors, left) |next, *is_left| {
                if (!is_left.*) continue;
                is_left.* = for (next) |to| {
                    if (left[to]) break true;
                } else false;
                if (!is_left.*) changed = true;
            }
        }
        try testing.expectEqual(null, std.mem.findScalar(bool, left, true));
    }
}

/// Adds a function in which every value has references, and the ones that it calls.
fn addRandomFunction(m: *mir.Module, random: std.Random) !void {
    const arena = m.arena;
    const kinds = [_]mir.Kind{ .owned, .borrowed };
    const owned: mir.Typed = .{ .type = .ref, .kind = .owned };
    const borrowed: mir.Typed = .{ .type = .ref, .kind = .borrowed };
    const pair = try m.aggregateType(.{ .@"struct" = &.{ .ref, .ref } });
    var callees: [4]mir.FunctionIndex = undefined;
    for (&callees, 0..) |*callee, i| callee.* = try m.addFunction(try std.fmt.allocPrint(arena, "callee{d}", .{i}), .{
        .params = &.{ owned, borrowed },
        .results = &.{owned},
        .nounwind = i < 3,
        .preserves = i == 0,
    });
    const params: []const mir.Typed = &.{ owned, borrowed, .{ .type = .i1 } };
    var b: mir.Builder = .{ .module = m, .function = try m.addFunction("f", .{ .params = params, .results = &.{owned} }) };
    const f = m.functionAt(b.function);

    // Each block leads to the next one, so that there is a way to it. Behind them is
    // the one for panics, if there is any.
    const count = random.intRangeAtMost(u32, 2, 7);
    for (0..count) |i| _ = try b.startBlock(if (i == 0) params else &.{ owned, .{ .type = .ref, .kind = kinds[random.uintLessThan(usize, 2)] } });
    var can_panic = false;
    const all_successors = try arena.alloc([]const u32, count + 1);
    for (all_successors[0..count], 0..) |*all, i| {
        const next: u32 = @intCast(@min(i + 1, count - 1));
        const other = random.intRangeLessThan(u32, 1, count);
        const way = if (i == count - 1) 4 else random.uintLessThan(u32, 4);
        if (way == 3) can_panic = true;
        all.* = try arena.dupe(u32, switch (way) {
            0, 1 => &.{ next, other },
            2 => &.{next},
            3 => &.{ next, count },
            else => &.{},
        });
    }
    all_successors[count] = &.{};
    if (can_panic) _ = try b.startBlock(&.{});
    const successors = all_successors[0..f.blocks.items.len];
    const graph: Graph = try .init(arena, successors);
    for (graph.order) |i| {
        b.block = @fromBackingInt(i);
        var refs: std.ArrayList(Value) = .empty;
        var pairs: std.ArrayList(Value) = .empty;
        // In this order, those before it have all of their operations.
        for (f.blocks.items, 0..) |block, j| {
            if (!graph.dominates(@intCast(j), i)) continue;
            for (block.params) |v| if (f.typeOf(v).type == .ref) try refs.append(arena, v);
            for (block.instructions.items) |in| for (in.results) |v| {
                if (f.typeOf(v).type == .ref) try refs.append(arena, v);
                if (f.typeOf(v).type == pair) try pairs.append(arena, v);
            };
        }
        const Pick = struct {
            random: std.Random,
            fn one(p: @This(), list: std.ArrayList(Value)) Value {
                // The new ones more often.
                const n = p.random.uintLessThan(usize, list.items.len);
                return list.items[@max(n, p.random.uintLessThan(usize, list.items.len))];
            }
        };
        const pick: Pick = .{ .random = random };
        const word = try b.addOne(.{ .int = .{ .value = 8 } }, .{ .type = .i64 });
        for (0..random.uintLessThan(usize, 8)) |_| {
            const x = pick.one(refs);
            const y = pick.one(refs);
            switch (random.uintLessThan(u32, 10)) {
                0 => try refs.append(arena, try b.addOne(.{ .alloc = .{ .descriptor = .{ .name = "t" }, .type = pair, .count = word, .site = 0 } }, owned)),
                1 => try refs.append(arena, try b.addOne(.{ .offset = .{ .base = x, .bytes = word } }, borrowed)),
                2, 3 => try refs.append(arena, try b.addOne(.{ .load = .{ .address = x } }, borrowed)),
                4 => _ = try b.add(.{ .ref_store = .{ .value = x, .address = y } }, &.{}),
                5 => try refs.append(arena, try b.addOne(.{ .call = .{ .function = callees[random.uintLessThan(usize, 3)], .args = try arena.dupe(Value, &.{ x, y }) } }, owned)),
                6 => try pairs.append(arena, try b.addOne(.{ .make = .{ .parts = try arena.dupe(Value, &.{ x, y }) } }, .{ .type = pair, .kind = kinds[random.uintLessThan(usize, 2)] })),
                7 => try pairs.append(arena, try b.addOne(.{ .load = .{ .address = x } }, .{ .type = pair, .kind = .borrowed })),
                8 => if (pairs.items.len > 0) try refs.append(arena, try b.addOne(.{ .extract = .{ .aggregate = pick.one(pairs), .index = 1 } }, borrowed)),
                9 => if (pairs.items.len > 0) {
                    const kind = kinds[random.uintLessThan(usize, 2)];
                    try refs.appendSlice(arena, try b.add(.{ .unpack = .{ .aggregate = pick.one(pairs) } }, &@as([2]mir.Typed, @splat(.{ .type = .ref, .kind = kind }))));
                },
                else => unreachable,
            }
        }
        const to = successors[i];
        const args = try arena.dupe(Value, &.{ pick.one(refs), pick.one(refs) });
        if (i >= count) {
            try b.end(.@"resume");
        } else if (to.len == 0) {
            try b.end(if (random.boolean()) .{ .ret = .{ .values = args[0..1] } } else .@"unreachable");
        } else if (to.len == 1) {
            try b.end(.{ .br = .{ .to = .{ .block = @fromBackingInt(to[0]), .args = args } } });
        } else if (to[1] >= count) {
            try b.end(.{ .invoke = .{
                .function = callees[3],
                .args = args,
                .to = .{ .block = @fromBackingInt(to[0]), .args = try arena.dupe(Value, &.{pick.one(refs)}) },
                .unwind = .{ .block = @fromBackingInt(to[1]) },
            } });
        } else try b.end(.{ .cond_br = .{
            .condition = f.blocks.items[0].params[2],
            .then = .{ .block = @fromBackingInt(to[0]), .args = args },
            .@"else" = .{ .block = @fromBackingInt(to[1]), .args = if (to[0] == to[1]) args else try arena.dupe(Value, &.{ pick.one(refs), pick.one(refs) }) },
        } });
    }
}

/// The first function and the data after `static.evaluate`.
fn expectEvaluated(expected: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var m = try read(arena.allocator(), text);
    var types: static.Types = .empty;
    try types.put(arena.allocator(), "type.pair", .{ .layout = .{ .size = 16, .alignment = 8 }, .type = null });
    _ = try static.evaluate(testing.allocator, &m, @fromBackingInt(0), &types);
    const result = try print(arena.allocator(), &m);
    try testing.expectEqualStrings(expected, result);
    _ = try read(arena.allocator(), result);
}

test "the values of variables are in static data if nothing else is needed" {
    // As from `var v = [2]*pair{{1, "b"}}`, where `pair` has an `int32` too.
    try expectEvaluated(
        \\data @"v" size 16 align 8 [0: @"init$static1"]
        \\data @"flags" size 3 align 1 [1: i8 1]
        \\data @"init$static1" size 16 align 8 [0: i32 1, 8: "b"]
        \\
        \\func @"init"() {
        \\b0:
        \\    ret ()
        \\}
        \\
    ,
        \\data @"v" size 16 align 8
        \\data @"flags" size 3 align 1 [0: i8 7]
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: i64 = int 1
        \\    %1: ref owned = alloc @"type.pair", {ref, ref}, %0, 0
        \\    %2: i32 = int 1
        \\    store %2, %1
        \\    %3: i64 = int 8
        \\    %4: ref borrowed = offset %1, %3
        \\    %5: ref unmanaged = bytes "b"
        \\    store %5, %4
        \\    %6: ref unmanaged = stack [2 x ref]
        \\    %7: [2 x ref] unmanaged = zero
        \\    store %7, %6
        \\    ref_store %1, %6
        \\    %8: [2 x ref] unmanaged = load %6
        \\    %9: ref unmanaged = address @"v"
        \\    store %8, %9
        \\    %10: ref unmanaged = address @"flags"
        \\    %11: i1 = int 0
        \\    %12: i1 = int 1
        \\    %13: {i1, i1, i1} = make (%11, %12, %11)
        \\    store %13, %10
        \\    ret ()
        \\}
        \\
    );
}

test "what stays finds an object as it was" {
    // The call can use `a`, which has a value, but not `b`.
    try expectEvaluated(
        \\data @"a" size 8 align 8 [0: i64 1]
        \\data @"b" size 8 align 8 [0: i64 2]
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    call @"f", ()
        \\    %2: i64 = int 2
        \\    store %2, %0
        \\    %3: ref unmanaged = address @"b"
        \\    %5: i64 = load %0
        \\    store %5, %3
        \\    ret ()
        \\}
        \\
        \\func @"f"() nounwind
        \\
    ,
        \\data @"a" size 8 align 8
        \\data @"b" size 8 align 8
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %1: i64 = int 1
        \\    store %1, %0
        \\    call @"f", ()
        \\    %2: i64 = int 2
        \\    store %2, %0
        \\    %3: ref unmanaged = address @"b"
        \\    store %2, %3
        \\    %4: i64 = load %3
        \\    %5: i64 = load %0
        \\    store %5, %3
        \\    ret ()
        \\}
        \\
        \\func @"f"() nounwind
        \\
    );
    // The function of the runtime gets an object, and with it another one.
    try expectEvaluated(
        \\data @"a" size 8 align 8 [0: i64 3]
        \\data @"b" size 8 align 8
        \\data @"init$static0" size 8 align 8 [0: i64 1]
        \\data @"init$static1" size 8 align 8 [0: @"init$static0"]
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"init$static0"
        \\    %1: ref unmanaged = address @"init$static1"
        \\    %2: i64 = int 1
        \\    call @"zgo_f", (%1)
        \\    %4: i64 = load %0
        \\    %5: ref unmanaged = address @"b"
        \\    store %4, %5
        \\    store %2, %0
        \\    ret ()
        \\}
        \\
        \\func @"zgo_f"(ref borrowed) nounwind c_abi
        \\
    ,
        \\data @"a" size 8 align 8
        \\data @"b" size 8 align 8
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = stack i64
        \\    %1: ref unmanaged = stack ref
        \\    store %0, %1
        \\    %2: i64 = int 1
        \\    store %2, %0
        \\    %3: ref unmanaged = address @"a"
        \\    store %2, %3
        \\    call @"zgo_f", (%1)
        \\    %4: i64 = load %0
        \\    %5: ref unmanaged = address @"b"
        \\    store %4, %5
        \\    store %2, %0
        \\    %6: i64 = int 3
        \\    store %6, %3
        \\    ret ()
        \\}
        \\
        \\func @"zgo_f"(ref borrowed) nounwind c_abi
        \\
    );
    // The value from before the change is needed after it.
    try expectEvaluated(
        \\data @"a" size 8 align 8 [0: i64 5]
        \\data @"b" size 8 align 8
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %1: i64 = load %0
        \\    %2: i64 = int 1
        \\    store %2, %0
        \\    %3: i64 = add %1, %1
        \\    %4: ref unmanaged = address @"b"
        \\    store %3, %4
        \\    ret ()
        \\}
        \\
    ,
        \\data @"a" size 8 align 8 [0: i64 5]
        \\data @"b" size 8 align 8
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %1: i64 = load %0
        \\    %2: i64 = int 1
        \\    store %2, %0
        \\    %3: i64 = add %1, %1
        \\    %4: ref unmanaged = address @"b"
        \\    store %3, %4
        \\    ret ()
        \\}
        \\
    );
}

test "only blocks that run once are evaluated" {
    try expectEvaluated(
        \\data @"a" size 24 align 8 [0: i64 1]
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %1: i64 = int 1
        \\    %2: i1 = call @"f", ()
        \\    cond_br %2, then b1, else b2
        \\b1:
        \\    %3: i64 = int 2
        \\    %4: i64 = int 8
        \\    %5: ref unmanaged = offset %0, %4
        \\    store %3, %5
        \\    br to b2
        \\b2:
        \\    %6: i64 = int 16
        \\    %7: ref unmanaged = offset %0, %6
        \\    store %1, %7
        \\    %8: i1 = call @"f", ()
        \\    cond_br %8, then b2, else b3
        \\b3:
        \\    ret ()
        \\}
        \\
        \\func @"f"() -> (i1) nounwind
        \\
    ,
        \\data @"a" size 24 align 8
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %1: i64 = int 1
        \\    store %1, %0
        \\    %2: i1 = call @"f", ()
        \\    cond_br %2, then b1, else b2
        \\b1:
        \\    %3: i64 = int 2
        \\    %4: i64 = int 8
        \\    %5: ref unmanaged = offset %0, %4
        \\    store %3, %5
        \\    br to b2
        \\b2:
        \\    %6: i64 = int 16
        \\    %7: ref unmanaged = offset %0, %6
        \\    store %1, %7
        \\    %8: i1 = call @"f", ()
        \\    cond_br %8, then b2, else b3
        \\b3:
        \\    ret ()
        \\}
        \\
        \\func @"f"() -> (i1) nounwind
        \\
    );
}

test "memory is evaluated by its bytes" {
    try expectEvaluated(
        \\data @"a" size 32 align 8 [0: i32 1, 4: i32 2, 8: i64 3, 16: i8 4, 24: "x"]
        \\data @"b" size 32 align 8 [0: i32 1, 4: i32 2, 16: i8 4, 24: "x"]
        \\data @"c" size 16 align 8 [0: i32 1, 4: i32 2, 8: i64 6]
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %2: ref unmanaged = address @"c"
        \\    %4: i64 = int 8
        \\    %7: f32 = float 0xbf800000
        \\    %8: ref unmanaged = offset %2, %4
        \\    store %7, %8
        \\    %9: i64 = int -9
        \\    %10: ref unmanaged = offset %0, %9
        \\    store %4, %10
        \\    ret ()
        \\}
        \\
    ,
        \\data @"a" size 32 align 8 [0: i32 1, 4: i32 2, 8: i64 3, 16: i8 4, 24: "x"]
        \\data @"b" size 32 align 8 [0: i64 9, 24: i64 9]
        \\data @"c" size 16 align 8 [0: i64 5, 8: i64 6]
        \\
        \\func @"init"() {
        \\b0:
        \\    %0: ref unmanaged = address @"a"
        \\    %1: ref unmanaged = address @"b"
        \\    %2: ref unmanaged = address @"c"
        \\    %3: i64 = int 32
        \\    move %1, %0, %3
        \\    %4: i64 = int 8
        \\    %5: ref unmanaged = offset %1, %4
        \\    clear %5, %4
        \\    %6: i64 = load %0
        \\    store %6, %2
        \\    %7: f32 = float 0xbf800000
        \\    %8: ref unmanaged = offset %2, %4
        \\    store %7, %8
        \\    %9: i64 = int -9
        \\    %10: ref unmanaged = offset %0, %9
        \\    store %4, %10
        \\    ret ()
        \\}
        \\
    );
}
