//! Who keeps the objects alive to which values refer. `insert` places the
//! counts, and the verifier uses the rest too. docs/mir.md#Counting describes it.

const std = @import("std");
const mir = @import("mir.zig");
const borrow = @import("borrow.zig");
const Graph = @import("../graph.zig").Graph;
const Liveness = @import("liveness.zig").Liveness;
const Allocator = std.mem.Allocator;
const BitSet = std.DynamicBitSetUnmanaged;
const Module = mir.Module;
const Function = mir.Function;
const Instruction = mir.Instruction;
const Value = mir.Value;
const Op = mir.Op;

/// For each value, by its number, others in order and each once.
pub const Table = []const []const Value;

/// What a value needs while something uses it: owned values, which are there
/// for themselves, and results of `load`, which are only good until something can
/// change the memory. So are borrowed parameters of blocks, which can come from a
/// `load`. Also an integer that becomes an address again needs what
/// the first address did.
pub fn origins(arena: Allocator, f: *const Function, graph: Graph) Allocator.Error!Table {
    const addresses = try findAddresses(arena, f);
    const result = try arena.alloc([]const Value, f.values.items.len);
    @memset(result, &.{});
    var uses: std.ArrayList(Value) = .empty;
    for (graph.order) |b| {
        const block = &f.blocks.items[b];
        for (block.params) |param| {
            const kind = f.typeOf(param).kind;
            if (kind == .owned or (kind == .borrowed and b != 0)) result[@backingInt(param)] = try arena.dupe(Value, &.{param});
        }
        for (block.instructions.items) |in| for (in.results) |value| {
            const i = @backingInt(value);
            result[i] = switch (f.typeOf(value).kind) {
                .unmanaged => continue,
                .none => if (!addresses.isSet(i)) continue else &.{},
                .owned => try arena.dupe(Value, &.{value}),
                .borrowed => if (in.op == .load) try arena.dupe(Value, &.{value}) else &.{},
            };
            if (result[i].len > 0) continue;
            uses.clearRetainingCapacity();
            try in.op.uses(arena, &uses);
            for (uses.items) |use| result[i] = try merge(Value, arena, result[i], result[@backingInt(use)]);
        };
    }
    return result;
}

/// The integers that are computed from addresses and become addresses again, or
/// are for a call, such as one of the system. `unsafe.Pointer` allows both. The
/// result of a call is an address again as well, like `reflect.Value.Pointer`.
fn findAddresses(arena: Allocator, f: *const Function) Allocator.Error!BitSet {
    var found: BitSet = try .initEmpty(arena, f.values.items.len);
    const definitions = try arena.alloc(?*const Op, f.values.items.len);
    @memset(definitions, null);
    var again: std.ArrayList(Value) = .empty;
    var arguments: std.ArrayList(Value) = .empty;
    for (f.blocks.items) |block| for (block.instructions.items) |*in| {
        for (in.results) |value| definitions[@backingInt(value)] = &in.op;
        switch (in.op) {
            .inttoptr => |o| try again.append(arena, o.a),
            inline .call, .call_indirect, .invoke, .invoke_indirect => |o| try arguments.appendSlice(arena, o.args),
            else => {},
        }
    };
    for ([_]*std.ArrayList(Value){ &again, &arguments }) |stack| while (stack.pop()) |value| {
        const i = @backingInt(value);
        if (found.isSet(i) or f.typeOf(value).kind != .none) continue;
        const op = definitions[i] orelse continue;
        switch (op.*) {
            .ptrtoint => {},
            .call, .call_indirect => if (stack != &again) continue,
            .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .lshr, .select => try op.uses(arena, stack),
            else => continue,
        }
        found.set(i);
    };
    return found;
}

