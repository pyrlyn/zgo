//! Does at compile time what it can of a function that runs once, when the
//! program starts, such as the one that initializes a package. The results are
//! in static data then.
//!
//! The objects are the module's data, and what the function makes with `stack`
//! and `alloc`, which becomes data. The contents of an object are known until
//! something that stays in the function could use it: it is closed then, and
//! all later operations on it stay too. Everything before happens at compile
//! time, so what stays finds an object as it would be without this pass.

const std = @import("std");
const mir = @import("mir.zig");
const graph = @import("../graph.zig");
const Allocator = std.mem.Allocator;
const Part = mir.Data.Part;
const Value = mir.Value;

/// What an `alloc` makes, by the symbol of the descriptor that it names.
pub const Types = std.StringHashMapUnmanaged(struct { layout: mir.Module.Layout, type: ?mir.Type });

/// New data, which a counted object of this type would be without this pass.
pub const Made = struct { name: []const u8, type: mir.Type };

/// Returns the new data that can have references when the function is done.
pub fn evaluate(gpa: Allocator, module: *mir.Module, function: mir.FunctionIndex, types: *const Types) Allocator.Error![]const Made {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    // The objects that have to stay as they are, by the value with the address
    // or by the name of the data.
    var kept: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var names = kept.keyIterator();
        while (names.next()) |name| gpa.free(name.*);
        kept.deinit(gpa);
    }
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const f = module.functionAt(function);
        var e: Evaluator = .{
            .arena = arena_state.allocator(),
            .module = module,
            .f = f,
            .types = types,
            .kept = &kept,
            .values = try arena_state.allocator().alloc(?Known, f.values.items.len),
        };
        @memset(e.values, null);
        try e.run();
        if (e.again.count() == 0) return e.finish();
        for (e.again.keys()) |again| {
            const name = try gpa.dupe(u8, again);
            errdefer gpa.free(name);
            try kept.putNoClobber(gpa, name, {});
        }
    }
}

/// The contents of a value, like those of memory with it.
const Known = struct {
    parts: []const Part = &.{},
    /// Of the operation that gives the value.
    block: u32,
    instruction: u32,
    /// Of a `load`.
    from: ?struct { object: u32, version: u32 } = null,
    /// Whether something that stays uses the value.
    needed: bool = false,
};

const Object = struct {
    name: []const u8,
    layout: mir.Module.Layout,
    /// Null if no `alloc` made it, or if it has no references. What is in memory from `stack`
    /// is released by the function itself.
    type: ?mir.Type = null,
    parts: std.ArrayList(Part) = .empty,
    /// Null for one that was data before.
    address: ?Value = null,
    /// How many times something has changed it.
    version: u32 = 0,
    closed: bool = false,
    /// Whether the program can find it.
    used: bool = false,
};

