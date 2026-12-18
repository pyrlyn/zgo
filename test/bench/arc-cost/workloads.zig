//! The workloads of T04. `main.go` holds the same algorithms in Go, and both
//! must return the same checksum.
//!
//! `R.naive` selects where counts go:
//!
//! - naive: PLAN.md section 6.4 without an optimizer. A managed value loaded
//!   into a variable is retained if it lives across a call, a store or a loop
//!   iteration, and released after its last use.
//! - otherwise: what sections 6.5 and 8 promise to leave. Loads from a
//!   structure that the loop does not change are borrowed, and a move or a
//!   swap carries its references along.

const std = @import("std");
const heap_zig = @import("heap.zig");
const Heap = heap_zig.Heap;
const Rc = heap_zig.Rc;

pub const Random = struct {
    state: u64,

    pub inline fn next(random: *Random) u64 {
        var x = random.state;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        random.state = x;
        return x;
    }
};

/// A bounds-checked element, as Go has. The rest is built without checks.
inline fn at(slice: anytype, i: usize) @TypeOf(&slice[0]) {
    if (i >= slice.len) @trap();
    return &slice[i];
}

// Binary trees, as in the benchmarks game.

const Node = extern struct { left: ?*Node, right: ?*Node };

fn makeTree(comptime R: type, heap: *Heap, depth: u32) *Node {
    const node = R.alloc(heap, .node, Node);
    if (depth > 0) {
        // The new node holds nil, so there is nothing to release.
        node.left = makeTree(R, heap, depth - 1);
        node.right = makeTree(R, heap, depth - 1);
    }
    return node;
}

fn countTree(comptime R: type, heap: *Heap, node: *const Node) u64 {
    var count: u64 = 1;
    if (node.left) |left| {
        if (R.naive) R.retain(heap, left);
        count += countTree(R, heap, left);
        if (R.naive) R.release(heap, left);
    }
    if (node.right) |right| {
        if (R.naive) R.retain(heap, right);
        count += countTree(R, heap, right);
        if (R.naive) R.release(heap, right);
    }
    return count;
}

pub fn trees(comptime R: type, heap: *Heap, max_depth: u32) u64 {
    const long = makeTree(R, heap, max_depth);
    var sum: u64 = 0;
    var depth: u32 = 4;
    while (depth <= max_depth) : (depth += 2) {
        for (0..@as(usize, 1) << @intCast(max_depth - depth + 4)) |_| {
            const tree = makeTree(R, heap, depth);
            sum += countTree(R, heap, tree);
            R.release(heap, tree);
        }
    }
    sum += countTree(R, heap, long);
    R.release(heap, long);
    return sum;
}

// Linked-list traversal.

pub const Link = extern struct { next: ?*Link, value: u64 };

pub fn makeList(comptime R: type, heap: *Heap, len: usize) ?*Link {
    var head: ?*Link = null;
    for (0..len) |i| {
        const link = R.alloc(heap, .link, Link);
        link.* = .{ .next = head, .value = i };
        head = link;
    }
    return head;
}

pub noinline fn sumList(comptime R: type, heap: *Heap, head: ?*Link) u64 {
    var sum: u64 = 0;
    var current = head;
    if (R.naive) R.retain(heap, current);
    while (current) |link| {
        sum += link.value;
        const next = link.next;
        if (R.naive) {
            R.retain(heap, next);
            R.release(heap, link);
        }
        current = next;
    }
    return sum;
}

// Sorting a slice of pointers.

pub const Item = extern struct { key: u64 };

pub fn makeItems(comptime R: type, heap: *Heap, len: usize) []*Item {
    const items = R.allocArray(heap, .pointers, *Item, len);
    for (items) |*item| item.* = R.alloc(heap, .item, Item);
    return items;
}

pub fn shuffleKeys(items: []*Item, random: *Random) void {
    for (items) |item| item.key = random.next();
}

