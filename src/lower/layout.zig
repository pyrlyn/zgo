//! Sizes, alignments, field offsets and references of the types of a GSIR
//! file, by the rules of Go's own compiler, because the frontend has already
//! computed `unsafe.Sizeof` with them. docs/arc.md has the rules.

const std = @import("std");
const Allocator = std.mem.Allocator;
const abi = @import("abi");
const gsir = @import("../gsir/gsir.zig");
const File = gsir.File;
const TypeIndex = gsir.TypeIndex;
const word = abi.word;

/// Go's compiler accepts types below this size on 64-bit targets.
const max_size = 1 << 50;
/// Makes a bitmap of 64 MiB. Arrays need only the one of their elements.
const max_pointer_bytes = 1 << 32;

pub const Layout = struct {
    size: u64 = 0,
    alignment: u8 = 1,
    /// No reference is behind these bytes.
    pointer_bytes: u64 = 0,
    equality: Equality = .bytes,
    /// Of the fields of a struct.
    offsets: []const u64 = &.{},
    /// References to such values are not references. Go's runtime uses that
    /// for memory outside of the heap.
    not_in_heap: bool = false,

    /// What `==` has to look at.
    pub const Equality = enum {
        never,
        /// All bytes.
        bytes,
        /// Not all bytes, or something else than them.
        value,
    };

    /// An interface holds such a value itself and not its address.
    pub fn isDirect(layout: Layout) bool {
        return layout.size == word and layout.pointer_bytes == word;
    }
};

