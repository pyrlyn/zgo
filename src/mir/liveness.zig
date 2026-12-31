const std = @import("std");
const mir = @import("mir.zig");
const Graph = @import("../graph.zig").Graph;
const Allocator = std.mem.Allocator;
const Value = mir.Value;

/// The values that a later operation can use, at both ends of every block of
/// a verified function. The parameters of a block are defined in it, and the
/// values that a terminator gives to a block are used by the terminator.
/// With `needs`, a use of a value is one of the values that `needs` has for it
/// instead.
pub const Liveness = struct {
    /// By block, sorted.
    in: []const std.ArrayList(Value),
    out: []const std.ArrayList(Value),

    pub fn init(arena: Allocator, f: *const mir.Function, graph: Graph, needs: ?[]const []const Value) Allocator.Error!Liveness {
        const count = f.blocks.items.len;
        // The blocks with uses of each value.
        const uses = try arena.alloc(std.ArrayList(u32), f.values.items.len);
        @memset(uses, .empty);
        const definition = try arena.alloc(u32, uses.len);
        var list: std.ArrayList(Value) = .empty;
        for (f.blocks.items, 0..) |block, i| {
            const b: u32 = @intCast(i);
            for (block.params) |value| definition[@backingInt(value)] = b;
            for (block.instructions.items) |in| {
                for (in.results) |value| definition[@backingInt(value)] = b;
                list.clearRetainingCapacity();
                try in.op.uses(arena, &list);
                for (list.items) |use| for (if (needs) |all| all[@backingInt(use)] else &.{use}) |value| {
                    const blocks = &uses[@backingInt(value)];
                    if (blocks.getLastOrNull() != b) try blocks.append(arena, b);
                };
            }
        }

        const in = try arena.alloc(std.ArrayList(Value), count);
        const out = try arena.alloc(std.ArrayList(Value), count);
        @memset(in, .empty);
        @memset(out, .empty);
        var stack: std.ArrayList(u32) = .empty;
        for (uses, 0..) |blocks, i| {
            const value: Value = @fromBackingInt(@intCast(i));
            // From each use back to the definition.
            try stack.appendSlice(arena, blocks.items);
            while (stack.pop()) |block| {
                if (block == definition[i] or in[block].getLastOrNull() == value) continue;
                try in[block].append(arena, value);
                for (graph.predecessors[block]) |from| {
                    if (out[from].getLastOrNull() == value) continue;
                    try out[from].append(arena, value);
                    try stack.append(arena, from);
                }
            }
        }
        return .{ .in = in, .out = out };
    }
};