const Evaluator = struct {
    arena: Allocator,
    module: *mir.Module,
    f: *mir.Function,
    types: *const Types,
    kept: *const std.StringHashMapUnmanaged(void),
    /// By the number of the value. Null for those that only the run gives.
    values: []?Known,
    /// The module's data come first, in the same order.
    objects: std.ArrayList(Object) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    /// The changes of memory that the data have now, by block and instruction.
    done: std.AutoHashMapUnmanaged([2]u32, void) = .empty,
    /// Whether a function was called that can use all data.
    called: bool = false,
    /// The objects that have to be in `kept`. If there are some, nothing else
    /// here has a meaning.
    again: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn run(e: *Evaluator) Allocator.Error!void {
        for (e.module.data.items) |data| {
            _ = try e.addObject(.{
                .name = data.name,
                .layout = .{ .size = data.size, .alignment = data.alignment },
                .parts = .fromOwnedSlice(try e.arena.dupe(Part, data.parts)),
                .used = true,
            });
        }
        const g: graph.Graph = try .init(e.arena, try e.f.successors(e.arena));
        const loops: graph.Loops = try .init(e.arena, g);
        var ends: std.ArrayList(u32) = .empty;
        for (g.order) |block| if (e.f.blocks.items[block].terminator().op == .ret) try ends.append(e.arena, block);
        for (g.order) |block| {
            const once = loops.of[block] == null and for (ends.items) |end| {
                if (!g.dominates(block, end)) break false;
            } else true;
            for (e.f.blocks.items[block].instructions.items, 0..) |*in, i| {
                if (once and try e.evaluated(in, block, @intCast(i))) continue;
                try e.stays(in);
            }
        }
    }

    fn addObject(e: *Evaluator, object: Object) Allocator.Error!u32 {
        const i: u32 = @intCast(e.objects.items.len);
        try e.objects.append(e.arena, object);
        try e.by_name.put(e.arena, object.name, i);
        e.objects.items[i].closed = e.kept.contains(object.name);
        return i;
    }

    /// Whether the operation has no need to stay.
    fn evaluated(e: *Evaluator, in: *const mir.Instruction, block: u32, instruction: u32) Allocator.Error!bool {
        var known: Known = .{ .block = block, .instruction = instruction };
        switch (in.op) {
            .int => |o| known.parts = try e.number(e.f.typeOf(in.results[0]).type, o.value),
            .float => |o| {
                const bits: i64 = @bitCast(@backingInt(o.bits));
                known.parts = if (e.f.typeOf(in.results[0]).type == .f32) try e.number(.i32, @as(i32, @truncate(bits))) else try e.number(.i64, bits);
            },
            .zero => {},
            .address => |o| known.parts = try e.one(.{ .address = .{ .symbol = o.symbol } }),
            .bytes => |o| known.parts = try e.one(.{ .bytes = o.content }),
            .function => |o| known.parts = try e.one(.{ .function = o.function }),
            .offset => |o| {
                const base = e.addressOf(o.base) orelse return false;
                const bytes = e.integerOf(o.bytes) orelse return false;
                const offset = std.math.cast(u64, @as(i128, base.offset) + bytes) orelse return false;
                known.parts = try e.one(.{ .address = .{ .symbol = base.symbol, .offset = offset } });
            },
            .make => |o| {
                const t = e.f.typeOf(in.results[0]).type;
                var parts: std.ArrayList(Part) = .empty;
                var places = e.module.places(t);
                for (o.parts) |part| {
                    const place = places.next().?;
                    const content = e.values[@backingInt(part)] orelse return false;
                    try appendAt(e.arena, &parts, content.parts, place.offset);
                }
                known.parts = parts.items;
            },
            .extract => |o| {
                const aggregate = e.values[@backingInt(o.aggregate)] orelse return false;
                var places = e.module.places(e.f.typeOf(o.aggregate).type);
                for (0..o.index) |_| _ = places.next();
                const place = places.next().?;
                known.parts = try e.cut(aggregate.parts, place.offset, place.layout.size) orelse return false;
            },
            .stack => |o| return e.makeObject(in.results[0], e.module.layoutOf(o.type), null, known),
            .alloc => |o| {
                const count = e.integerOf(o.count) orelse return false;
                if (count != 1) return false;
                const made = e.types.get(o.descriptor.name) orelse return false;
                return e.makeObject(in.results[0], made.layout, made.type, known);
            },
            .load => |o| {
                const size = e.module.layoutOf(e.f.typeOf(in.results[0]).type).size;
                known.parts = try e.read(o.address, size) orelse return false;
                const i = e.openObject(e.addressOf(o.address).?).?;
                known.from = .{ .object = i, .version = e.objects.items[i].version };
            },
            // Nothing of what is known is counted.
            inline .store, .ref_store => |o| {
                const value = e.values[@backingInt(o.value)] orelse return false;
                const size = e.module.layoutOf(e.f.typeOf(o.value).type).size;
                if (!try e.write(o.address, size, value.parts)) return false;
                try e.done.put(e.arena, .{ block, instruction }, {});
                return true;
            },
            .move => |o| {
                const size = std.math.cast(u64, e.integerOf(o.bytes) orelse return false) orelse return false;
                const parts = try e.read(o.from, size) orelse return false;
                if (!try e.write(o.to, size, parts)) return false;
                try e.done.put(e.arena, .{ block, instruction }, {});
                return true;
            },
            .clear => |o| {
                const size = std.math.cast(u64, e.integerOf(o.bytes) orelse return false) orelse return false;
                if (!try e.write(o.address, size, &.{})) return false;
                try e.done.put(e.arena, .{ block, instruction }, {});
                return true;
            },
            else => return false,
        }
        e.values[@backingInt(in.results[0])] = known;
        return true;
    }

    fn one(e: *Evaluator, content: mir.Data.Content) Allocator.Error![]const Part {
        return e.arena.dupe(Part, &.{.{ .offset = 0, .value = content }});
    }

    fn number(e: *Evaluator, t: mir.Type, value: i64) Allocator.Error![]const Part {
        if (value == 0) return &.{};
        // A bool has a byte in memory.
        return if (t == .i1) e.one(.{ .int = .{ .type = .i8, .value = 1 } }) else e.one(.{ .int = .{ .type = t, .value = value } });
    }

    fn appendAt(arena: Allocator, parts: *std.ArrayList(Part), more: []const Part, offset: u64) Allocator.Error!void {
        for (more) |part| try parts.append(arena, .{ .offset = offset + part.offset, .value = part.value });
    }

    /// What is in the memory, if that is known.
    fn read(e: *Evaluator, value: Value, size: u64) Allocator.Error!?[]const Part {
        const address = e.addressOf(value) orelse return null;
        const from = &e.objects.items[e.openObject(address) orelse return null];
        // A function could have given it another value.
        if (e.called and from.address == null and from.version == 0) return null;
        if (!inside(from.layout, address.offset, size)) return null;
        return e.cut(from.parts.items, address.offset, size);
    }

    /// Changes an object, or does nothing and returns false.
    fn write(e: *Evaluator, value: Value, size: u64, parts: []const Part) Allocator.Error!bool {
        const address = e.addressOf(value) orelse return false;
        const to = &e.objects.items[e.openObject(address) orelse return false];
        if (!inside(to.layout, address.offset, size)) return false;
        const start, const end = range(to.parts.items, address.offset, size) orelse return false;
        const moved = try e.arena.dupe(Part, parts);
        for (moved) |*part| part.offset += address.offset;
        try to.parts.replaceRange(e.arena, start, end - start, moved);
        to.version += 1;
        return true;
    }

    fn inside(l: mir.Module.Layout, offset: u64, size: u64) bool {
        return offset <= l.size and size <= l.size - offset;
    }

    /// The indices of the parts there. Null if one is there only partly, which
    /// takes a conversion of pointers.
    fn range(parts: []const Part, offset: u64, size: u64) ?[2]usize {
        const start = std.sort.partitionPoint(Part, parts, offset, endsBefore);
        const end = start + std.sort.partitionPoint(Part, parts[start..], offset + size, startsBefore);
        if (start < end and (parts[start].offset < offset or parts[end - 1].end() > offset + size)) return null;
        return .{ start, end };
    }

    fn endsBefore(offset: u64, part: Part) bool {
        return part.end() <= offset;
    }

    fn startsBefore(offset: u64, part: Part) bool {
        return part.offset < offset;
    }

    fn cut(e: *Evaluator, parts: []const Part, offset: u64, size: u64) Allocator.Error!?[]const Part {
        const start, const end = range(parts, offset, size) orelse return null;
        const result = try e.arena.dupe(Part, parts[start..end]);
        for (result) |*part| part.offset -= offset;
        return result;
    }

    fn addressOf(e: *const Evaluator, value: Value) ?mir.Data.Content.Address {
        const known = e.values[@backingInt(value)] orelse return null;
        if (known.parts.len != 1 or known.parts[0].value != .address) return null;
        return known.parts[0].value.address;
    }

    /// An `i64`.
    fn integerOf(e: *const Evaluator, value: Value) ?i64 {
        const known = e.values[@backingInt(value)] orelse return null;
        if (known.parts.len == 0) return 0;
        // A conversion of pointers can give one from other parts.
        if (known.parts[0].value != .int or known.parts[0].value.int.type != .i64) return null;
        return known.parts[0].value.int.value;
    }

    fn openObject(e: *const Evaluator, address: mir.Data.Content.Address) ?u32 {
        const i = e.by_name.get(address.symbol.name) orelse return null;
        return if (e.objects.items[i].closed) null else i;
    }

    /// Makes an object to which `value` points.
    fn makeObject(e: *Evaluator, value: Value, l: mir.Module.Layout, t: ?mir.Type, known: Known) Allocator.Error!bool {
        // All objects without a size can have one address.
        if (l.size == 0) return false;
        // No path of a package and no name in the language has a `$`.
        const name = try std.fmt.allocPrint(e.arena, "{s}$static{d}", .{ e.f.name, @backingInt(value) });
        if (e.kept.contains(name)) return false;
        _ = try e.addObject(.{ .name = name, .layout = l, .type = if (t != null and e.module.hasReferences(t.?)) t else null, .address = value });
        var result = known;
        result.parts = try e.one(.{ .address = .{ .symbol = .{ .name = name } } });
        e.values[@backingInt(value)] = result;
        return true;
    }

    /// The run of the program does the operation.
    fn stays(e: *Evaluator, in: *const mir.Instruction) Allocator.Error!void {
        var uses: std.ArrayList(Value) = .empty;
        try in.op.uses(e.arena, &uses);
        for (uses.items) |value| try e.need(value);
        const calls = switch (in.op) {
            // A function of the runtime knows only what it gets.
            inline .call, .invoke => |o| !e.module.functionAt(o.function).signature.c_abi,
            .call_indirect, .invoke_indirect => true,
            else => false,
        };
        if (!calls) return;
        e.called = true;
        // Data that nothing has changed so far gets its value from an operation
        // on which nothing before depends.
        for (e.objects.items[0..e.module.data.items.len], 0..) |o, i| if (o.version > 0) try e.close(@intCast(i));
    }

    /// Something that stays uses the value, and with it all it leads to.
    fn need(e: *Evaluator, value: Value) Allocator.Error!void {
        var values: std.ArrayList(Value) = .empty;
        try values.append(e.arena, value);
        while (values.pop()) |v| {
            const known = if (e.values[@backingInt(v)]) |*known| known else continue;
            for (known.parts) |part| try e.closeTarget(part);
            if (known.needed) continue;
            known.needed = true;
            if (known.from) |from| {
                // The operation would find the last contents.
                const o = &e.objects.items[from.object];
                if (o.version != from.version) try e.again.put(e.arena, o.name, {});
            }
            try e.f.blocks.items[known.block].instructions.items[known.instruction].op.uses(e.arena, &values);
        }
    }

    /// Closes the object, and those that a program can find from there.
    fn close(e: *Evaluator, first: u32) Allocator.Error!void {
        var found: std.ArrayList(u32) = .empty;
        try found.append(e.arena, first);
        while (found.pop()) |i| {
            const o = &e.objects.items[i];
            if (o.closed) continue;
            o.closed = true;
            for (o.parts.items) |part| if (e.target(part)) |next| try found.append(e.arena, next);
        }
    }

    fn closeTarget(e: *Evaluator, part: Part) Allocator.Error!void {
        if (e.target(part)) |i| try e.close(i);
    }

    /// The object to which the part points.
    fn target(e: *const Evaluator, part: Part) ?u32 {
        return if (part.value == .address) e.by_name.get(part.value.address.symbol.name) else null;
    }

    /// Changes the module.
    fn finish(e: *Evaluator) Allocator.Error![]const Made {
        const arena = e.module.arena;
        var made: std.ArrayList(Made) = .empty;
        // Those that data or operations name are there for the program.
        var found: std.ArrayList(u32) = .empty;
        for (e.objects.items, 0..) |*o, i| {
            if (o.address) |address| o.used = e.values[@backingInt(address)].?.needed;
            if (o.used) try found.append(e.arena, @intCast(i));
        }
        while (found.pop()) |i| for (e.objects.items[i].parts.items) |part| {
            const next = e.target(part) orelse continue;
            if (e.objects.items[next].used) continue;
            e.objects.items[next].used = true;
            try found.append(e.arena, next);
        };

        for (e.objects.items, 0..) |o, i| {
            if (!o.used) continue;
            const parts = try arena.dupe(Part, o.parts.items);
            for (parts) |*part| if (part.value == .address) {
                const name = &part.value.address.symbol.name;
                name.* = try arena.dupe(u8, name.*);
            };
            if (i < e.module.data.items.len) {
                e.module.data.items[i].parts = parts;
                continue;
            }
            const name = try arena.dupe(u8, o.name);
            if (o.type) |t| try made.append(arena, .{ .name = name, .type = t });
            try e.module.data.append(arena, .{
                .name = name,
                .size = o.layout.size,
                .alignment = o.layout.alignment,
                .parts = parts,
            });
        }

        for (e.f.blocks.items, 0..) |*block, b| {
            var count: usize = 0;
            for (block.instructions.items, 0..) |in, i| {
                if (e.done.contains(.{ @intCast(b), @intCast(i) })) continue;
                var left = in;
                if (in.results.len == 1) if (e.values[@backingInt(in.results[0])]) |known| {
                    if (!known.needed) continue;
                    if (in.op == .stack or in.op == .alloc) {
                        const name = known.parts[0].value.address.symbol.name;
                        left.op = .{ .address = .{ .symbol = .{ .name = try arena.dupe(u8, name) } } };
                        e.f.values.items[@backingInt(in.results[0])].kind = .unmanaged;
                    }
                };
                block.instructions.items[count] = left;
                count += 1;
            }
            block.instructions.shrinkRetainingCapacity(count);
        }
        return made.items;
    }
};
