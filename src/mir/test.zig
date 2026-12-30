//! Tests of the text form, the verifier and the analyses.

const std = @import("std");
const mir = @import("mir.zig");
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
    try expectSame(a, b, a.files.items, b.files.items);
    try expectSame(a, b, a.data.items, b.data.items);
    try testing.expectEqual(a.functions.items.len, b.functions.items.len);
    for (a.functions.items, b.functions.items) |f, g| {
        try testing.expectEqualStrings(f.name, g.name);
        try expectSame(a, b, f.signature, g.signature);
        try testing.expectEqual(f.shared, g.shared);
        try expectSame(a, b, f.values.items, g.values.items);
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
        var m: mir.Module = .{ .arena = arena };
        // The names of functions are different.
        for ([_][]const u8{ "main.f", "", "a \"b\"\n// \\\xff" }) |name| {
            const f = try m.addFunction(name, .{});
            var r: Random = .{ .b = .{ .module = &m, .function = f }, .random = random };
            m.functionAt(f).signature = try r.any(mir.Signature);
            m.functionAt(f).shared = random.boolean();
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
    if (std.mem.startsWith(u8, text, "func") or std.mem.startsWith(u8, text, "data")) return text;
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

        const live: mir.Liveness = try .init(arena, f, graph);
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
