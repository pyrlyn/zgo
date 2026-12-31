//! What the blocks of a function are to each other: dominators and loops.
//! GSIR and MIR both use it. Block 0 is the entry.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Graph = struct {
    /// By block, in the order of the blocks. A block that jumps to another in
    /// two ways is there twice.
    predecessors: []const []const u32,
    /// The blocks that the entry leads to, in reverse postorder: a block comes
    /// after the one that dominates it.
    order: []const u32,
    /// By block, for the others below too: the index in `order`.
    position: []const u32,
    /// The nearest block that every way there goes through. That of the entry
    /// is the entry.
    dominator: []const u32,
    /// The blocks that a block dominates have the numbers from `first` to
    /// `last`.
    first: []const u32,
    last: []const u32,

    pub const unreached = std.math.maxInt(u32);

    pub fn init(arena: Allocator, successors: []const []const u32) Allocator.Error!Graph {
        const order = try reversePostorder(arena, successors);
        const position = try arena.alloc(u32, successors.len);
        @memset(position, unreached);
        for (order, 0..) |block, i| position[block] = @intCast(i);

        var g: Graph = .{
            .predecessors = try reverse(arena, successors),
            .order = order,
            .position = position,
            .dominator = &.{},
            .first = &.{},
            .last = &.{},
        };
        g.dominator = try g.dominators(arena);

        const first = try arena.alloc(u32, successors.len);
        const last = try arena.alloc(u32, successors.len);
        @memset(first, 0);
        // Counts the dominated blocks first.
        @memset(last, 0);
        for (0..order.len - 1) |i| {
            const block = order[order.len - 1 - i];
            last[g.dominator[block]] += last[block] + 1;
        }
        const next = try arena.alloc(u32, successors.len);
        next[0] = 1;
        for (order[1..]) |block| {
            const dominator = g.dominator[block];
            first[block] = next[dominator];
            next[dominator] += last[block] + 1;
            next[block] = first[block] + 1;
            last[block] += first[block];
        }
        g.first = first;
        g.last = last;
        return g;
    }

    /// Whether every way from the entry to `b` goes through `a`. The entry has
    /// to lead to both.
    pub fn dominates(g: Graph, a: u32, b: u32) bool {
        return g.first[a] <= g.first[b] and g.first[b] <= g.last[a];
    }

    fn reversePostorder(arena: Allocator, successors: []const []const u32) Allocator.Error![]const u32 {
        const visited = try arena.alloc(bool, successors.len);
        @memset(visited, false);
        var postorder: std.ArrayList(u32) = .empty;
        var stack: std.ArrayList(struct { block: u32, next: u32 = 0 }) = .empty;
        visited[0] = true;
        try stack.append(arena, .{ .block = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next == successors[top.block].len) {
                try postorder.append(arena, top.block);
                _ = stack.pop();
                continue;
            }
            const block = successors[top.block][top.next];
            top.next += 1;
            if (visited[block]) continue;
            visited[block] = true;
            try stack.append(arena, .{ .block = block });
        }
        std.mem.reverse(u32, postorder.items);
        return postorder.items;
    }

    fn reverse(arena: Allocator, successors: []const []const u32) Allocator.Error![]const []const u32 {
        const lens = try arena.alloc(u32, successors.len);
        @memset(lens, 0);
        for (successors) |all| for (all) |to| {
            lens[to] += 1;
        };
        const result = try arena.alloc([]u32, successors.len);
        for (result, lens) |*predecessors, len| predecessors.* = try arena.alloc(u32, len);
        @memset(lens, 0);
        for (successors, 0..) |all, from| for (all) |to| {
            result[to][lens[to]] = @intCast(from);
            lens[to] += 1;
        };
        return result;
    }

    /// As described by Cooper, Harvey and Kennedy in "A Simple, Fast Dominance
    /// Algorithm".
    fn dominators(g: Graph, arena: Allocator) Allocator.Error![]const u32 {
        // 0 stands for "not known yet", which is right in the end only for
        // the blocks that block 0 dominates directly.
        const result = try arena.alloc(u32, g.position.len);
        @memset(result, 0);
        const known = try arena.alloc(bool, result.len);
        @memset(known, false);
        known[0] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (g.order[1..]) |block| {
                var new: ?u32 = null;
                for (g.predecessors[block]) |predecessor| {
                    if (!known[predecessor]) continue;
                    new = if (new) |other| g.common(result, other, predecessor) else predecessor;
                }
                if (known[block] and result[block] == new.?) continue;
                result[block] = new.?;
                known[block] = true;
                changed = true;
            }
        }
        return result;
    }

    fn common(g: Graph, dominator: []const u32, x: u32, y: u32) u32 {
        var a = x;
        var b = y;
        while (a != b) {
            while (g.position[a] > g.position[b]) a = dominator[a];
            while (g.position[b] > g.position[a]) b = dominator[b];
        }
        return a;
    }
};