/// Both are in order, and so is the result.
pub fn merge(comptime T: type, arena: Allocator, a: []const T, b: []const T) Allocator.Error![]const T {
    if (b.len == 0) return a;
    if (a.len == 0 or std.mem.eql(T, a, b)) return b;
    var all: std.ArrayList(T) = try .initCapacity(arena, a.len + b.len);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        const is_first = j == b.len or (i < a.len and numberOf(a[i]) <= numberOf(b[j]));
        const value = if (is_first) a[i] else b[j];
        if (is_first) i += 1 else j += 1;
        if (all.getLastOrNull() != value) all.appendAssumeCapacity(value);
    }
    return all.items;
}

fn numberOf(x: anytype) u32 {
    return if (@TypeOf(x) == u32) x else @backingInt(x);
}

/// The owned values that a value needs. A `load` needs those that keep the
/// memory alive, unless it is in `promoted`, whose values own theirs. A borrowed
/// parameter of a block needs what the values need that it can have.
pub fn owners(arena: Allocator, f: *const Function, graph: Graph, from: Table, promoted: BitSet) Allocator.Error!Table {
    const result = try arena.alloc([]const Value, from.len);
    @memset(result, &.{});
    // By the number of the `load` or parameter.
    const memory = try arena.alloc([]const Value, from.len);
    @memset(memory, &.{});
    var edges: std.ArrayList(mir.Edge) = .empty;
    // Until nothing new comes from behind in a loop.
    var changed = true;
    while (changed) {
        changed = false;
        for (graph.order) |b| {
            const block = &f.blocks.items[b];
            for (block.params) |param| result[@backingInt(param)] = try ownersOf(arena, f, from, promoted, memory, param);
            for (block.instructions.items) |in| {
                if (in.op == .load) memory[@backingInt(in.results[0])] = result[@backingInt(in.op.load.address)];
                for (in.results) |value| result[@backingInt(value)] = try ownersOf(arena, f, from, promoted, memory, value);
            }
            edges.clearRetainingCapacity();
            try block.terminator().op.edges(arena, &edges);
            for (edges.items) |edge| {
                const params = f.blocks.items[@backingInt(edge.block)].params;
                for (edge.args, params[params.len - edge.args.len ..]) |arg, param| {
                    if (f.typeOf(param).kind != .borrowed) continue;
                    const known = &memory[@backingInt(param)];
                    const all = try merge(Value, arena, known.*, result[@backingInt(arg)]);
                    if (all.len == known.len) continue;
                    known.* = all;
                    changed = true;
                }
            }
        }
    }
    return result;
}

fn ownersOf(arena: Allocator, f: *const Function, from: Table, promoted: BitSet, memory: Table, value: Value) Allocator.Error![]const Value {
    var all: []const Value = &.{};
    for (from[@backingInt(value)]) |*origin| {
        const i = @backingInt(origin.*);
        const is_owned = f.typeOf(origin.*).kind == .owned or promoted.isSet(i);
        all = try merge(Value, arena, all, if (is_owned) origin[0..1] else memory[i]);
    }
    return all;
}

/// Whether the operation can release what is in memory, so that no result of a
/// `load` is good behind it. The first `ref_store` to a place of a new object does not.
fn canRelease(m: *const Module, op: Op) bool {
    return switch (op) {
        .ref_store, .ref_swap, .keep, .yield => true,
        else => if (signatureOf(m, op)) |signature| !signature.preserves else false,
    };
}

pub fn signatureOf(m: *const Module, op: Op) ?mir.Signature {
    return switch (op) {
        .call => |o| m.functionAt(o.function).signature,
        .invoke => |o| m.functionAt(o.function).signature,
        .call_indirect => |o| o.signature,
        .invoke_indirect => |o| o.signature,
        else => null,
    };
}

/// What defines each value. Null for parameters.
pub fn definitionsOf(arena: Allocator, f: *const Function) Allocator.Error![]const ?*const Op {
    const result = try arena.alloc(?*const Op, f.values.items.len);
    @memset(result, null);
    for (f.blocks.items) |block| for (block.instructions.items) |*in| {
        for (in.results) |value| result[@backingInt(value)] = &in.op;
    };
    return result;
}

