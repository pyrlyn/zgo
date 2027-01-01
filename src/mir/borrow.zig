//! What needs no counts of its own: functions that release nothing of the caller,
//! and parameters of blocks that other values keep alive. docs/mir.md#Counting
//! describes it.

const std = @import("std");
const mir = @import("mir.zig");
const ownership = @import("ownership.zig");
const graphs = @import("../graph.zig");
const Graph = graphs.Graph;
const Allocator = std.mem.Allocator;
const Module = mir.Module;
const Function = mir.Function;
const Value = mir.Value;
const Op = mir.Op;

/// What is known about the functions of a program, whose modules come after those that
/// they call.
pub const Program = struct {
    /// Has everything of it.
    arena: Allocator,
    functions: std.StringHashMapUnmanaged(Facts) = .empty,
    /// The functions that something calls by the address, or that a module knows
    /// without the facts.
    fixed: std.StringHashMapUnmanaged(void) = .empty,

    pub const Facts = struct {
        /// The function preserves what was there before a call.
        preserves: bool,
        /// By parameter, whether it owns that although lowering has said otherwise.
        owns: []const bool,
    };

    /// Adds the functions whose addresses the module has. This is for all modules of
    /// the program, before `infer`.
    pub fn addAddresses(program: *Program, m: *const Module) Allocator.Error!void {
        for (m.data.items) |data| for (data.parts) |part| switch (part.value) {
            .address => |address| try program.fix(address.symbol.name),
            .function => |function| try program.fix(m.functionAt(function).name),
            .int, .bytes => {},
        };
        for (m.functions.items) |f| {
            // Each module decides for itself what its own copy does.
            if (f.shared) try program.fix(f.name);
            for (f.blocks.items) |block| for (block.instructions.items) |in| switch (in.op) {
                .address => |o| try program.fix(o.symbol.name),
                .function => |o| try program.fix(m.functionAt(o.function).name),
                else => {},
            };
        }
    }

    /// Adds one function.
    pub fn fix(program: *Program, name: []const u8) Allocator.Error!void {
        if (!program.fixed.contains(name)) try program.fixed.put(program.arena, try program.arena.dupe(u8, name), {});
    }

    /// Finds out more about the functions of the module, and adds it for others.
    pub fn infer(program: *Program, gpa: Allocator, m: *Module) Allocator.Error!void {
        for (m.functions.items) |*f| if (f.blocks.items.len == 0) {
            const facts = program.functions.get(f.name) orelse {
                // This one may come from a later module, by `//go:linkname`.
                try program.fix(f.name);
                continue;
            };
            f.signature.preserves = facts.preserves;
            // A list of functions has only their addresses, and no parameters.
            if (f.signature.params.len == facts.owns.len) {
                for (facts.owns, 0..) |owns, i| if (owns) try own(m, f, i);
            }
        };
        try findPreserving(gpa, m);
        const before = try gpa.alloc([]const mir.Typed, m.functions.items.len);
        defer gpa.free(before);
        for (before, m.functions.items) |*params, f| params.* = f.signature.params;
        try program.findOwning(gpa, m);
        for (m.functions.items, before) |f, params| {
            if (f.blocks.items.len == 0) continue;
            const owns = try program.arena.alloc(bool, params.len);
            for (owns, f.signature.params, params) |*o, new, old| o.* = new.kind != old.kind;
            try program.functions.put(program.arena, try program.arena.dupe(u8, f.name), .{ .preserves = f.signature.preserves, .owns = owns });
        }
    }

    /// Lets functions own parameters if that needs fewer counts. The caller often has a
    /// count that it does not need any more, and otherwise it does what the function did.
    fn findOwning(program: *const Program, gpa: Allocator, m: *Module) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var changed = true;
        while (changed) {
            changed = false;
            for (m.functions.items) |*f| {
                // The runtime does not know what this finds out.
                if (f.blocks.items.len == 0 or f.signature.c_abi or program.fixed.contains(f.name)) continue;
                _ = scratch.reset(.retain_capacity);
                var before: ?Counts = null;
                for (f.signature.params, 0..) |param, i| {
                    if (param.kind != .borrowed or !try canConsume(scratch.allocator(), m, f, i)) continue;
                    const old = before orelse try countsOf(scratch.allocator(), m, f);
                    const params = f.signature.params;
                    try own(m, f, i);
                    const new = try countsOf(scratch.allocator(), m, f);
                    if (new.retains < old.retains and new.releases <= old.releases) {
                        before = new;
                        changed = true;
                    } else {
                        before = old;
                        f.signature.params = params;
                        f.values.items[@backingInt(f.blocks.items[0].params[i])].kind = .borrowed;
                    }
                }
            }
        }
    }
};