/// The loops with a header: a block that dominates the others and to which
/// one of them jumps. A cycle with several entries is not one of them.
pub const Loops = struct {
    /// An inner loop comes before the one around it.
    all: []const Loop,
    /// By block: the innermost loop with it.
    of: []const ?u32,

    pub const Loop = struct {
        header: u32,
        parent: ?u32 = null,
        /// 1 for a loop that is in no other.
        depth: u32 = 1,
    };

    pub fn init(arena: Allocator, g: Graph) Allocator.Error!Loops {
        var all: std.ArrayList(Loop) = .empty;
        const of = try arena.alloc(?u32, g.position.len);
        @memset(of, null);
        var stack: std.ArrayList(u32) = .empty;
        // The header of an inner loop is behind that of the outer one.
        for (0..g.order.len) |i| {
            const header = g.order[g.order.len - 1 - i];
            for (g.predecessors[header]) |from| {
                if (g.position[from] != Graph.unreached and g.dominates(header, from)) try stack.append(arena, from);
            }
            if (stack.items.len == 0) continue;
            const loop: u32 = @intCast(all.items.len);
            try all.append(arena, .{ .header = header });
            of[header] = loop;
            // Everything from which there is a way back without the header.
            while (stack.pop()) |block| {
                var inside = block;
                if (of[block]) |inner| {
                    var outermost = inner;
                    while (all.items[outermost].parent) |parent| outermost = parent;
                    if (outermost == loop) continue;
                    all.items[outermost].parent = loop;
                    inside = all.items[outermost].header;
                } else of[block] = loop;
                for (g.predecessors[inside]) |from| {
                    if (g.position[from] != Graph.unreached) try stack.append(arena, from);
                }
            }
        }
        // A parent comes later.
        for (0..all.items.len) |i| {
            const loop = &all.items[all.items.len - 1 - i];
            if (loop.parent) |parent| loop.depth = all.items[parent].depth + 1;
        }
        return .{ .all = all.items, .of = of };
    }

    pub fn contains(loops: Loops, loop: u32, block: u32) bool {
        var inner = loops.of[block];
        while (inner) |i| : (inner = loops.all[i].parent) if (i == loop) return true;
        return false;
    }
};

test "dominators and loops of random graphs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..2000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const successors = try arena.alloc([]const u32, random.intRangeAtMost(usize, 1, 9));
        for (successors) |*all| {
            const list = try arena.alloc(u32, random.uintLessThan(usize, 4));
            for (list) |*to| to.* = random.uintLessThan(u32, @intCast(successors.len));
            all.* = list;
        }
        errdefer std.debug.print("{any}\n", .{successors});
        const g: Graph = try .init(arena, successors);
        const loops: Loops = try .init(arena, g);

        // By the definitions.
        const reached = try reachable(arena, successors, 0, null);
        for (0..successors.len) |i| {
            const a: u32 = @intCast(i);
            try std.testing.expectEqual(reached[a], g.position[a] != Graph.unreached);
            if (!reached[a]) continue;
            const without = try reachable(arena, successors, 0, a);
            var back = false;
            const inside = try arena.alloc(bool, successors.len);
            @memset(inside, false);
            inside[a] = true;
            for (0..successors.len) |j| {
                const b: u32 = @intCast(j);
                if (!reached[b]) continue;
                try std.testing.expectEqual(!without[b], g.dominates(a, b));
                if (without[b] or std.mem.findScalar(u32, successors[b], a) == null) continue;
                back = true;
                // The blocks with a way to `b` that avoids `a`.
                for (0..successors.len) |k| {
                    if (reached[k] and k != a and (try reachable(arena, successors, @intCast(k), a))[b]) inside[k] = true;
                }
            }
            const loop = for (loops.all, 0..) |loop, l| {
                if (loop.header == a) break l;
            } else null;
            try std.testing.expectEqual(back, loop != null);
            if (loop) |l| for (inside, 0..) |expected, k| {
                try std.testing.expectEqual(expected, loops.contains(@intCast(l), @intCast(k)));
            };
        }
        for (loops.all, 0..) |loop, l| {
            var depth: u32 = 0;
            for (0..loops.all.len) |other| depth += @intFromBool(loops.contains(@intCast(other), loop.header));
            try std.testing.expectEqual(depth, loop.depth);
            try std.testing.expectEqual(l, loops.of[loop.header].?);
        }
    }
}

/// The blocks to which there is a way that avoids one.
fn reachable(arena: Allocator, successors: []const []const u32, from: u32, avoided: ?u32) ![]const bool {
    const result = try arena.alloc(bool, successors.len);
    @memset(result, false);
    if (from == avoided) return result;
    result[from] = true;
    var changed = true;
    while (changed) {
        changed = false;
        for (successors, 0..) |all, i| if (result[i]) for (all) |to| {
            if (result[to] or to == avoided) continue;
            result[to] = true;
            changed = true;
        };
    }
    return result;
}
