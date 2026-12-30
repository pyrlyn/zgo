//! The types of closure objects: a struct with the address of the code, and
//! the captured values behind it.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const Allocator = std.mem.Allocator;
const Field = gsir.Type.Field;
const TypeIndex = gsir.TypeIndex;

pub const Closures = struct {
    /// The file with the types of the closures behind its own.
    file: *const gsir.File,
    /// By the number of the function. `none` if it captures nothing.
    types: []const TypeIndex,

    pub fn init(arena: Allocator, file: *const gsir.File) Allocator.Error!Closures {
        var captures: usize = 0;
        for (file.functions) |f| captures = @max(captures, f.free.len);
        const types = try arena.alloc(TypeIndex, file.functions.len);
        @memset(types, .none);
        if (captures == 0) return .{ .file = file, .types = types };

        // `gc` has the same names. They are not in a package, so a type of the
        // program can be equal, and then its descriptor is too.
        const names = try arena.alloc([]const u8, 1 + captures);
        names[0] = "F";
        for (names[1..], 0..) |*name, i| name.* = try std.fmt.allocPrint(arena, "X{d}", .{i});

        var all: std.ArrayList(gsir.Type) = .empty;
        try all.appendSlice(arena, file.types);
        var known: std.HashMapUnmanaged([]const Field, TypeIndex, Context, std.hash_map.default_max_load_percentage) = .empty;
        // The names in the file, which has each of them once.
        const strings = try arena.alloc(gsir.String, names.len);
        var more: std.ArrayList([]const u8) = .empty;
        try more.appendSlice(arena, file.strings);
        var by_text: std.StringHashMapUnmanaged(gsir.String) = .empty;
        for (file.strings, 0..) |text, i| try by_text.put(arena, text, @fromBackingInt(@intCast(i)));
        for (names, strings) |name, *string| string.* = by_text.get(name) orelse new: {
            try more.append(arena, name);
            break :new @fromBackingInt(@intCast(more.items.len - 1));
        };
        for (file.types, 0..) |t, i| {
            if (t == .@"struct") try known.put(arena, t.@"struct", @fromBackingInt(@intCast(i)));
        }

        for (file.functions, types) |f, *t| {
            if (f.free.len == 0) continue;
            const fields = try arena.alloc(Field, 1 + f.free.len);
            for (fields, strings[0..fields.len], 0..) |*field, name, i| field.* = .{
                .name = name,
                .package = .none,
                .type = if (i == 0) .uintptr else f.free[i - 1].type,
                .embedded = false,
                .tag = .empty,
            };
            const entry = try known.getOrPut(arena, fields);
            if (!entry.found_existing) {
                entry.value_ptr.* = @fromBackingInt(@intCast(all.items.len));
                try all.append(arena, .{ .@"struct" = fields });
            }
            t.* = entry.value_ptr.*;
        }
        const extended = try arena.create(gsir.File);
        extended.* = file.*;
        extended.types = all.items;
        extended.strings = more.items;
        return .{ .file = extended, .types = types };
    }

    const Context = struct {
        pub fn hash(_: Context, fields: []const Field) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHashStrat(&hasher, fields, .Deep);
            return hasher.final();
        }
        pub fn eql(_: Context, a: []const Field, b: []const Field) bool {
            if (a.len != b.len) return false;
            return for (a, b) |x, y| {
                if (!std.meta.eql(x, y)) break false;
            } else true;
        }
    };
};