/// Whether both values have one reference each, and those are to the same object,
/// as in a slice of an object and one of its part.
pub fn haveSameObject(m: *const Module, f: *const Function, definitions: []const ?*const Op, value: Value, owned: Value) bool {
    var v = value;
    while (true) {
        if (!hasOneReference(m, f.typeOf(v).type)) return false;
        if (v == owned) return true;
        const op = definitions[@backingInt(v)] orelse return false;
        v = switch (op.*) {
            .offset => |o| o.base,
            .extract => |o| o.aggregate,
            .make => |o| for (o.parts) |part| {
                if (m.hasReferences(f.typeOf(part).type)) break part;
            } else return false,
            else => return false,
        };
    }
}

fn hasOneReference(m: *const Module, t: mir.Type) bool {
    if (t == .ref) return true;
    var found = false;
    switch (m.aggregateOf(t) orelse return false) {
        .@"struct" => |parts| for (parts) |part| if (m.hasReferences(part)) {
            if (found or !hasOneReference(m, part)) return false;
            found = true;
        },
        .array => |array| return array.len == 1 and hasOneReference(m, array.elem),
    }
    return found;
}

/// For each operand, without the ones for other blocks, whether the operation
/// consumes it.
pub fn consumed(arena: Allocator, m: *const Module, f: *const Function, in: *const Instruction, operands: []const Value) Allocator.Error![]const bool {
    const result = try arena.alloc(bool, operands.len);
    switch (in.op) {
        .make, .insert => @memset(result, f.typeOf(in.results[0]).kind == .owned),
        .unpack => @memset(result, for (in.results) |value| {
            if (f.typeOf(value).kind == .owned) break true;
        } else false),
        .release => @memset(result, true),
        .transfer => result[0..2].* = .{ false, true },
        .ref_store, .put => result[0..2].* = .{ true, false },
        .ret => for (result, f.signature.results) |*r, typed| {
            r.* = typed.kind == .owned;
        },
        else => {
            @memset(result, false);
            const signature = signatureOf(m, in.op) orelse return result;
            // The address of the code can come first.
            for (result[result.len - signature.params.len ..], signature.params) |*r, typed| r.* = typed.kind == .owned;
        },
    }
    return result;
}

/// The blocks from which every way ends the program. Nothing has to be released
/// there.
pub fn findDoomed(arena: Allocator, f: *const Function, graph: Graph) Allocator.Error![]const bool {
    const doomed = try arena.alloc(bool, f.blocks.items.len);
    @memset(doomed, false);
    // How many ways out of a block are not known to be.
    const others = try arena.alloc(usize, doomed.len);
    var edges: std.ArrayList(mir.Edge) = .empty;
    var stack: std.ArrayList(u32) = .empty;
    for (f.blocks.items, others, 0..) |block, *count, i| {
        const op = block.terminator().op;
        edges.clearRetainingCapacity();
        try op.edges(arena, &edges);
        count.* = edges.items.len;
        if (op == .@"unreachable") try stack.append(arena, @intCast(i));
    }
    while (stack.pop()) |i| {
        doomed[i] = true;
        for (graph.predecessors[i]) |from| {
            others[from] -= 1;
            if (others[from] == 0) try stack.append(arena, from);
        }
    }
    return doomed;
}