pub const Layouts = struct {
    file: *const File,
    /// Those of tuples, range iterators and defer stacks have no meaning.
    all: []const Layout,
    /// Every type once, after those of which its values consist.
    order: []const TypeIndex,

    /// A value is a reference and nothing around it. A method gets it as the
    /// word that an interface has.
    pub fn isReference(layouts: Layouts, t: TypeIndex) bool {
        return layouts.of(t).isDirect() and switch (layouts.file.typ(layouts.file.underlying(t)).*) {
            .array, .@"struct" => false,
            else => true,
        };
    }

    /// Fails for types that are too large. The file has to be verified.
    pub fn init(arena: Allocator, file: *const File, problem: *gsir.Problem) gsir.Error!Layouts {
        const all = try arena.alloc(Layout, file.types.len);
        var c: Computation = .{
            .arena = arena,
            .file = file,
            .all = all,
            .done = try .initEmpty(arena, all.len),
            .problem = problem,
        };
        @memset(all, .{});
        for (0..all.len) |i| try c.compute(@fromBackingInt(@intCast(i)));
        // A type can contain a pointer to itself, so the first time a pointer
        // did not know whether its element is on the heap.
        for (all) |layout| if (layout.not_in_heap) {
            c.done.unsetAll();
            c.order.clearRetainingCapacity();
            for (0..all.len) |i| try c.compute(@fromBackingInt(@intCast(i)));
            break;
        };
        return .{ .file = file, .all = all, .order = c.order.items };
    }

    pub fn of(layouts: Layouts, t: TypeIndex) Layout {
        return layouts.all[@backingInt(t)];
    }

    /// The array that `t` is, with the elements of the innermost arrays: an
    /// `[2][3]T` is six times `T`. Any other type is one time itself.
    pub fn repeated(layouts: Layouts, t: TypeIndex) gsir.Type.Array {
        var result: gsir.Type.Array = .{ .len = 1, .elem = t };
        while (true) {
            switch (layouts.file.typ(layouts.file.underlying(result.elem)).*) {
                .array => |array| {
                    // The size of the array has a limit, but the length has none if it is 0.
                    result.len = if (layouts.of(array.elem).size == 0) 0 else result.len * array.len;
                    result.elem = array.elem;
                },
                else => return result,
            }
        }
    }

    /// See `abi.map_group`.
    pub const MapGroup = struct {
        entry_size: u64,
        /// Of the element in an entry.
        elem_offset: u64,
        layout: Layout,
    };

    pub fn mapGroup(layouts: Layouts, arena: Allocator, t: TypeIndex, problem: *gsir.Problem) gsir.Error!MapGroup {
        const map = layouts.file.typ(t).map;
        const key = layouts.of(map.key);
        const elem = layouts.of(map.elem);
        const elem_offset = std.mem.alignForward(u64, key.size, elem.alignment);
        const entry_size = std.mem.alignForward(u64, elem_offset + elem.size, @max(key.alignment, elem.alignment));
        const size = word + abi.map_group * entry_size;
        if (size >= max_size) return tooLarge(arena, t, "has entries larger than the address space", problem);
        const pointer_bytes = if (elem.pointer_bytes > 0) elem_offset + elem.pointer_bytes else key.pointer_bytes;
        return .{ .entry_size = entry_size, .elem_offset = elem_offset, .layout = .{
            .size = size,
            .alignment = word,
            .pointer_bytes = if (pointer_bytes == 0) 0 else word + (abi.map_group - 1) * entry_size + pointer_bytes,
            .equality = .never,
        } };
    }

    /// As `pointers`, for a group.
    pub fn mapGroupPointers(layouts: Layouts, arena: Allocator, t: TypeIndex, group: MapGroup, problem: *gsir.Problem) gsir.Error![]const u8 {
        if (group.layout.pointer_bytes > max_pointer_bytes) return tooLarge(arena, t, "has too many references", problem);
        const bits = try arena.alloc(u8, @intCast(std.math.divCeil(u64, group.layout.pointer_bytes, 8 * word) catch unreachable));
        @memset(bits, 0);
        const map = layouts.file.typ(t).map;
        for ([_]TypeIndex{ map.key, map.elem }, [_]u64{ 0, group.elem_offset }) |part, offset| {
            const own = try layouts.pointers(arena, part, problem);
            for (0..@intCast(layouts.of(part).pointer_bytes / word)) |i| {
                if (own[i / 8] >> @intCast(i % 8) & 1 == 0) continue;
                for (0..abi.map_group) |entry| {
                    const at = (word + entry * group.entry_size + offset) / word + i;
                    bits[@intCast(at / 8)] |= @as(u8, 1) << @intCast(at % 8);
                }
            }
        }
        return bits;
    }

    /// A bit for each word of the `pointer_bytes` of `t`, the lowest first:
    /// whether it is a reference.
    pub fn pointers(layouts: Layouts, arena: Allocator, t: TypeIndex, problem: *gsir.Problem) gsir.Error![]const u8 {
        const bytes = layouts.of(t).pointer_bytes;
        if (bytes > max_pointer_bytes) return tooLarge(arena, t, "has too many references", problem);
        const bits = try arena.alloc(u8, @intCast(std.math.divCeil(u64, bytes, 8 * word) catch unreachable));
        @memset(bits, 0);

        // Values that are still to be added. No recursion, see `compute`.
        const Values = struct { type: TypeIndex, offset: u64, count: u64 };
        var stack: std.ArrayList(Values) = .empty;
        try stack.append(arena, .{ .type = t, .offset = 0, .count = 1 });
        while (stack.pop()) |values| {
            const layout = layouts.of(values.type);
            if (values.count == 0 or layout.pointer_bytes == 0) continue;
            if (values.count > 1) try stack.append(arena, .{
                .type = values.type,
                .offset = values.offset + layout.size,
                .count = values.count - 1,
            });
            const at = switch (layouts.file.typ(values.type).*) {
                .named => |named| {
                    try stack.append(arena, .{ .type = named.underlying, .offset = values.offset, .count = 1 });
                    continue;
                },
                .array => |array| {
                    try stack.append(arena, .{ .type = array.elem, .offset = values.offset, .count = array.len });
                    continue;
                },
                .@"struct" => |fields| {
                    for (fields, layout.offsets) |field, offset| {
                        try stack.append(arena, .{ .type = field.type, .offset = values.offset + offset, .count = 1 });
                    }
                    continue;
                },
                // The first word says which type the second one has.
                .interface => values.offset + word,
                else => values.offset,
            } / word;
            bits[@intCast(at / 8)] |= @as(u8, 1) << @intCast(at % 8);
        }
        return bits;
    }
};