pub fn sort(comptime R: type, heap: *Heap, all: []*Item) void {
    var items = all;
    while (items.len > 12) {
        const pivot = at(items, (items.len - 1) / 2).*.key;
        var i: usize = 0;
        var j = items.len - 1;
        while (true) {
            while (at(items, i).*.key < pivot) i += 1;
            while (at(items, j).*.key > pivot) j -= 1;
            if (i >= j) break;
            // items[i], items[j] = items[j], items[i]
            const a = at(items, i);
            const b = at(items, j);
            const x = a.*;
            const y = b.*;
            if (R.naive) {
                R.retain(heap, x);
                R.retain(heap, y);
            }
            a.* = y;
            if (R.naive) R.release(heap, x);
            b.* = x;
            if (R.naive) R.release(heap, y);
            i += 1;
            j -= 1;
        }
        sort(R, heap, items[0 .. j + 1]);
        items = items[j + 1 ..];
    }
    for (1..@max(items.len, 1)) |i| {
        const item = at(items, i).*;
        if (R.naive) R.retain(heap, item);
        var j = i;
        while (j > 0 and item.key < at(items, j - 1).*.key) : (j -= 1) {
            // items[j] = items[j-1]
            const moved = at(items, j - 1).*;
            if (R.naive) R.retain(heap, moved);
            const old = at(items, j).*;
            at(items, j).* = moved;
            if (R.naive) R.release(heap, old);
        }
        // items[j] = item, which consumes the reference of `item`.
        const old = at(items, j).*;
        at(items, j).* = item;
        if (R.naive) R.release(heap, old);
    }
}

pub fn sortedSum(items: []*Item) u64 {
    var sum: u64 = 0;
    for (items, 0..) |item, i| {
        if (i > 0 and items[i - 1].key > item.key) @panic("not sorted");
        sum +%= item.key *% (i + 1);
    }
    return sum;
}

// A map from integers to pointers: open addressing with linear probing. The
// map is runtime code, so it moves references without counting them, and only
// its callers count.

fn Map(comptime R: type) type {
    return struct {
        const Self = @This();

        /// 0 marks a free slot.
        keys: []u64,
        values: []?*Item,
        len: usize = 0,

        fn init(heap: *Heap, capacity: usize) Self {
            return .{
                .keys = R.allocArray(heap, .words, u64, capacity),
                .values = R.allocArray(heap, .pointers, ?*Item, capacity),
            };
        }

        fn deinit(map: *Self, heap: *Heap) void {
            R.release(heap, map.keys.ptr);
            R.release(heap, map.values.ptr);
        }

        inline fn home(map: *const Self, key: u64) usize {
            return (key *% 0x9E3779B97F4A7C15 >> 32) & (map.keys.len - 1);
        }

        /// The slot of `key`, or the free slot where it belongs.
        inline fn slotOf(map: *const Self, key: u64) usize {
            var i = map.home(key);
            while (at(map.keys, i).* != key and map.keys[i] != 0) i = (i + 1) & (map.keys.len - 1);
            return i;
        }

        /// A borrowed value. Naive callers own every result, so they retain.
        fn get(map: *const Self, heap: *Heap, key: u64) ?*Item {
            const value = at(map.values, map.slotOf(key)).*;
            if (R.naive) R.retain(heap, value);
            return value;
        }

        /// Consumes the reference to `value`.
        fn put(map: *Self, heap: *Heap, key: u64, value: *Item) void {
            if (map.len * 4 >= map.keys.len * 3) map.grow(heap);
            const i = map.slotOf(key);
            const old = at(map.values, i).*;
            at(map.values, i).* = value;
            if (map.keys[i] == key) return R.release(heap, old);
            map.keys[i] = key;
            map.len += 1;
        }

        fn grow(map: *Self, heap: *Heap) void {
            var bigger: Self = .init(heap, map.keys.len * 2);
            bigger.len = map.len;
            for (map.keys, map.values) |key, *value| if (key != 0) {
                const i = bigger.slotOf(key);
                bigger.keys[i] = key;
                at(bigger.values, i).* = value.*;
                value.* = null;
            };
            map.deinit(heap);
            map.* = bigger;
        }

        fn remove(map: *Self, heap: *Heap, key: u64) void {
            const mask = map.keys.len - 1;
            var hole = map.slotOf(key);
            if (map.keys[hole] == 0) return;
            const old = at(map.values, hole).*;
            // Move later entries of the run back over the hole.
            var i = hole;
            while (true) {
                i = (i + 1) & mask;
                const moved = at(map.keys, i).*;
                if (moved == 0) break;
                if ((i -% map.home(moved)) & mask < (i -% hole) & mask) continue;
                map.keys[hole] = moved;
                at(map.values, hole).* = map.values[i];
                hole = i;
            }
            map.keys[hole] = 0;
            map.values[hole] = null;
            map.len -= 1;
            R.release(heap, old);
        }
    };
}