/// Makes the parameter `owned`.
fn own(m: *Module, f: *Function, i: usize) Allocator.Error!void {
    const params = try m.arena.dupe(mir.Typed, f.signature.params);
    params[i].kind = .owned;
    f.signature.params = params;
    if (f.blocks.items.len > 0) f.values.items[@backingInt(f.blocks.items[0].params[i])].kind = .owned;
}

/// Whether an operation or a block could take over the parameter.
fn canConsume(arena: Allocator, m: *const Module, f: *const Function, i: usize) Allocator.Error!bool {
    const param = f.blocks.items[0].params[i];
    var uses: std.ArrayList(Value) = .empty;
    var edges: std.ArrayList(mir.Edge) = .empty;
    for (f.blocks.items) |block| for (block.instructions.items) |*in| {
        uses.clearRetainingCapacity();
        try in.op.uses(arena, &uses);
        if (std.mem.findScalar(Value, uses.items, param) == null) continue;
        edges.clearRetainingCapacity();
        try in.op.edges(arena, &edges);
        for (edges.items) |edge| {
            if (std.mem.findScalar(Value, edge.args, param) != null) return true;
            uses.items.len -= edge.args.len;
        }
        for (uses.items, try ownership.consumed(arena, m, f, in, uses.items)) |use, mode| {
            if (mode and use == param) return true;
        }
    };
    return false;
}

const Counts = struct { retains: u64 = 0, releases: u64 = 0 };

/// What `insert` adds to the function, where a count in a loop weighs more. The release of a
/// parameter that is null is none, and neither is what only a panic leads to.
fn countsOf(arena: Allocator, m: *const Module, f: *const Function) Allocator.Error!Counts {
    var copy = f.*;
    copy.values = try f.values.clone(arena);
    copy.blocks = try f.blocks.clone(arena);
    for (copy.blocks.items) |*block| block.instructions = try block.instructions.clone(arena);
    var module = m.*;
    module.arena = arena;
    try ownership.insertIn(arena, &module, &copy);

    const graph: Graph = try .init(arena, try copy.successors(arena));
    const loops: graphs.Loops = try .init(arena, graph);
    const definitions = try ownership.definitionsOf(arena, &copy);
    var counts: Counts = .{};
    const is_usual = try mir.unwind.reachedBlocks(arena, &copy, .usual);
    for (graph.order) |b| {
        if (!is_usual[b]) continue;
        const weight = weightIn(loops, b);
        for (copy.blocks.items[b].instructions.items) |in| switch (in.op) {
            .retain, .retain_n => counts.retains += weight,
            .release => |o| if (!isNull(&copy, graph, definitions, b, o.a)) {
                counts.releases += weight;
            },
            else => {},
        };
    }
    return counts;
}

/// Whether the only way to the block is that the value is null.
fn isNull(f: *const Function, graph: Graph, definitions: []const ?*const Op, b: u32, value: Value) bool {
    if (b == 0 or graph.predecessors[b].len != 1) return false;
    const last = f.blocks.items[graph.predecessors[b][0]].terminator().op;
    if (last != .cond_br) return false;
    const op = definitions[@backingInt(last.cond_br.condition)] orelse return false;
    const operands, const way = switch (op.*) {
        .eq => |o| .{ o, last.cond_br.then },
        .ne => |o| .{ o, last.cond_br.@"else" },
        else => return false,
    };
    const other = definitions[@backingInt(operands.b)] orelse return false;
    return @backingInt(way.block) == b and operands.a == value and other.* == .zero;
}

/// A count in a loop weighs more.
fn weightIn(loops: graphs.Loops, b: u32) u64 {
    const depth = if (loops.of[b]) |loop| loops.all[loop].depth else 0;
    return std.math.pow(u64, 10, @min(depth, 8));
}

/// Finds the functions that preserve. Those without a body are known already.
fn findPreserving(gpa: Allocator, m: *Module) Allocator.Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (m.functions.items) |*f| {
        if (f.blocks.items.len > 0) f.signature.preserves = true;
    }
    // One that calls itself does, as long as nothing else speaks against it.
    var changed = true;
    while (changed) {
        changed = false;
        for (m.functions.items) |*f| {
            if (f.blocks.items.len == 0 or !f.signature.preserves) continue;
            _ = scratch.reset(.retain_capacity);
            if (try preserves(scratch.allocator(), m, f)) continue;
            f.signature.preserves = false;
            changed = true;
        }
    }
}