fn tooLarge(arena: Allocator, t: TypeIndex, text: []const u8, problem: *gsir.Problem) gsir.Error {
    problem.* = .{ .text = try std.fmt.allocPrint(arena, "type {d}: {s}", .{ @backingInt(t), text }) };
    return error.BadGsir;
}

const Computation = struct {
    arena: Allocator,
    file: *const File,
    all: []Layout,
    done: std.DynamicBitSetUnmanaged,
    order: std.ArrayList(TypeIndex) = .empty,
    stack: std.ArrayList(TypeIndex) = .empty,
    problem: *gsir.Problem,

    /// Without recursion, since a file can have a chain of named types of any
    /// length.
    fn compute(c: *Computation, root: TypeIndex) gsir.Error!void {
        try c.stack.append(c.arena, root);
        while (c.stack.items.len > 0) {
            const waiting = c.stack.items.len;
            const t = c.stack.items[waiting - 1];
            if (!c.done.isSet(@backingInt(t))) {
                switch (c.file.typ(t).*) {
                    .named => |named| try c.need(named.underlying),
                    .array => |array| try c.need(array.elem),
                    .@"struct" => |fields| for (fields) |field| try c.need(field.type),
                    else => {},
                }
                if (c.stack.items.len > waiting) continue;
                const layout = try c.layoutOf(t);
                if (layout.size >= max_size) return tooLarge(c.arena, t, "larger than the address space", c.problem);
                c.all[@backingInt(t)] = layout;
                c.done.set(@backingInt(t));
                try c.order.append(c.arena, t);
            }
            _ = c.stack.pop();
        }
    }

    /// `t` can only be computed after this type.
    fn need(c: *Computation, t: TypeIndex) Allocator.Error!void {
        if (!c.done.isSet(@backingInt(t))) try c.stack.append(c.arena, t);
    }

    fn layoutOf(c: *Computation, t: TypeIndex) gsir.Error!Layout {
        return switch (c.file.typ(t).*) {
            .predeclared => switch (t) {
                .none => .{},
                .bool, .int8, .uint8 => scalar(1),
                .int16, .uint16 => scalar(2),
                .int32, .uint32 => scalar(4),
                .int, .int64, .uint, .uint64, .uintptr => scalar(8),
                .float32 => .{ .size = 4, .alignment = 4, .equality = .value },
                .float64 => .{ .size = 8, .alignment = 8, .equality = .value },
                .complex64 => .{ .size = 8, .alignment = 4, .equality = .value },
                .complex128 => .{ .size = 16, .alignment = 8, .equality = .value },
                .string => reference(2, .value),
                .unsafe_pointer => reference(1, .bytes),
                _ => unreachable,
            },
            .pointer => |elem| if (c.all[@backingInt(elem)].not_in_heap) scalar(8) else reference(1, .bytes),
            .chan => reference(1, .bytes),
            .map, .func => reference(1, .never),
            .slice => |elem| slice: {
                var result = reference(3, .never);
                if (c.all[@backingInt(elem)].not_in_heap) result.pointer_bytes = 0;
                break :slice result;
            },
            .interface => .{ .size = 2 * word, .alignment = word, .pointer_bytes = 2 * word, .equality = .value },
            .array => |array| c.arrayLayout(t, array),
            .@"struct" => |fields| c.structLayout(t, fields),
            .named => |named| named: {
                var result = c.all[@backingInt(named.underlying)];
                if (c.isNotInHeap(named)) result.not_in_heap = true;
                break :named result;
            },
            // An address in the stack, which is not a reference.
            .defer_stack => scalar(abi.word),
            .tuple, .range_iterator => .{},
        };
    }

    fn scalar(size: u8) Layout {
        return .{ .size = size, .alignment = size };
    }

    /// A value of so many words, the first of which is a reference.
    fn reference(words: u8, equality: Layout.Equality) Layout {
        return .{ .size = words * word, .alignment = word, .pointer_bytes = word, .equality = equality };
    }

    fn arrayLayout(c: *Computation, t: TypeIndex, array: gsir.Type.Array) gsir.Error!Layout {
        const elem = c.all[@backingInt(array.elem)];
        const size = std.math.mul(u64, elem.size, array.len) catch
            return tooLarge(c.arena, t, "larger than the address space", c.problem);
        const has_pointers = elem.pointer_bytes > 0 and array.len > 0;
        return .{
            .size = size,
            .alignment = elem.alignment,
            .pointer_bytes = if (has_pointers) size - elem.size + elem.pointer_bytes else 0,
            .equality = if (array.len == 0 and elem.equality == .value) .bytes else elem.equality,
            .not_in_heap = elem.not_in_heap,
        };
    }

    fn structLayout(c: *Computation, t: TypeIndex, fields: []const gsir.Type.Field) gsir.Error!Layout {
        const offsets = try c.arena.alloc(u64, fields.len);
        var result: Layout = .{ .offsets = offsets };
        var used: u64 = 0;
        for (fields, offsets) |field, *offset| {
            const f = c.all[@backingInt(field.type)];
            offset.* = std.mem.alignForward(u64, result.size, f.alignment);
            // Below twice `max_size`, so it cannot overflow.
            result.size = offset.* + f.size;
            if (result.size >= max_size) return tooLarge(c.arena, t, "larger than the address space", c.problem);
            used += f.size;
            result.alignment = @max(result.alignment, f.alignment);
            if (f.pointer_bytes > 0) result.pointer_bytes = offset.* + f.pointer_bytes;
            if (f.not_in_heap) result.not_in_heap = true;
            if (f.equality == .never) result.equality = .never;
            const all_bytes = f.equality == .bytes and !std.mem.eql(u8, c.file.string(field.name), "_");
            if (!all_bytes and result.equality == .bytes) result.equality = .value;
        }
        // So that the address of the last field is not that of the next object.
        if (result.size > 0 and c.all[@backingInt(fields[fields.len - 1].type)].size == 0) result.size += 1;
        result.size = std.mem.alignForward(u64, result.size, result.alignment);
        if (result.size != used and result.equality == .bytes) result.equality = .value;
        return result;
    }

    /// Go's runtime puts a field of this type into the others.
    fn isNotInHeap(c: *Computation, named: gsir.Type.Named) bool {
        if (named.package == .none) return false;
        const package = c.file.packages[@backingInt(named.package) - 1];
        return std.mem.eql(u8, c.file.string(package.path), "internal/runtime/sys") and
            std.mem.eql(u8, c.file.string(named.name), "nih");
    }
};