/// Of 8 operations on random keys, one deletes, two write a new object and
/// five read an object and update it.
pub fn maps(comptime R: type, heap: *Heap, keys: usize, operations: usize) u64 {
    var map: Map(R) = .init(heap, 16);
    defer map.deinit(heap);
    var random: Random = .{ .state = 0x9E3779B97F4A7C15 };
    var sum: u64 = 0;
    for (0..operations) |_| {
        const bits = random.next();
        const key = (bits >> 8) % keys + 1;
        switch (bits & 7) {
            0 => map.remove(heap, key),
            1, 2 => {
                const item = R.alloc(heap, .item, Item);
                item.key = key;
                map.put(heap, key, item);
            },
            else => if (map.get(heap, key)) |item| {
                sum +%= item.key;
                item.key += 1;
                if (R.naive) R.release(heap, item);
            },
        }
    }
    return sum +% map.len;
}

// One object that every thread uses, such as a configuration or a routing
// table behind an atomic.Pointer.

pub const Block = extern struct { words: [64]u64 };

pub const Sharing = enum {
    /// Load the pointer for each operation and count nothing.
    none,
    /// Load, retain, use and release for each operation.
    atomic,
    /// The same, without the test for immortal objects.
    @"atomic-unchecked",
    /// The same, with the biased counts of PLAN.md section 6.7.
    biased,
    /// Retain once and borrow for the whole loop.
    hoisted,
};

/// A count word split between the owning thread, which counts without atomic
/// instructions, and all the others. The main thread holds a reference
/// throughout, so this never has to merge the two halves.
const Biased = extern struct {
    owner: u16,
    owned: u16 = 1,
    shared: i32 = 0,

    inline fn add(biased: *Biased, thread: u16, comptime delta: i2) void {
        if (@atomicLoad(u16, &biased.owner, .monotonic) == thread) {
            const old = @atomicLoad(u16, &biased.owned, .monotonic);
            @atomicStore(u16, &biased.owned, if (delta > 0) old + 1 else old - 1, .monotonic);
        } else {
            _ = @atomicRmw(i32, &biased.shared, .Add, delta, if (delta > 0) .monotonic else .release);
        }
    }
};

