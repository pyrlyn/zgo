//! The functions without a body and the variables of other packages that nothing provides.
//! Stock Go has them in assembly, or in its runtime. docs/overlay.md says what to do about one.

const std = @import("std");
const gsir = @import("gsir/gsir.zig");
const mir = @import("mir/mir.zig");
const front_end = @import("front.zig");
const Front = front_end.Front;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// What the files of a program declare and define. All text has to live as long as this.
pub const Symbols = struct {
    arena: Allocator,
    /// The places of those that have no code or memory where they are declared.
    declared: std.StringArrayHashMapUnmanaged(Place) = .empty,
    defined: std.StringHashMapUnmanaged(void) = .empty,

    const Place = struct { file: []const u8, line: u32, column: u32 };

    pub fn add(symbols: *Symbols, file: *const gsir.File) Allocator.Error!void {
        for (file.functions) |*f| switch (f.kind) {
            .imported => {},
            .external => try symbols.declare(file, f.link_name, f.symbol, f.pos),
            .defined, .shared => try symbols.defined.put(symbols.arena, try symbols.nameOf(file, f.link_name, f.symbol), {}),
        };
        for (file.globals) |*g| if (g.defined) {
            if (g.link_name == .empty or file.isIn(0, g.link_name)) {
                try symbols.defined.put(symbols.arena, try symbols.nameOf(file, g.link_name, g.symbol), {});
            } else try symbols.declare(file, g.link_name, g.symbol, g.pos);
        };
    }

    fn declare(symbols: *Symbols, file: *const gsir.File, link_name: gsir.String, symbol: gsir.String, pos: gsir.Position) Allocator.Error!void {
        const name = try symbols.nameOf(file, link_name, symbol);
        // zgo's runtime and LLVM have them, or the code generator makes them. A test compares the names in the overlay with the runtime.
        if (link_name != .empty) for ([_][]const u8{ "zgo_", "llvm.", mir.atomic_prefix }) |prefix| if (std.mem.startsWith(u8, name, prefix)) return;
        const entry = try symbols.declared.getOrPut(symbols.arena, name);
        if (!entry.found_existing) entry.value_ptr.* = .{
            .file = try symbols.arena.dupe(u8, if (pos.file == .none) "" else file.string(file.files[@backingInt(pos.file) - 1])),
            .line = pos.line,
            .column = pos.column,
        };
    }

    fn nameOf(symbols: *Symbols, file: *const gsir.File, link_name: gsir.String, symbol: gsir.String) Allocator.Error![]const u8 {
        return symbols.arena.dupe(u8, file.string(if (link_name != .empty) link_name else symbol));
    }

    /// Writes the missing ones, or only those that are in `text`. Returns how many there are.
    pub fn write(symbols: *const Symbols, text: ?[]const u8, w: *Io.Writer) Io.Writer.Error!usize {
        var count: usize = 0;
        for (symbols.declared.keys(), symbols.declared.values()) |name, place| {
            if (symbols.defined.contains(name)) continue;
            if (text) |t| if (!hasWord(t, name)) continue;
            try w.print("{s}:{d}:{d}: {s} has no implementation in zgo\n", .{ place.file, place.line, place.column, name });
            count += 1;
        }
        return count;
    }
};

/// Whether the name is in the text, and not as a part of a longer one. macOS puts a `_` in front of names.
fn hasWord(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, name)) |at| {
        const end = at + name.len;
        from = at + 1;
        const start = if (at > 0 and text[at - 1] == '_') at - 1 else at;
        if ((start == 0 or !isPart(text[start - 1])) and (end == text.len or !isPart(text[end]))) return true;
    }
    return false;
}

fn isPart(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '/' or c == '$';
}

/// Prints those of the packages and everything that they import. Returns the exit code.
pub fn dump(init: std.process.Init, packages: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const arena = init.arena.allocator();
    var symbols: Symbols = .{ .arena = arena };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // Other packages declare what the runtime defines.
    for ([_][]const []const u8{ packages, &.{"runtime"} }) |list| {
        const front = try Front.run(init, list, .{}, err) orelse return 1;
        defer front.deinit();
        var names: std.ArrayList([]const u8) = .empty;
        try names.appendSlice(arena, front.names);
        while (names.pop()) |name| {
            if ((try seen.getOrPut(arena, name)).found_existing) continue;
            const file = try front.read(arena, name) orelse return 1;
            try symbols.add(&file);
            for (file.packages) |package| if (package.direct) try names.append(arena, try front_end.fileName(arena, file.string(package.path)));
        }
    }
    _ = try symbols.write(null, out);
    return 0;
}

test hasWord {
    try std.testing.expect(hasWord("undefined symbol: _runtime.Caller\n", "runtime.Caller"));
    try std.testing.expect(hasWord("undefined symbol: runtime.Caller", "runtime.Caller"));
    try std.testing.expect(!hasWord("undefined symbol: runtime.Callers", "runtime.Caller"));
    try std.testing.expect(!hasWord("undefined symbol: my/runtime.Caller", "runtime.Caller"));
}
