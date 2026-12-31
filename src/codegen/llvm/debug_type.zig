//! Describes the types of variables for debuggers, which show them as those of
//! C: a slice is a struct, and a map a pointer.

const std = @import("std");
const gsir = @import("../../gsir/gsir.zig");
const Layouts = @import("../../lower/layout.zig").Layouts;
const Names = @import("descriptor.zig").Names;
const llvm = @import("llvm.zig");
const Allocator = std.mem.Allocator;
const TypeIndex = gsir.TypeIndex;
const Metadata = llvm.Metadata;
const Field = llvm.DebugBuilder.Field;

pub const Types = struct {
    arena: Allocator,
    b: llvm.DebugBuilder,
    /// A verified file.
    file: *const gsir.File,
    layouts: *Layouts,
    names: *Names,
    /// As in `Debug`.
    files: []const *Metadata,
    known: std.AutoHashMapUnmanaged(TypeIndex, *Metadata) = .empty,

    pub fn get(types: *Types, t: TypeIndex) Allocator.Error!*Metadata {
        if (types.known.get(t)) |known| return known;
        const b = types.b;
        const name = try types.names.get(t, .package_name);
        if (@backingInt(t) < TypeIndex.first) {
            const result = try types.predeclared(t, name);
            try types.known.put(types.arena, t, result);
            return result;
        }
        const result = switch (types.file.typ(t).*) {
            // It can have parts with a pointer to it. Other types only have
            // that through one with a name.
            .named => |named| named: {
                const place: llvm.DebugBuilder.Place = .{ .file = types.fileOf(named.pos), .line = named.pos.line };
                const unfinished = b.unfinishedType(name, place);
                try types.known.put(types.arena, t, unfinished);
                const result = switch (types.file.typ(named.underlying).*) {
                    .@"struct" => try types.structure(named.underlying, name, place),
                    else => b.nameFor(try types.get(named.underlying), name, place),
                };
                llvm.DebugBuilder.replace(unfinished, result);
                break :named result;
            },
            .@"struct" => try types.structure(t, name, types.nowhere()),
            .pointer => |elem| b.pointerTo(try types.get(elem)),
            .slice => |elem| try types.words(name, &.{ "array", "len", "cap" }, &.{ b.pointerTo(try types.get(elem)), try types.get(.int), try types.get(.int) }),
            .array => |array| b.arrayOf(try types.get(array.elem), array.len, types.layouts.of(t).size),
            .interface => |methods| try types.words(name, &.{ if (methods.len == 0) "type" else "tab", "data" }, &.{ b.pointerTo(null), b.pointerTo(null) }),
            .map, .chan, .func => b.nameFor(b.pointerTo(null), name, types.nowhere()),
            // Those are not the types of variables.
            .predeclared, .tuple, .range_iterator, .defer_stack => b.pointerTo(null),
        };
        try types.known.put(types.arena, t, result);
        return result;
    }

    fn predeclared(types: *Types, t: TypeIndex, name: []const u8) Allocator.Error!*Metadata {
        const b = types.b;
        const size = types.layouts.of(t).size;
        return switch (t) {
            .bool => b.basicType(name, size, .boolean),
            .int, .int8, .int16, .int32, .int64 => b.basicType(name, size, .signed),
            .uint, .uint8, .uint16, .uint32, .uint64, .uintptr => b.basicType(name, size, .unsigned),
            .float32, .float64 => b.basicType(name, size, .float),
            .complex64, .complex128 => b.basicType(name, size, .complex),
            .string => try types.words(name, &.{ "str", "len" }, &.{ b.pointerTo(try types.get(.uint8)), try types.get(.int) }),
            .unsafe_pointer, .none, _ => b.nameFor(b.pointerTo(null), name, types.nowhere()),
        };
    }

    fn words(types: *Types, name: []const u8, names: []const []const u8, parts: []const *Metadata) Allocator.Error!*Metadata {
        const fields = try types.arena.alloc(Field, names.len);
        for (fields, names, parts, 0..) |*field, text, part, i| field.* = .{ .name = text, .type = part, .size = 8, .offset = 8 * i };
        return types.b.structType(types.arena, name, types.nowhere(), 8 * names.len, fields);
    }

    fn structure(types: *Types, t: TypeIndex, name: []const u8, place: llvm.DebugBuilder.Place) Allocator.Error!*Metadata {
        const parts = types.file.typ(t).@"struct";
        const layout = types.layouts.of(t);
        const fields = try types.arena.alloc(Field, parts.len);
        for (fields, parts, layout.offsets) |*field, part, offset| field.* = .{
            .name = types.file.string(part.name),
            .type = try types.get(part.type),
            .size = types.layouts.of(part.type).size,
            .offset = offset,
        };
        return types.b.structType(types.arena, name, place, layout.size, fields);
    }

    fn nowhere(types: *const Types) llvm.DebugBuilder.Place {
        return .{ .file = types.fileOf(.{}) };
    }

    fn fileOf(types: *const Types, pos: gsir.Position) *Metadata {
        return types.files[if (pos.file == .none) types.files.len - 1 else @backingInt(pos.file) - 1];
    }

    /// Describes the package-level variables of the package.
    pub fn globals(types: *Types, module: llvm.Module) Allocator.Error!void {
        const file = types.file;
        for (file.globals) |g| {
            if (!g.defined) continue;
            const symbol = file.string(g.symbol);
            const value = module.find(try types.arena.dupeSentinel(u8, symbol, 0)) orelse continue;
            // Each package has a unit of its own, so a debugger looks first at
            // those of the package where the program stands.
            const path = file.string(file.packages[@backingInt(g.package)].path);
            types.b.global(value, .{
                .name = symbol[path.len + 1 ..],
                .file = types.fileOf(g.pos),
                .line = g.pos.line,
                .type = try types.get(file.typ(g.type).pointer),
            }, symbol);
        }
    }
};