const SharedRun = struct {
    published: *Block,
    biased: *Biased,
    iterations: usize,
    /// Whether to read the whole object or one word of it.
    whole: bool,
    ready: std.atomic.Value(usize) = .init(0),
    start: std.atomic.Value(bool) = .init(false),
    sum: std.atomic.Value(u64) = .init(0),

    fn worker(run: *SharedRun, comptime sharing: Sharing, thread: u16) void {
        const R = Rc(.{ .count = .atomic, .immortal = sharing != .@"atomic-unchecked" });
        var heap: Heap = .{};
        _ = run.ready.fetchAdd(1, .release);
        while (!run.start.load(.acquire)) std.atomic.spinLoopHint();

        const held = @atomicLoad(*Block, &run.published, .acquire);
        if (sharing == .hoisted) R.retain(&heap, held);
        var sum: u64 = 0;
        for (0..run.iterations) |i| {
            const block = if (sharing == .hoisted)
                held
            else
                @atomicLoad(*Block, &run.published, .acquire);
            switch (sharing) {
                .none, .hoisted => {},
                .atomic, .@"atomic-unchecked" => R.retain(&heap, block),
                .biased => run.biased.add(thread, 1),
            }
            if (run.whole) {
                for (&block.words) |*word| sum +%= @atomicLoad(u64, word, .monotonic);
            } else {
                sum +%= @atomicLoad(u64, &block.words[i % 64], .monotonic);
            }
            switch (sharing) {
                .none, .hoisted => {},
                .atomic, .@"atomic-unchecked" => R.release(&heap, block),
                .biased => run.biased.add(thread, -1),
            }
        }
        if (sharing == .hoisted) R.release(&heap, held);
        _ = run.sum.fetchAdd(sum, .monotonic);
    }
};

pub fn shared(
    comptime sharing: Sharing,
    threads: usize,
    iterations: usize,
    whole: bool,
    context: anytype,
    comptime started: fn (@TypeOf(context)) void,
) !u64 {
    var workers: [256]std.Thread = undefined;
    if (threads > workers.len) return error.TooManyThreads;
    const R = Rc(.{ .count = .atomic });
    var heap: Heap = .{};
    const block = R.alloc(&heap, .block, Block);
    for (&block.words, 0..) |*word, i| word.* = i;
    // Biased counts replace the count word of the same header.
    const biased: *Biased = @ptrFromInt(@intFromPtr(block) - R.header_size);
    if (sharing == .biased) biased.* = .{ .owner = 0 };

    var run: SharedRun = .{
        .published = block,
        .biased = biased,
        .iterations = iterations,
        .whole = whole,
    };
    for (workers[0..threads], 0..) |*worker, i| {
        worker.* = try .spawn(.{}, SharedRun.worker, .{ &run, sharing, @as(u16, @intCast(i)) });
    }
    while (run.ready.load(.acquire) != threads) std.atomic.spinLoopHint();
    started(context);
    run.start.store(true, .release);
    for (workers[0..threads]) |worker| worker.join();

    if (sharing == .biased) {
        if (biased.owned != 1 or biased.shared != 0) @panic("unbalanced counts");
    } else {
        if (R.countOf(block) != 1) @panic("unbalanced counts");
        R.release(&heap, block);
    }
    return run.sum.load(.monotonic);
}

// Single operations.

/// Retains and releases the objects of a small array, all in the L1 cache.
pub noinline fn pairs(comptime R: type, heap: *Heap, objects: []*Item, count: usize) void {
    for (0..count / objects.len) |_| {
        for (objects) |object| {
            R.retain(heap, object);
            R.release(heap, object);
        }
    }
}

pub fn biasedPairs(objects: []*Item, thread: u16, count: usize) void {
    for (objects) |object| {
        const biased: *Biased = @ptrFromInt(@intFromPtr(object) - 16);
        biased.* = .{ .owner = 0 };
    }
    for (0..count / objects.len) |_| {
        for (objects) |object| {
            const biased: *Biased = @ptrFromInt(@intFromPtr(object) - 16);
            biased.add(thread, 1);
            biased.add(thread, -1);
        }
    }
}

/// Random addresses inside slots of random classes, spread over `slabs` slabs.
pub fn interiorPointers(buffer: []usize, slabs: []struct { usize, u8 }) void {
    var random: Random = .{ .state = 0x2545F4914F6CDD1D };
    for (slabs) |*slab| {
        const class: u8 = @intCast((random.next() >> 8) % heap_zig.class_sizes.len);
        slab.* = .{ heap_zig.newSlab(class), class };
    }
    for (buffer) |*pointer| {
        const start, const class = slabs[(random.next() >> 8) % slabs.len];
        const size = heap_zig.class_sizes[class];
        const used = (heap_zig.slab_size - heap_zig.slab_header) / size * size;
        pointer.* = start + (random.next() >> 8) % used;
    }
}

