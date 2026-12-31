//! Workloads of T19: how fast objects come and go. `main.go` has the same in Go.

const std = @import("std");
const runtime_heap = @import("runtime_heap");
const spike = @import("heap.zig");
const Random = @import("workloads.zig").Random;

/// The allocators to compare. Each gives zeroed objects behind a header of 16 bytes.
pub const Allocator = enum {
    /// What T19 has added to the runtime.
    heap,
    /// The allocator of T04.
    none,
    /// Zig's, which the runtime had before.
    smp,

    fn State(allocator: Allocator) type {
        return switch (allocator) {
            .heap => runtime_heap.Cache,
            .none => spike.Heap,
            .smp => struct {},
        };
    }

    inline fn make(comptime allocator: Allocator, state: *allocator.State(), words: usize) [*]u64 {
        const bytes = (words + 2) * 8;
        const slot: [*]u64 = switch (allocator) {
            .none => return Spike.allocArray(state, .words, u64, words).ptr,
            .heap => slot: {
                const memory = state.allocate(bytes).?;
                const slot: [*]u64 = @ptrFromInt(memory.address);
                if (!memory.is_zero) @memset(slot[0 .. words + 2], 0);
                break :slot slot;
            },
            .smp => slot: {
                const slot = std.heap.smp_allocator.alloc(u64, words + 2) catch unreachable;
                @memset(slot, 0);
                break :slot slot.ptr;
            },
        };
        slot[0] = 1;
        slot[1] = words;
        return slot + 2;
    }

    inline fn free(comptime allocator: Allocator, state: *allocator.State(), object: [*]u64) void {
        switch (allocator) {
            .none => Spike.release(state, object),
            .heap => state.free(@intFromPtr(object - 2)),
            .smp => std.heap.smp_allocator.free((object - 2)[0 .. (object - 1)[0] + 2]),
        }
    }
};

const Spike = spike.Rc(.{});

/// Replaces random objects of `live` ones. A random size has at most `max_words`.
pub fn replace(comptime allocator: Allocator, live: usize, max_words: usize, operations: usize) !u64 {
    const objects = try std.heap.page_allocator.alloc(?[*]u64, live);
    @memset(objects, null);
    var state: allocator.State() = .{};
    var random: Random = .{ .state = 1 };
    var sum: u64 = 0;
    for (0..operations) |_| {
        const number = random.next();
        const place = &objects[(number >> 32) * live >> 32];
        if (place.*) |old| {
            sum +%= old[0];
            allocator.free(&state, old);
        }
        const object = allocator.make(&state, 1 + ((number & 0xffff) * max_words >> 16));
        object[0] = number;
        place.* = object;
    }
    return sum;
}

/// A ring between two threads.
const Ring = struct {
    places: [1024][*]u64 = undefined,
    put: usize align(std.atomic.cache_line) = 0,
    got: usize align(std.atomic.cache_line) = 0,

    fn wait(position: *usize, other: usize, comptime distance: usize) void {
        while (@atomicLoad(usize, position, .acquire) +% distance == other) std.Thread.yield() catch {};
    }

    fn produce(ring: *Ring, comptime allocator: Allocator, state: *allocator.State(), count: usize) void {
        var random: Random = .{ .state = 1 };
        for (0..count) |i| {
            const number = random.next();
            const object = allocator.make(state, 1 + (number & 7));
            object[0] = number;
            wait(&ring.got, i, ring.places.len);
            ring.places[i % ring.places.len] = object;
            @atomicStore(usize, &ring.put, i + 1, .release);
        }
    }

    fn consume(ring: *Ring, comptime allocator: Allocator, state: *allocator.State(), count: usize, total: *u64) void {
        var sum: u64 = 0;
        for (0..count) |i| {
            wait(&ring.put, i, 0);
            const object = ring.places[i % ring.places.len];
            @atomicStore(usize, &ring.got, i + 1, .release);
            sum +%= object[0];
            allocator.free(state, object);
        }
        _ = @atomicRmw(u64, total, .Add, sum, .monotonic);
    }
};

/// In each of `pairs`, one thread allocates objects of up to 64 bytes and another frees them.
pub fn pass(comptime allocator: Allocator, pairs: usize, objects: usize) !u64 {
    const Pair = struct {
        ring: Ring = .{},
        states: [2]allocator.State() = @splat(.{}),
        threads: [2]std.Thread = undefined,
    };
    const all = try std.heap.page_allocator.alloc(Pair, pairs);
    var sum: u64 = 0;
    for (all) |*pair| {
        pair.* = .{};
        pair.threads = .{
            try .spawn(.{}, Ring.produce, .{ &pair.ring, allocator, &pair.states[0], objects }),
            try .spawn(.{}, Ring.consume, .{ &pair.ring, allocator, &pair.states[1], objects, &sum }),
        };
    }
    for (all) |pair| for (pair.threads) |thread| thread.join();
    return sum;
}