// src/codegen/llvm/descriptor_test.zig compares many types with stock Go.

const testing = std.testing;

fn testType(i: u32) TypeIndex {
    return @fromBackingInt(TypeIndex.first + i);
}

/// A file with these types after the predeclared ones.
fn testFile(arena: Allocator, types: []const gsir.Type) !File {
    return .{
        .strings = &.{ "", "internal/runtime/sys", "nih", "T" },
        .packages = &.{.{ .path = @fromBackingInt(1), .name = @fromBackingInt(1), .direct = false }},
        .types = try std.mem.concat(arena, gsir.Type, &.{ &@as([TypeIndex.first]gsir.Type, @splat(.predeclared)), types }),
    };
}

fn testNamed(name: u32, underlying: TypeIndex) gsir.Type {
    return .{ .named = .{
        .package = @fromBackingInt(1),
        .name = @fromBackingInt(name),
        .local = 0,
        .args = &.{},
        .underlying = underlying,
        .pos = .{},
    } };
}

test "types that are too large" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const field: gsir.Type.Field = .{ .name = .empty, .package = .none, .type = testType(0), .embedded = false, .tag = .empty };
    const Case = struct { len: u64, elem: TypeIndex = .uint8, wrap: gsir.Type = .{ .pointer = .int }, ok: bool = false };
    for ([_]Case{
        .{ .len = (1 << 50) - 1, .ok = true },
        .{ .len = 1 << 50 },
        // The size does not fit into 64 bits.
        .{ .len = 1 << 61, .elem = .int },
        .{ .len = 1 << 49, .wrap = .{ .@"struct" = &.{field} }, .ok = true },
        .{ .len = 1 << 49, .wrap = .{ .@"struct" = &.{ field, field } } },
        .{ .len = 1 << 49, .wrap = .{ .array = .{ .len = 2, .elem = testType(0) } } },
    }) |case| {
        const file = try testFile(arena, &.{ .{ .array = .{ .len = case.len, .elem = case.elem } }, case.wrap });
        var problem: gsir.Problem = .{};
        if (Layouts.init(arena, &file, &problem)) |_| {
            try testing.expect(case.ok);
        } else |err| {
            try testing.expectEqual(error.BadGsir, err);
            try testing.expect(!case.ok and std.mem.endsWith(u8, problem.text, "larger than the address space"));
        }
    }

    const file = try testFile(arena, &.{.{ .array = .{ .len = max_pointer_bytes / word + 1, .elem = .unsafe_pointer } }});
    var problem: gsir.Problem = .{};
    const layouts: Layouts = try .init(arena, &file, &problem);
    try testing.expectError(error.BadGsir, layouts.pointers(arena, testType(0), &problem));
    try testing.expect(std.mem.endsWith(u8, problem.text, "has too many references"));
}