/// Whether the function releases only what it has made or counted itself.
pub fn preserves(arena: Allocator, m: *const Module, f: *const Function) Allocator.Error!bool {
    var definitions: ?[]const ?*const Op = null;
    for (f.blocks.items) |block| for (block.instructions.items) |in| switch (in.op) {
        .yield => return false,
        .ref_store, .ref_swap => {
            const all = definitions orelse try ownership.definitionsOf(arena, f);
            definitions = all;
            const addresses: [2]Value = switch (in.op) {
                .ref_store => |o| .{ o.address, o.address },
                .ref_swap => |o| .{ o.a, o.b },
                else => unreachable,
            };
            for (addresses) |address| if (!isNew(all, address)) return false;
        },
        else => if (ownership.signatureOf(m, in.op)) |signature| {
            if (!signature.preserves) return false;
        },
    };
    return true;
}

/// Whether the address is in an object or variable that the function has made.
fn isNew(definitions: []const ?*const Op, address: Value) bool {
    var v = address;
    while (true) switch ((definitions[@backingInt(v)] orelse return false).*) {
        .offset => |o| v = o.base,
        .alloc, .local, .stack => return true,
        else => return false,
    };
}

/// By block, the operations that are the first `ref_store` to a place of a new object,
/// before anything else can have its address. Nothing was there.
pub fn findFirstStores(arena: Allocator, m: *const Module, f: *const Function, graph: Graph) Allocator.Error![]const std.DynamicBitSetUnmanaged {
    const definitions = try ownership.definitionsOf(arena, f);
    const Place = struct { object: Value, offset: u64 };
    // What happens to an object in a block: a value gets in there, or something else
    // can know the address from then on.
    const Event = struct { block: u32, start: u64 = 0, end: u64 = std.math.maxInt(u64) };
    const Object = struct { block: u32, events: std.ArrayList(Event) = .empty };
    const result = try arena.alloc(std.DynamicBitSetUnmanaged, f.blocks.items.len);
    @memset(result, .{});
    var places: std.AutoHashMapUnmanaged(Value, Place) = .empty;
    var objects: std.AutoHashMapUnmanaged(Value, Object) = .empty;
    var uses: std.ArrayList(Value) = .empty;
    for (graph.order) |b| for (f.blocks.items[b].instructions.items, 0..) |in, i| {
        uses.clearRetainingCapacity();
        switch (in.op) {
            .alloc, .local => {
                try objects.put(arena, in.results[0], .{ .block = b });
                try places.put(arena, in.results[0], .{ .object = in.results[0], .offset = 0 });
            },
            .offset => |o| if (places.get(o.base)) |place| {
                const op = definitions[@backingInt(o.bytes)];
                if (op != null and op.?.* == .int and op.?.int.value >= 0) {
                    const offset = place.offset +| @as(u64, @intCast(op.?.int.value));
                    try places.put(arena, in.results[0], .{ .object = place.object, .offset = offset });
                } else try uses.append(arena, o.base);
            },
            // The same address, with a count.
            .retain => |o| if (places.get(o.a)) |place| try places.put(arena, in.results[0], place),
            .transfer => |o| if (places.get(o.to)) |place| try places.put(arena, in.results[0], place),
            .ref_store => |o| {
                try uses.append(arena, o.value);
                if (places.get(o.address)) |place| {
                    const object = objects.getPtr(place.object).?;
                    const new: Event = .{ .block = b, .start = place.offset, .end = place.offset +| m.layoutOf(f.typeOf(o.value).type).size };
                    // There must be only one way from the object to here.
                    var block = b;
                    const is_first = while (true) {
                        for (object.events.items) |event| {
                            if (event.block == block and new.start < event.end and event.start < new.end) break;
                        } else {
                            if (block == object.block) break true;
                            if (graph.predecessors[block].len != 1) break false;
                            block = graph.predecessors[block][0];
                            continue;
                        }
                        break false;
                    };
                    if (is_first) {
                        if (result[b].bit_length == 0) result[b] = try .initEmpty(arena, f.blocks.items[b].instructions.items.len);
                        result[b].set(i);
                    }
                    try object.events.append(arena, new);
                }
            },
            .store => |o| try uses.append(arena, o.value),
            .load, .eq, .ne => {},
            else => try in.op.uses(arena, &uses),
        }
        for (uses.items) |use| if (places.get(use)) |place| {
            try objects.getPtr(place.object).?.events.append(arena, .{ .block = b });
        };
    };
    return result;
}