/// The results of `load` and borrowed parameters of blocks that something uses when
/// the memory can have changed.
pub fn findExpired(arena: Allocator, m: *const Module, f: *const Function, graph: Graph, from: Table) Allocator.Error!BitSet {
    const count = f.values.items.len;
    var result: BitSet = try .initEmpty(arena, count);
    var loads: BitSet = try .initEmpty(arena, count);
    for (f.blocks.items, 0..) |block, b| {
        if (b > 0) for (block.params) |param| if (f.typeOf(param).kind == .borrowed) loads.set(@backingInt(param));
        for (block.instructions.items) |in| {
            if (in.op == .load and f.typeOf(in.results[0]).kind == .borrowed) loads.set(@backingInt(in.results[0]));
        }
    }
    if (loads.findFirstSet() == null) return result;
    const live: Liveness = try .init(arena, f, graph, from);
    var used: BitSet = try .initEmpty(arena, count);
    var uses: std.ArrayList(Value) = .empty;
    const first_stores = try borrow.findFirstStores(arena, m, f, graph);
    for (f.blocks.items, live.out, first_stores) |block, out, first| {
        used.unsetAll();
        for (out.items) |value| used.set(@backingInt(value));
        var i = block.instructions.items.len;
        while (i > 0) {
            i -= 1;
            const in = &block.instructions.items[i];
            const releases = canRelease(m, in.op) and !(first.bit_length > 0 and first.isSet(i));
            // What a block gets from a call is used behind the call.
            var edges: std.ArrayList(mir.Edge) = .empty;
            try in.op.edges(arena, &edges);
            for (edges.items) |edge| for (edge.args) |value| {
                for (from[@backingInt(value)]) |origin| used.set(@backingInt(origin));
            };
            if (releases) result.setUnion(used);
            for (in.results) |value| used.unset(@backingInt(value));
            uses.clearRetainingCapacity();
            try in.op.uses(arena, &uses);
            for (uses.items) |use| for (from[@backingInt(use)]) |origin| {
                used.set(@backingInt(origin));
                // A function needs it until it returns.
                if (releases and signatureOf(m, in.op) != null) result.set(@backingInt(origin));
            };
        }
    }
    result.setIntersection(loads);
    return result;
}