test "pointers to memory outside of the heap are not references" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // type T struct { next *T; all []T; _ nih; name string }
    const field: gsir.Type.Field = .{ .name = .empty, .package = .none, .type = .string, .embedded = false, .tag = .empty };
    var fields: [4]gsir.Type.Field = @splat(field);
    for (fields[0..3], [_]u32{ 1, 2, 3 }) |*f, t| f.type = testType(t);
    const file = try testFile(arena, &.{
        testNamed(3, testType(5)),
        .{ .pointer = testType(0) },
        .{ .slice = testType(0) },
        testNamed(2, testType(4)),
        .{ .@"struct" = &.{} },
        .{ .@"struct" = &fields },
    });
    var problem: gsir.Problem = .{};
    const layouts: Layouts = try .init(arena, &file, &problem);
    try testing.expectEqual(48, layouts.of(testType(0)).size);
    try testing.expectEqualSlices(u8, &.{0b010000}, try layouts.pointers(arena, testType(0), &problem));
}

test "the groups of a map" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try testFile(arena, &.{
        // The key has a gap behind it.
        .{ .map = .{ .key = .uint8, .elem = .string } },
        .{ .map = .{ .key = .string, .elem = .bool } },
        .{ .array = .{ .len = 1 << 48, .elem = .uint8 } },
        .{ .map = .{ .key = .int, .elem = testType(2) } },
    });
    var problem: gsir.Problem = .{};
    const layouts: Layouts = try .init(arena, &file, &problem);

    const first = try layouts.mapGroup(arena, testType(0), &problem);
    try testing.expectEqual(24, first.entry_size);
    try testing.expectEqual(8, first.elem_offset);
    try testing.expectEqual(8 + 8 * 24, first.layout.size);
    try testing.expectEqual(8 + 7 * 24 + 16, first.layout.pointer_bytes);
    // The word, and then each time the key, the address and the length.
    try testing.expectEqualSlices(u8, &.{ 0b00100100, 0b01001001, 0b10010010 }, try layouts.mapGroupPointers(arena, testType(0), first, &problem));

    const second = try layouts.mapGroup(arena, testType(1), &problem);
    try testing.expectEqual(24, second.entry_size);
    try testing.expectEqual(16, second.elem_offset);
    try testing.expectEqual(8 + 7 * 24 + 8, second.layout.pointer_bytes);

    try testing.expectError(error.BadGsir, layouts.mapGroup(arena, testType(3), &problem));
    try testing.expect(std.mem.endsWith(u8, problem.text, "has entries larger than the address space"));
}
