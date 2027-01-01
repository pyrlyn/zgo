//! Finds the functions that no panic leaves, and makes plain calls of what they do not need
//! otherwise. docs/mir.md#Panics describes it.

const std = @import("std");
const mir = @import("mir.zig");
const Allocator = std.mem.Allocator;
const Module = mir.Module;
const Function = mir.Function;
const Op = mir.Op;
const Value = mir.Value;

/// The functions of a program that no panic leaves, whose modules come after those that they call.
pub const Program = struct {
    /// Has everything of it.
    arena: Allocator,
    quiet: std.StringHashMapUnmanaged(void) = .empty,
};

/// Changes the signatures, calls and blocks of a module, and adds to the program what others
/// need. Blocks that the program does not get to are gone then. This is before the counts.
pub fn run(gpa: Allocator, program: *Program, m: *Module) Allocator.Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (m.functions.items) |*f| {
        // One with a body is quiet until something speaks against it, so that functions can
        // call themselves.
        if (f.blocks.items.len > 0 or program.quiet.contains(f.name)) f.signature.nounwind = true;
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (m.functions.items) |*f| {
            if (f.blocks.items.len == 0 or !f.signature.nounwind) continue;
            _ = scratch.reset(.retain_capacity);
            const reached = try reachedBlocks(scratch.allocator(), f, .{ .possible = m });
            for (f.blocks.items, reached) |block, is_reached| {
                if (is_reached and block.terminator().op == .@"resume") break;
            } else continue;
            f.signature.nounwind = false;
            changed = true;
        }
    }
    for (m.functions.items) |*f| {
        if (f.blocks.items.len == 0) continue;
        if (f.signature.nounwind) try program.quiet.put(program.arena, try program.arena.dupe(u8, f.name), {});
        _ = scratch.reset(.retain_capacity);
        try simplify(scratch.allocator(), m, f);
        try removeUnreached(scratch.allocator(), m, f);
    }
}

fn canPanic(m: *const Module, op: Op) bool {
    return switch (op) {
        .invoke => |o| !m.functionAt(o.function).signature.nounwind,
        .invoke_indirect => |o| !o.signature.nounwind,
        else => op.unwinds(),
    };
}

/// Which ways count: those without a panic, also not one that is certain, or all that are possible.
const Ways = union(enum) { usual, possible: *const Module };

/// Whether the program can get to each block.
pub fn reachedBlocks(arena: Allocator, f: *const Function, ways: Ways) Allocator.Error![]const bool {
    const reached = try arena.alloc(bool, f.blocks.items.len);
    @memset(reached, false);
    reached[0] = true;
    var stack: std.ArrayList(u32) = .empty;
    try stack.append(arena, 0);
    var edges: std.ArrayList(mir.Edge) = .empty;
    while (stack.pop()) |i| {
        const op = f.blocks.items[i].terminator().op;
        edges.clearRetainingCapacity();
        try op.edges(arena, &edges);
        // The last edge is that of the panic.
        if (op.unwinds() and (ways == .usual or !canPanic(ways.possible, op))) edges.items.len -= 1;
        for (edges.items) |edge| {
            const to = @backingInt(edge.block);
            if (reached[to] or (ways == .usual and alwaysPanics(f, to))) continue;
            reached[to] = true;
            try stack.append(arena, to);
        }
    }
    return reached;
}

/// Whether the block ends with a call that does not return.
fn alwaysPanics(f: *const Function, b: u32) bool {
    return switch (f.blocks.items[b].terminator().op) {
        inline .invoke, .invoke_indirect => |o| f.blocks.items[@backingInt(o.to.block)].instructions.items[0].op == .@"unreachable",
        else => false,
    };
}

/// Makes a plain call of each `invoke` that cannot panic. What follows gets into the same block
/// if nothing else leads there.
fn simplify(arena: Allocator, m: *Module, f: *Function) Allocator.Error!void {
    const blocks = f.blocks.items;
    const reached = try reachedBlocks(arena, f, .{ .possible = m });
    const predecessors = try arena.alloc(u32, blocks.len);
    @memset(predecessors, 0);
    for (try f.successors(arena), reached) |all, is_reached| for (all) |to| {
        predecessors[to] += @intFromBool(is_reached);
    };
    for (blocks, reached) |*block, is_reached| while (is_reached) {
        const last = block.terminator();
        const op: Op, const to = switch (last.op) {
            .invoke => |o| .{ .{ .call = .{ .function = o.function, .args = o.args } }, o.to },
            .invoke_indirect => |o| .{ .{ .call_indirect = .{ .callee = o.callee, .args = o.args, .signature = o.signature } }, o.to },
            else => break,
        };
        if (canPanic(m, last.op)) break;
        const pos = last.pos;
        const next = &blocks[@backingInt(to.block)];
        _ = block.instructions.pop();
        if (to.args.len == 0 and predecessors[@backingInt(to.block)] == 1) {
            try block.instructions.append(m.arena, .{ .op = op, .results = next.params, .pos = pos });
            try block.instructions.appendSlice(m.arena, next.instructions.items);
            // Nothing leads there any more, so it only needs to be a block.
            next.params = &.{};
            next.instructions = .empty;
            try next.instructions.append(m.arena, .{ .op = .@"unreachable", .pos = pos });
            continue;
        }
        // The results of the call are the first parameters there.
        const results = try m.arena.alloc(Value, next.params.len - to.args.len);
        for (results, next.params[0..results.len]) |*result, param| {
            result.* = @fromBackingInt(@intCast(f.values.items.len));
            try f.values.append(m.arena, f.typeOf(param));
        }
        try block.instructions.append(m.arena, .{ .op = op, .results = results, .pos = pos });
        const end: Op = if (next.instructions.items[0].op == .@"unreachable")
            .@"unreachable"
        else
            .{ .br = .{ .to = .{ .block = to.block, .args = try std.mem.concat(m.arena, Value, &.{ results, to.args }) } } };
        try block.instructions.append(m.arena, .{ .op = end, .pos = pos });
        break;
    };
}

fn removeUnreached(arena: Allocator, m: *Module, f: *Function) Allocator.Error!void {
    const reached = try reachedBlocks(arena, f, .{ .possible = m });
    const numbers = try arena.alloc(mir.BlockIndex, reached.len);
    var count: u32 = 0;
    for (reached, numbers) |is_reached, *number| {
        number.* = @fromBackingInt(count);
        count += @intFromBool(is_reached);
    }
    if (count == reached.len) return;
    var edges: std.ArrayList(mir.Edge) = .empty;
    for (f.blocks.items, reached, numbers) |block, is_reached, number| {
        if (!is_reached) continue;
        const op = &block.instructions.items[block.instructions.items.len - 1].op;
        edges.clearRetainingCapacity();
        try op.edges(arena, &edges);
        for (edges.items) |*edge| edge.block = numbers[@backingInt(edge.block)];
        op.* = try op.replace(mir.Edge, m.arena, edges.items);
        f.blocks.items[@backingInt(number)] = block;
    }
    f.blocks.shrinkRetainingCapacity(count);
}
