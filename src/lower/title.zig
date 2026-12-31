//! The names that `runtime`, stack traces and debuggers have for functions.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const Allocator = std.mem.Allocator;

/// By the number of the function in the file, as `gc` names it if it inlines
/// nothing. Empty for functions that are not in the source, such as wrappers.
pub fn all(arena: Allocator, file: *const gsir.File) Allocator.Error![]const []const u8 {
    var t: Titles = .{
        .arena = arena,
        .file = file,
        .names = try arena.alloc(?[]const u8, file.functions.len),
        .numbers = try arena.alloc(u32, file.functions.len),
    };
    @memset(t.names, null);
    @memset(t.numbers, 0);

    var literals: std.ArrayList(Literal) = .empty;
    for (file.functions, 0..) |*f, i| if (f.parent.index()) |parent| {
        const number = std.mem.cutLast(u8, file.string(f.symbol), "$") orelse continue;
        try literals.append(arena, .{
            .parent = parent,
            .is_range = f.flags.loop_body,
            .number = std.fmt.parseInt(u32, number[1], 10) catch continue,
            .function = @intCast(i),
        });
    };
    // Symbols have one number for both kinds of literals.
    std.mem.sort(Literal, literals.items, {}, Literal.lessThan);
    var count: u32 = 0;
    for (literals.items, 0..) |literal, i| {
        const before = if (i > 0) literals.items[i - 1] else null;
        count = if (before != null and before.?.parent == literal.parent and before.?.is_range == literal.is_range) count + 1 else 1;
        t.numbers[literal.function] = count;
    }

    const result = try arena.alloc([]const u8, file.functions.len);
    for (result, 0..) |*title, i| title.* = try t.of(@intCast(i));
    return result;
}

const Literal = struct {
    parent: u32,
    is_range: bool,
    number: u32,
    function: u32,

    fn lessThan(_: void, a: Literal, b: Literal) bool {
        if (a.parent != b.parent) return a.parent < b.parent;
        if (a.is_range != b.is_range) return b.is_range;
        return a.number < b.number;
    }
};

const Titles = struct {
    arena: Allocator,
    file: *const gsir.File,
    names: []?[]const u8,
    /// Of a literal among those of its kind in the function around it, from 1.
    numbers: []u32,

    fn of(t: *Titles, i: u32) Allocator.Error![]const u8 {
        if (t.names[i]) |known| return known;
        const f = &t.file.functions[i];
        const symbol = t.file.string(f.symbol);
        // For a function that contains itself, which only a wrong file has.
        t.names[i] = symbol;
        const name = if (f.flags.wrapper)
            ""
        else if (t.numbers[i] > 0) name: {
            const parent = f.parent.index().?;
            const suffix = if (f.flags.loop_body) "-range" else if (t.numbers[parent] > 0) "." else ".func";
            break :name try std.fmt.allocPrint(t.arena, "{s}{s}{d}", .{ try t.of(parent), suffix, t.numbers[i] });
        } else try t.declared(f, symbol) orelse symbol;
        t.names[i] = name;
        return name;
    }

    /// Null if the symbol is not that of a function in a package.
    fn declared(t: *Titles, f: *const gsir.Function, symbol: []const u8) Allocator.Error!?[]const u8 {
        if (f.package == .none) return null;
        const package = t.file.packages[@backingInt(f.package) - 1];
        const path = t.file.string(package.path);
        const prefix = if (std.mem.eql(u8, t.file.string(package.name), "main")) "main" else try escape(t.arena, path);

        const is_method = std.mem.startsWith(u8, symbol, "(");
        const is_pointer = std.mem.startsWith(u8, symbol, "(*");
        var rest = symbol[@as(usize, @intFromBool(is_method)) + @intFromBool(is_pointer) ..];
        rest = std.mem.cutPrefix(u8, rest, path) orelse return null;
        rest = std.mem.cutPrefix(u8, rest, ".") orelse return null;
        const first = takeName(&rest) orelse return null;
        if (!is_method) {
            // `init` functions have numbers from 1, and in `runtime` from 0.
            if (std.mem.cutPrefix(u8, rest, "#")) |number| {
                const n = std.fmt.parseInt(u32, number, 10) catch return null;
                return try std.fmt.allocPrint(t.arena, "{s}.{s}.{d}", .{ prefix, first.text, n -| 1 });
            }
            return if (rest.len > 0) null else try std.fmt.allocPrint(t.arena, "{s}.{s}{s}", .{ prefix, first.text, first.arguments() });
        }
        rest = std.mem.cutPrefix(u8, rest, ").") orelse return null;
        const method = takeName(&rest) orelse return null;
        if (rest.len > 0) return null;
        const format = "{s}.{s}{s}{s}{s}.{s}{s}";
        return try std.fmt.allocPrint(t.arena, format, .{
            prefix,                      if (is_pointer) "(*" else "", first.text,         first.arguments(),
            if (is_pointer) ")" else "", method.text,                  method.arguments(),
        });
    }
};

const Name = struct {
    text: []const u8,
    is_instance: bool,

    /// What `runtime` shows for type arguments.
    fn arguments(name: Name) []const u8 {
        return if (name.is_instance) "[...]" else "";
    }
};

/// Takes a name from the start of `rest`, with its type arguments.
fn takeName(rest: *[]const u8) ?Name {
    const text = rest.*;
    const end = std.mem.findAny(u8, text, "[).#$") orelse text.len;
    if (end == 0) return null;
    rest.* = text[end..];
    if (end == text.len or text[end] != '[') return .{ .text = text[0..end], .is_instance = false };
    var depth: usize = 0;
    for (text[end..], end..) |char, i| {
        if (char == '[') depth += 1;
        if (char != ']') continue;
        depth -= 1;
        if (depth > 0) continue;
        rest.* = text[i + 1 ..];
        return .{ .text = text[0..end], .is_instance = true };
    }
    return null;
}

/// A path as it is in the names of `gc`.
fn escape(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const last = if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0;
    var result: std.ArrayList(u8) = .empty;
    for (path, 0..) |char, i| {
        if (char <= ' ' or char == '%' or char == '"' or char >= 0x7f or char == '.' and i >= last) {
            try result.print(arena, "%{x:0>2}", .{char});
        } else try result.append(arena, char);
    }
    return result.items;
}

const testing = std.testing;
const programs = @import("../codegen/llvm/descriptor_test.zig");
const frontend = @import("../gsir/test.zig");

test "functions have the names that stock Go gives them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try programs.writeFile(tmp.dir, "go.mod", "module names\n\ngo 1.27\n");
    for ([_][]const u8{ "main.go", "lib.v1/lib.go" }) |path| {
        const source = try std.fs.path.join(arena, &.{ "test/names", path });
        try programs.writeFile(tmp.dir, path, try std.Io.Dir.cwd().readFileAlloc(testing.io, source, arena, .unlimited));
    }

    var titles: std.StringHashMapUnmanaged(void) = .empty;
    _ = try frontend.encode(arena, tmp.dir, ".", programs.host.goos, programs.host.goarch);
    for ([_][]const u8{ "names", "names/lib.v1" }) |path| {
        const file = try programs.load(arena, tmp.dir, path);
        for (try all(arena, &file)) |title| try titles.put(arena, title, {});
    }
    const printed = try programs.run(arena, tmp.dir, &.{ "go", "run", "-gcflags=all=-l", "." }, null);
    var lines = std.mem.tokenizeScalar(u8, printed, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        count += 1;
        if (!titles.contains(line)) {
            std.debug.print("no function has the name {s}\n", .{line});
            return error.WrongName;
        }
    }
    try testing.expectEqual(40, count);
}
