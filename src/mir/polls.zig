//! Places where a goroutine lets others run, so that one that never waits for anything
//! does not keep them waiting. docs/goroutines.md#Preemption describes it.

const std = @import("std");
const mir = @import("mir.zig");
const Graph = @import("../graph.zig").Graph;
const Allocator = std.mem.Allocator;

/// Adds a `yield` to everything that a function can do again and again without another one:
/// loops, and functions that call themselves through others. Counts have to be in the
/// module already. In a program without data races no other goroutine changes what is
/// borrowed there, as it would need an operation that synchronizes, and that is a call.
pub fn insert(gpa: Allocator, m: *mir.Module) Allocator.Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (m.functions.items) |*f| {
        if (f.blocks.items.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const arena = scratch.allocator();
        const needed = try arena.alloc(bool, f.blocks.items.len);
        @memset(needed, false);
        needed[0] = canRecurse(m, f);
        const successors = try f.successors(arena);
        const graph: Graph = try .init(arena, successors);
        // Each cycle of blocks goes back in the order somewhere.
        for (graph.order) |i| for (successors[i]) |next| {
            if (graph.position[next] <= graph.position[i]) needed[next] = true;
        };
        for (f.blocks.items, needed) |*block, is_needed| {
            if (!is_needed) continue;
            const first = block.instructions.items[0];
            try block.instructions.insert(m.arena, 0, .{ .op = .yield, .pos = first.pos });
        }
    }
}

/// Whether the function is the one that polls in some cycle of calls.
fn canRecurse(m: *const mir.Module, f: *const mir.Function) bool {
    for (f.blocks.items) |block| for (block.instructions.items) |in| switch (in.op) {
        inline .call, .invoke => |call| {
            const callee = m.functionAt(call.function);
            // Packages do not import each other in a cycle, so a cycle through several
            // has a call of a function value or a method of an interface. The order of the
            // names is the same in all packages with a copy of a function.
            if (callee.blocks.items.len > 0 and std.mem.order(u8, callee.name, f.name) != .gt) return true;
        },
        .call_indirect, .invoke_indirect => return true,
        else => {},
    };
    return false;
}