pub noinline fn resolveAll(comptime lookup: heap_zig.Lookup, pointers: []const usize) u64 {
    var sum: u64 = 0;
    for (pointers) |pointer| sum +%= heap_zig.find(lookup, pointer) orelse 0;
    return sum;
}

/// Each lookup waits for the one before it, as when following a list.
pub noinline fn resolveChain(comptime lookup: heap_zig.Lookup, pointers: []const usize) u64 {
    var sum: u64 = 0;
    var previous: usize = 0;
    for (pointers) |pointer| {
        // Slots are aligned, so this adds 0, which the compiler cannot know.
        const slot = heap_zig.find(lookup, pointer + (previous & 1)) orelse 0;
        sum +%= slot;
        previous = slot;
    }
    return sum;
}

test "every variant gives the same result and frees everything" {
    heap_zig.init();
    const configs = [_]heap_zig.Config{
        .{},
        .{ .count = .local },
        .{ .count = .atomic },
        .{ .count = .atomic, .unique = true },
        .{ .count = .local, .naive = true },
        .{ .count = .atomic, .naive = true },
        .{ .count = .dynamic, .naive = true },
        .{ .count = .atomic, .naive = true, .lookup = .pagemap },
        .{ .count = .atomic, .naive = true, .lookup = .flat },
        .{ .count = .atomic, .naive = true, .lookup = .slab },
        .{ .count = .atomic, .naive = true, .header = .compact },
    };
    var expected: ?[4]u64 = null;
    inline for (configs) |base| {
        const R = Rc(comptime config: {
            var config = base;
            config.stats = true;
            break :config config;
        });
        var heap: Heap = .{};
        var random: Random = .{ .state = 1 };

        const list = makeList(R, &heap, 1000);
        const items = makeItems(R, &heap, 5000);
        shuffleKeys(items, &random);
        sort(R, &heap, items);
        const results = [_]u64{
            trees(R, &heap, 8),
            sumList(R, &heap, list),
            sortedSum(items),
            maps(R, &heap, 1000, 50_000),
        };
        R.release(&heap, list);
        R.release(&heap, items.ptr);

        if (expected) |e| try std.testing.expectEqual(e, results) else expected = results;
        try std.testing.expectEqual(heap.stats.allocs, heap.stats.frees);
    }
    try std.testing.expectEqual(1000 * 999 / 2, expected.?[1]);
}

test "threads that share an object leave its count balanced" {
    heap_zig.init();
    const Nothing = struct {
        fn started(_: void) void {}
    };
    inline for (comptime std.enums.values(Sharing)) |sharing| {
        const sum = try shared(sharing, 4, 6400, false, {}, Nothing.started);
        try std.testing.expectEqual(4 * 100 * (64 * 63 / 2), sum);
    }
}

test "more threads than the workload has room for are refused" {
    heap_zig.init();
    const Nothing = struct {
        fn started(_: void) void {}
    };
    try std.testing.expectError(error.TooManyThreads, shared(.none, 257, 1, false, {}, Nothing.started));
}

test "lookups agree on random interior pointers" {
    heap_zig.init();
    const gpa = std.testing.allocator;
    const pointers = try gpa.alloc(usize, 10_000);
    defer gpa.free(pointers);
    var slabs: [100]struct { usize, u8 } = undefined;
    interiorPointers(pointers, &slabs);
    const expected = resolveAll(.pagemap, pointers);
    inline for (.{ .pagemap, .flat, .slab }) |lookup| {
        try std.testing.expectEqual(expected, resolveAll(lookup, pointers));
        try std.testing.expectEqual(expected, resolveChain(lookup, pointers));
    }
}