/// Places the counts in a module without any, in which borrowed values can be
/// consumed and owned ones can be forgotten.
pub fn insert(gpa: Allocator, m: *Module) Allocator.Error!void {
    std.debug.assert(!m.counted);
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (m.functions.items) |*f| {
        if (f.blocks.items.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        try insertIn(scratch.allocator(), m, f);
    }
    m.counted = true;
}

/// The same for one function.
pub fn insertIn(arena: Allocator, m: *Module, f: *Function) Allocator.Error!void {
    const graph: Graph = try .init(arena, try f.successors(arena));
    try borrow.settle(arena, m, f, graph);
    const from = try origins(arena, f, graph);
    const promoted = try findExpired(arena, m, f, graph, from);
    const all = try owners(arena, f, graph, from, promoted);
    var inserter: Inserter = .{
        .arena = arena,
        .m = m,
        .f = f,
        .graph = graph,
        .owners = all,
        .live = try .init(arena, f, graph, all),
        .promoted = promoted,
        .definitions = try definitionsOf(arena, f),
        .doomed = try findDoomed(arena, f, graph),
        .starts = try arena.alloc([]const Instruction, f.blocks.items.len),
        .marked = try .initEmpty(arena, f.values.items.len),
    };
    try inserter.run();
}

const Inserter = struct {
    arena: Allocator,
    m: *Module,
    f: *Function,
    graph: Graph,
    owners: Table,
    /// Of the owned values.
    live: Liveness,
    promoted: BitSet,
    definitions: []const ?*const Op,
    doomed: []const bool,
    /// The new operations of the block.
    list: std.ArrayList(Instruction) = .empty,
    /// What to do first in a block, because it is for the only way there.
    starts: [][]const Instruction,
    ways: std.ArrayList(Way) = .empty,
    /// Owned values, for several purposes.
    marked: BitSet,

    /// One from an operation with several, which can need a block for its counts.
    const Way = struct {
        from: u32,
        to: mir.BlockIndex,
        is_panic: bool,
        counts: []const Instruction,
        args: []const Value,
    };

    fn run(s: *Inserter) Allocator.Error!void {
        @memset(s.starts, &.{});
        const count = s.f.blocks.items.len;
        for (0..count) |i| try s.block(@intCast(i));
        // Only panics can go to a block behind one. With a block between them, all
        // others need one too.
        var between: BitSet = try .initEmpty(s.arena, count);
        for (s.ways.items) |way| if (way.is_panic and way.counts.len > 0) between.set(@backingInt(way.to));
        for (s.ways.items) |way| {
            if (way.counts.len > 0 or (way.is_panic and between.isSet(@backingInt(way.to)))) try s.split(way);
        }
        for (s.starts, 0..) |counts, i| try s.f.blocks.items[i].instructions.insertSlice(s.m.arena, 0, counts);
    }

    fn block(s: *Inserter, b: u32) Allocator.Error!void {
        const arena = s.arena;
        const old = s.f.blocks.items[b].instructions.items;
        const last = &old[old.len - 1];
        var uses: std.ArrayList(Value) = .empty;

        // Backwards, for what nothing uses behind each operation.
        s.marked.unsetAll();
        var held: std.ArrayList(Value) = .empty;
        try s.mark(&held, s.live.out[b].items);
        try last.op.uses(arena, &uses);
        for (uses.items) |use| try s.mark(&held, s.owners[@backingInt(use)]);
        // In the same order on every computer.
        std.mem.sort(Value, held.items, {}, isBefore);
        const unused = try arena.alloc(std.ArrayList(Value), old.len - 1);
        @memset(unused, .empty);
        var i = unused.len;
        while (i > 0) {
            i -= 1;
            for (old[i].results) |value| try s.unmark(&unused[i], value);
            uses.clearRetainingCapacity();
            try old[i].op.uses(arena, &uses);
            for (uses.items) |use| try s.mark(&unused[i], s.owners[@backingInt(use)]);
        }

        s.list = .empty;
        var params: std.ArrayList(Value) = .empty;
        for (s.f.blocks.items[b].params) |param| try s.unmark(&params, param);
        if (!s.doomed[b]) try s.release(params.items, &.{}, old[0].pos);
        for (old[0..unused.len], unused) |in, dead| {
            uses.clearRetainingCapacity();
            try in.op.uses(arena, &uses);
            const modes = try consumed(arena, s.m, s.f, &in, uses.items);
            var taken: std.ArrayList(Value) = .empty;
            const values = try s.consume(uses.items, modes, dead.items, &taken, in.pos);
            const op = try in.op.replace(Value, s.m.arena, values);
            if (in.op == .load and s.promoted.isSet(@backingInt(in.results[0]))) {
                // The value of the memory gets a new number, so that all uses have
                // the owned one.
                const typed = &s.f.values.items[@backingInt(in.results[0])];
                typed.kind = .owned;
                const loaded = try s.newValue(.{ .type = typed.type, .kind = .borrowed });
                try s.list.append(s.m.arena, .{ .op = op, .results = try s.m.arena.dupe(Value, &.{loaded}), .pos = in.pos });
                try s.list.append(s.m.arena, .{ .op = .{ .retain = .{ .a = loaded } }, .results = in.results, .pos = in.pos });
            } else try s.list.append(s.m.arena, .{ .op = op, .results = in.results, .pos = in.pos });
            if (!s.doomed[b]) try s.release(dead.items, taken.items, in.pos);
        }
        try s.terminator(b, last, held.items);
        s.f.blocks.items[b].instructions = s.list;
    }

    fn terminator(s: *Inserter, b: u32, in: *const Instruction, held: []const Value) Allocator.Error!void {
        const arena = s.arena;
        var uses: std.ArrayList(Value) = .empty;
        try in.op.uses(arena, &uses);
        var edges: std.ArrayList(mir.Edge) = .empty;
        try in.op.edges(arena, &edges);
        s.marked.unsetAll();
        var others: std.ArrayList(Value) = .empty;
        try s.mark(&others, s.live.out[b].items);
        var count = uses.items.len;
        for (edges.items) |edge| {
            count -= edge.args.len;
            for (edge.args) |arg| try s.mark(&others, s.owners[@backingInt(arg)]);
        }
        const own = uses.items[0..count];
        var unused: std.ArrayList(Value) = .empty;
        for (own) |use| try s.mark(&unused, s.owners[@backingInt(use)]);
        const modes = try consumed(arena, s.m, s.f, in, own);
        var taken: std.ArrayList(Value) = .empty;
        var values: std.ArrayList(Value) = .empty;
        try values.appendSlice(arena, try s.consume(own, modes, unused.items, &taken, in.pos));
        if (edges.items.len < 2) {
            if (edges.items.len == 1) {
                try values.appendSlice(arena, try s.countWay(edges.items[0], held, taken.items, in.pos));
            } else if (!s.doomed[b]) try s.release(unused.items, taken.items, in.pos);
            return s.list.append(s.m.arena, .{ .op = try in.op.replace(Value, s.m.arena, values.items), .pos = in.pos });
        }
        for (edges.items) |edge| try values.appendSlice(arena, edge.args);
        try s.list.append(s.m.arena, .{ .op = try in.op.replace(Value, s.m.arena, values.items), .pos = in.pos });

        const before = s.list;
        defer s.list = before;
        for (edges.items, 0..) |edge, i| {
            // Two of them can go to one block, with the same values.
            const is_known = for (edges.items[0..i]) |other| {
                if (other.block == edge.block) break true;
            } else false;
            if (is_known) continue;
            s.list = .empty;
            const args = try s.countWay(edge, held, taken.items, in.pos);
            const is_only = for (s.graph.predecessors[@backingInt(edge.block)]) |from| {
                if (from != b) break false;
            } else std.mem.eql(Value, args, edge.args);
            if (is_only) {
                s.starts[@backingInt(edge.block)] = s.list.items;
                continue;
            }
            const is_panic = in.op.unwinds() and i == edges.items.len - 1;
            try s.ways.append(arena, .{ .from = b, .to = edge.block, .is_panic = is_panic, .counts = s.list.items, .args = args });
        }
    }

    /// Adds the counts for one way out of a block, and returns the values for the
    /// next one. `held` is what the block has, without `gone`.
    fn countWay(s: *Inserter, edge: mir.Edge, held: []const Value, gone: []const Value, pos: mir.Position) Allocator.Error![]const Value {
        const to = @backingInt(edge.block);
        s.marked.unsetAll();
        for (gone) |value| s.marked.set(@backingInt(value));
        for (s.live.in[to].items) |value| s.marked.set(@backingInt(value));
        var unused: std.ArrayList(Value) = .empty;
        try s.mark(&unused, held);
        const params = s.f.blocks.items[to].params;
        const modes = try s.arena.alloc(bool, edge.args.len);
        for (modes, params[params.len - modes.len ..]) |*mode, param| mode.* = s.f.typeOf(param).kind == .owned;
        var taken: std.ArrayList(Value) = .empty;
        const args = try s.consume(edge.args, modes, unused.items, &taken, pos);
        if (!s.doomed[to]) try s.release(unused.items, taken.items, pos);
        return args;
    }

    /// Puts a block with the counts between two others.
    fn split(s: *Inserter, way: Way) Allocator.Error!void {
        const arena = s.m.arena;
        const new: mir.BlockIndex = @fromBackingInt(@intCast(s.f.blocks.items.len));
        const from = s.f.blocks.items[way.from].instructions.items;
        const last = &from[from.len - 1];
        // Behind a call it also passes the results on.
        const params = s.f.blocks.items[@backingInt(way.to)].params;
        const results = try arena.alloc(Value, params.len - way.args.len);
        for (results, params[0..results.len]) |*result, param| result.* = try s.newValue(s.f.typeOf(param));
        var instructions: std.ArrayList(Instruction) = .empty;
        try instructions.appendSlice(arena, way.counts);
        const args = try std.mem.concat(arena, Value, &.{ results, way.args });
        try instructions.append(arena, .{ .op = .{ .br = .{ .to = .{ .block = way.to, .args = args } } }, .pos = last.pos });
        try s.f.blocks.append(arena, .{ .params = results, .instructions = instructions });

        var edges: std.ArrayList(mir.Edge) = .empty;
        try last.op.edges(s.arena, &edges);
        for (edges.items) |*edge| if (edge.block == way.to) {
            edge.* = .{ .block = new };
        };
        last.op = try last.op.replace(mir.Edge, arena, edges.items);
    }

    /// The values that an operation gets instead of its operands. It takes over what
    /// nothing uses behind it, or the count of what the operand comes from, and
    /// otherwise gets another count. Some of `unused` are in `taken` then.
    fn consume(s: *Inserter, operands: []const Value, modes: []const bool, unused: []const Value, taken: *std.ArrayList(Value), pos: mir.Position) Allocator.Error![]const Value {
        const result = try s.arena.dupe(Value, operands);
        for (result, modes, 0..) |*value, mode, i| {
            if (!mode) continue;
            switch (s.f.typeOf(value.*).kind) {
                .none, .unmanaged => continue,
                .owned, .borrowed => {},
            }
            // An object must not go away as long as the operation borrows it, too.
            const is_borrowed = for (operands, modes) |other, other_mode| {
                if (!other_mode and contains(s.owners[@backingInt(other)], value.*)) break true;
            } else false;
            if (contains(unused, value.*) and !contains(taken.items, value.*) and !is_borrowed) {
                try taken.append(s.arena, value.*);
                continue;
            }
            const all = s.owners[@backingInt(value.*)];
            const can_transfer = all.len == 1 and contains(unused, all[0]) and !contains(taken.items, all[0]) and
                for (operands, modes, 0..) |other, other_mode, j| {
                    // Those before have their own counts.
                    if ((!other_mode or j > i) and contains(s.owners[@backingInt(other)], all[0])) break false;
                } else haveSameObject(s.m, s.f, s.definitions, value.*, all[0]);
            if (can_transfer) try taken.append(s.arena, all[0]);
            const new = try s.newValue(.{ .type = s.f.typeOf(value.*).type, .kind = .owned });
            const op: Op = if (can_transfer) .{ .transfer = .{ .to = value.*, .from = all[0] } } else .{ .retain = .{ .a = value.* } };
            try s.list.append(s.m.arena, .{ .op = op, .results = try s.m.arena.dupe(Value, &.{new}), .pos = pos });
            value.* = new;
        }
        return result;
    }

    fn release(s: *Inserter, values: []const Value, without: []const Value, pos: mir.Position) Allocator.Error!void {
        for (values) |value| {
            if (!contains(without, value)) try s.list.append(s.m.arena, .{ .op = .{ .release = .{ .a = value } }, .pos = pos });
        }
    }

    /// Adds those that were not marked to the list.
    fn mark(s: *Inserter, list: *std.ArrayList(Value), values: []const Value) Allocator.Error!void {
        for (values) |value| {
            if (s.marked.isSet(@backingInt(value))) continue;
            s.marked.set(@backingInt(value));
            try list.append(s.arena, value);
        }
    }

    /// Adds an owned value to the list if nothing uses it behind its definition.
    fn unmark(s: *Inserter, list: *std.ArrayList(Value), value: Value) Allocator.Error!void {
        const is_owned = contains(s.owners[@backingInt(value)], value);
        if (is_owned and !s.marked.isSet(@backingInt(value))) try list.append(s.arena, value);
        s.marked.unset(@backingInt(value));
    }

    fn newValue(s: *Inserter, typed: mir.Typed) Allocator.Error!Value {
        try s.f.values.append(s.m.arena, typed);
        return @fromBackingInt(@intCast(s.f.values.items.len - 1));
    }

    fn contains(values: []const Value, value: Value) bool {
        return std.mem.findScalar(Value, values, value) != null;
    }

    fn isBefore(_: void, a: Value, b: Value) bool {
        return @backingInt(a) < @backingInt(b);
    }
};