/// Makes the parameters of blocks `owned` if nothing else keeps their objects, or if
/// that needs fewer counts. The others stay borrowed.
pub fn settle(arena: Allocator, m: *const Module, f: *Function, graph: Graph) Allocator.Error!void {
    var candidates: std.ArrayList(Value) = .empty;
    for (f.blocks.items[1..]) |block| for (block.params) |param| {
        if (f.typeOf(param).kind == .borrowed) try candidates.append(arena, param);
    };
    if (candidates.items.len == 0) return;
    const loops: graphs.Loops = try .init(arena, graph);
    const places = try placesOf(arena, f);
    while (true) {
        const before = candidates.items.len;
        const from = try ownership.origins(arena, f, graph);
        const expired = try ownership.findExpired(arena, m, f, graph, from);
        ownAll(f, &candidates, expired);
        if (candidates.items.len == before) {
            const owners = try ownership.owners(arena, f, graph, from, expired);
            ownAll(f, &candidates, try findUnkept(arena, f, graph, places, owners));
        }
        if (candidates.items.len == before) ownAll(f, &candidates, try findCheaper(arena, m, f, loops));
        if (candidates.items.len == before or candidates.items.len == 0) return;
    }
}

fn ownAll(f: *Function, candidates: *std.ArrayList(Value), which: std.DynamicBitSetUnmanaged) void {
    var i: usize = 0;
    while (i < candidates.items.len) {
        const value = @backingInt(candidates.items[i]);
        if (which.isSet(value)) {
            f.values.items[value].kind = .owned;
            _ = candidates.swapRemove(i);
        } else i += 1;
    }
}

/// The block that defines each value.
pub fn placesOf(arena: Allocator, f: *const Function) Allocator.Error![]const u32 {
    const result = try arena.alloc(u32, f.values.items.len);
    for (f.blocks.items, 0..) |block, i| {
        for (block.params) |value| result[@backingInt(value)] = @intCast(i);
        for (block.instructions.items) |in| for (in.results) |value| {
            result[@backingInt(value)] = @intCast(i);
        };
    }
    return result;
}

/// The borrowed parameters of blocks whose owner is not there on every way to the
/// block, or is another one each time.
pub fn findUnkept(arena: Allocator, f: *const Function, graph: Graph, places: []const u32, owners: ownership.Table) Allocator.Error!std.DynamicBitSetUnmanaged {
    var result: std.DynamicBitSetUnmanaged = try .initEmpty(arena, f.values.items.len);
    for (f.blocks.items[1..], 1..) |block, b| for (block.params) |param| {
        if (f.typeOf(param).kind != .borrowed) continue;
        for (owners[@backingInt(param)]) |owner| {
            const place = places[@backingInt(owner)];
            if (place == b or !graph.dominates(place, @intCast(b))) result.set(@backingInt(param));
        }
    };
    return result;
}

/// The borrowed parameters of blocks that need no more counts if they are owned.
fn findCheaper(arena: Allocator, m: *const Module, f: *const Function, loops: graphs.Loops) Allocator.Error!std.DynamicBitSetUnmanaged {
    const Cost = struct { borrowed: u64 = 0, owned: u64 = 0 };
    const costs = try arena.alloc(Cost, f.values.items.len);
    @memset(costs, .{});
    var uses: std.ArrayList(Value) = .empty;
    var edges: std.ArrayList(mir.Edge) = .empty;
    for (f.blocks.items, 0..) |block, b| {
        const weight = weightIn(loops, @intCast(b));
        for (block.instructions.items) |*in| {
            uses.clearRetainingCapacity();
            try in.op.uses(arena, &uses);
            edges.clearRetainingCapacity();
            try in.op.edges(arena, &edges);
            for (edges.items) |edge| uses.items.len -= edge.args.len;
            for (uses.items, try ownership.consumed(arena, m, f, in, uses.items)) |use, mode| {
                if (mode) costs[@backingInt(use)].borrowed += weight;
            }
            for (edges.items, 0..) |edge, i| {
                // Both ways of a branch can go to one block.
                if (i > 0 and edges.items[i - 1].block == edge.block) continue;
                const params = f.blocks.items[@backingInt(edge.block)].params;
                for (edge.args, params[params.len - edge.args.len ..]) |arg, param| {
                    if (f.typeOf(param).kind == .owned) costs[@backingInt(arg)].borrowed += weight;
                    // An owned value can go there without a count.
                    if (f.typeOf(arg).kind == .borrowed and arg != param) costs[@backingInt(param)].owned += weight;
                }
            }
        }
    }
    var result: std.DynamicBitSetUnmanaged = try .initEmpty(arena, costs.len);
    for (f.blocks.items[1..]) |block| for (block.params) |param| {
        const cost = costs[@backingInt(param)];
        if (cost.owned <= cost.borrowed) result.set(@backingInt(param));
    };
    return result;
}
