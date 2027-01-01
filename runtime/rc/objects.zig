//! Counts of references, and what happens to an object that has none left.
//! docs/arc.md#Counts describes it.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
const abi = @import("../abi.zig");
const heap = @import("../alloc/heap.zig");
const assert = std.debug.assert;
const testing = std.testing;
const Header = abi.Header;
const Type = abi.Type;

/// Whether this is the runtime of `zgo build -rcdebug`.
pub const has_checks = @hasDecl(root, "checks_references");
pub const debug = if (has_checks) @import("debug.zig") else struct {};
/// What comes before the header of an object.
const size_in_front = if (has_checks) debug.size_in_front else 0;

/// Of the object that an address lies in. Null outside of the heap, where
/// nothing counts references.
fn headerOf(address: usize) ?*Header {
    return @ptrFromInt((heap.find(address) orelse return null) + size_in_front);
}

/// Up to the end of the slot. There can be less for values.
fn sizeOf(header: *Header) usize {
    return heap.sizeAt(@intFromPtr(header) - size_in_front) - size_in_front - @sizeOf(Header);
}

/// Stops the program if these bytes are on the heap, but not in one object. Only for
/// `-rcdebug`.
pub fn check(address: usize, size: u64) void {
    if (!has_checks or size == 0) return;
    debug.check(headerOf(address) orelse return, address, size);
}

/// How many references `retain` has added, for tests. A test program asks for
/// it with a declaration in its root.
pub var added: u64 = 0;
const counts_added = builtin.is_test or @hasDecl(root, "counts_added_references");

/// Adds `n` references to the object that the address lies in. The caller has one,
/// or something else that keeps the object alive.
pub fn retain(address: usize, n: u64) void {
    const header = headerOf(address) orelse return;
    if (has_checks) {
        debug.lock();
        debug.retain(header, address, n);
    }
    defer if (has_checks) debug.unlock();
    const old = @atomicRmw(u64, &header.count, .Add, n, .monotonic);
    assert(old > 0);
    if (counts_added) _ = @atomicRmw(u64, &added, .Add, n, .monotonic);
}

/// Whether the caller has the only reference to an object on the heap, so that
/// nobody else can find what is in it.
pub fn isUnique(address: usize) bool {
    const header = headerOf(address) orelse return false;
    // What others did before they removed their references is visible then.
    return @atomicLoad(u64, &header.count, .acquire) == 1;
}

/// Whether that was the last reference.
fn removeReference(header: *Header, address: usize) bool {
    if (has_checks) {
        debug.lock();
        debug.release(header, address);
    }
    defer if (has_checks) debug.unlock();
    // Nobody else can add one to the only one there is. This also makes what other
    // threads did before they removed theirs visible.
    if (@atomicLoad(u64, &header.count, .acquire) == 1) return true;
    const old = @atomicRmw(u64, &header.count, .Sub, 1, .release);
    assert(old > 0);
    if (old > 1) return false;
    _ = @atomicLoad(u64, &header.count, .acquire);
    return true;
}

/// Makes objects and frees them. Only one thread may use it at a time, and it has
/// to stay where it is.
pub const Objects = struct {
    cache: heap.Cache = .{},
    /// Objects without references, of which nothing is released yet. The count has
    /// the address of the next one.
    dead: ?*Header = null,
    /// The one that has a part of its references left, and those.
    current: ?*Header = null,
    references: Type.References = undefined,
    is_draining: bool = false,
    /// How many references and objects one `release` may look at. Allocations do
    /// the rest.
    budget: u64 = default_budget,
    /// The objects that this made, without those that it freed. Another one can have
    /// made them, so only the sum of all says something.
    live: i64 = 0,

    pub const default_budget = 10_000;

    /// A new object with one reference, and at least one byte for values of the type.
    /// They are zero, and so is the rest of its slot if there can be references.
    /// Null if the system has no memory.
    pub fn allocate(o: *Objects, t: *const Type, size: u64) ?[*]u8 {
        // Otherwise the address would be behind the object.
        assert(size > 0);
        const has_references = t.pointer_bytes > 0;
        // At least as much as the new object can add to it some day.
        if (o.current != null) o.drain(100 + if (has_references) 2 * (size / abi.word) else 0);
        const len = size_in_front + @sizeOf(Header) + size;
        const memory = o.cache.allocate(len) orelse return null;
        const bytes: [*]u8 = @ptrFromInt(memory.address);
        if (has_checks) debug.open(memory.address);
        if (!memory.is_zero) @memset(bytes[0..if (has_references) heap.sizeAt(memory.address) else len], 0);
        const header: *Header = @ptrCast(@alignCast(bytes + size_in_front));
        header.* = .{ .count = 1, .type = t };
        if (has_checks) debug.add(header, size);
        o.live += 1;
        return bytes + size_in_front + @sizeOf(Header);
    }

    /// Removes one reference to the object that the address lies in. Without any,
    /// the object is freed, and what it refers to is released.
    pub fn release(o: *Objects, address: usize) void {
        const header = headerOf(address) orelse return;
        if (!removeReference(header, address)) return;
        if (header.type.pointer_bytes == 0 and header.type.drop == null) return o.free(header);
        header.count = @intFromPtr(o.dead);
        o.dead = header;
        if (!o.is_draining) o.drain(o.budget);
    }

    /// Frees an object to which the caller has the only reference. What the object refers
    /// to belongs to others now.
    pub fn discard(o: *Objects, address: usize) void {
        const header = headerOf(address).?;
        const is_last = removeReference(header, address);
        assert(is_last);
        o.free(header);
    }

    /// Releases what dead objects refer to and frees them, one after the other, so
    /// that a long list needs no stack. It stops when it has looked at `limit`
    /// references and objects. `current` says whether something is left.
    fn drain(o: *Objects, limit: u64) void {
        o.is_draining = true;
        defer o.is_draining = false;
        var left = limit;
        while (true) {
            const header = o.current orelse next: {
                const header = o.dead orelse return;
                o.dead = @ptrFromInt(header.count);
                if (header.type.drop) |drop| drop(@ptrCast(@as([*]Header, @ptrCast(header)) + 1));
                // The object can be shorter than its slot, but then the rest is zero.
                o.references = header.type.references(sizeOf(header));
                o.current = header;
                break :next header;
            };
            const values = @intFromPtr(header) + @sizeOf(Header);
            while (true) {
                if (left == 0) return;
                left -= 1;
                const offset = o.references.next() orelse break;
                o.release(@as(*const usize, @ptrFromInt(values + offset)).*);
            }
            o.current = null;
            o.free(header);
        }
    }

    /// Does a part of what is left. False if nothing was.
    pub fn doSome(o: *Objects) bool {
        if (o.current == null) return false;
        o.drain(o.budget);
        return true;
    }

    /// Does all that is left.
    pub fn finish(o: *Objects) void {
        o.drain(std.math.maxInt(u64));
    }

    fn free(o: *Objects, header: *Header) void {
        o.live -= 1;
        if (has_checks) {
            debug.bury(header);
            while (debug.exhume()) |object| o.cache.free(object);
        } else o.cache.free(@intFromPtr(header));
    }
};

/// A type for tests, with a character for each word: `r` is a reference.
pub fn testType(comptime words: []const u8) *const Type {
    comptime var pointers: [(words.len + 7) / 8]u8 = @splat(0);
    comptime var pointer_words = 0;
    inline for (words, 0..) |word, i| if (word == 'r') {
        pointers[i / 8] |= 1 << i % 8;
        pointer_words = i + 1;
    };
    const constant = pointers;
    return comptime &.{
        .size = words.len * abi.word,
        .unit = words.len * abi.word,
        .pointer_bytes = pointer_words * abi.word,
        .pointers = &constant,
        .hash = 0,
        .alignment = 8,
        .kind = .@"struct",
        .flags = .{},
        .drop = null,
        .comparison = null,
        .parts = .{},
        .name = .{},
        .package = .{},
        .methods = .{},
        .reflection = null,
    };
}

const Node = extern struct { next: ?*Node = null, number: u64 = 0 };

fn makeList(o: *Objects, len: usize) *Node {
    var first: ?*Node = null;
    for (0..len) |_| {
        const node: *Node = @ptrCast(@alignCast(o.allocate(testType("r-"), @sizeOf(Node)).?));
        node.next = first;
        first = node;
    }
    return first.?;
}

test "a long list needs no stack" {
    // ThreadSanitizer would need gigabytes for the long one.
    const len = if (@import("builtin").sanitize_thread) 100_000 else 10_000_000;
    var o: Objects = .{ .budget = std.math.maxInt(u64) };
    const list = makeList(&o, len);
    try testing.expectEqual(len, o.live);
    // Far less than a byte of stack for each object. On Linux the stack also has the
    // thread's variables, and with them 256 KiB for the handler of signals.
    const thread: std.Thread = try .spawn(.{ .stack_size = 1 << 20 }, Objects.release, .{ &o, @intFromPtr(list) });
    thread.join();
    try testing.expectEqual(0, o.live);
}

test "one release does not free everything at once" {
    var o: Objects = .{ .budget = 100 };
    // Each has a reference, and its end.
    o.release(@intFromPtr(makeList(&o, 1000)));
    try testing.expectEqual(950, o.live);
    // More garbage goes in front of the rest.
    o.release(@intFromPtr(makeList(&o, 1)));
    try testing.expect(o.current != null);
    while (o.live > 0) {
        const before = o.live;
        o.release(@intFromPtr(o.allocate(testType("-"), 8).?));
        try testing.expect(o.live < before);
    }

    // One object can have a lot of references, too.
    const len = 1000;
    const array: *[len]usize = @ptrCast(@alignCast(o.allocate(testType("r"), len * 8).?));
    for (array) |*item| item.* = @intFromPtr(o.allocate(testType("-"), 8).?);
    o.release(@intFromPtr(array));
    try testing.expectEqual(1 + len - 100, o.live);
    // An allocation does as much as the garbage of its size will need, so a program
    // that goes on like this keeps up.
    const next = o.allocate(testType("r"), len * 8).?;
    try testing.expectEqual(1, o.live);
    o.release(@intFromPtr(next));
    o.finish();
    try testing.expectEqual(0, o.live);
}

test "an object releases its references and nothing else" {
    var o: Objects = .{};
    // A struct with a string, a slice, an interface, and the closure of a function
    // with a captured pointer: `{F, X0}`.
    const t = testType("r-" ++ "r--" ++ "-r" ++ "r");
    const closure: *[2]usize = @ptrCast(@alignCast(o.allocate(testType("-r"), 16).?));
    // The word in front of the captured pointer is the address of an object here,
    // and so are the other words that are no references.
    const other = @intFromPtr(o.allocate(testType("--"), 16).?);
    closure.* = .{ other, @intFromPtr(o.allocate(testType("-"), 8).?) };
    const text = @intFromPtr(o.allocate(testType("-"), 100).?);
    const items = @intFromPtr(o.allocate(testType("-"), 40_000).?);
    const boxed = @intFromPtr(o.allocate(testType("-"), 8).?);
    // The first has the string in the middle of its object, the second has a
    // constant one, and the third is zero.
    var constant: u64 = 0;
    const values: *[3][8]usize = @ptrCast(@alignCast(o.allocate(t, 3 * t.size).?));
    values[0] = .{ text + 50, other, items, other, other, other, boxed, @intFromPtr(closure) };
    values[1] = .{ @intFromPtr(&constant), other, items + 8000, other, other, other, 0, 0 };
    retain(items, 1);
    retain(text + 99, 2);
    try testing.expectEqual(7, o.live);
    o.release(@intFromPtr(&values[2]));
    // Those have more references.
    try testing.expectEqual(2, o.live);
    o.release(text);
    try testing.expectEqual(2, o.live);
    o.release(text + 1);
    try testing.expectEqual(1, o.live);
    try testing.expectEqual(1, headerOf(other).?.count);
    o.release(other + 15);
    try testing.expectEqual(0, o.live);
    // These have no object.
    retain(0, 1);
    o.release(0);
    retain(@intFromPtr(&constant), 1);
    o.release(@intFromPtr(&constant));
}

test "the memory behind the values of a used slot" {
    var o: Objects = .{};
    const other = @intFromPtr(o.allocate(testType("-"), 8).?);
    // The slot is larger than both objects.
    const first: *[10]usize = @ptrCast(@alignCast(o.allocate(testType("-"), 9 * 8 + 1).?));
    const slot = heap.sizeAt(@intFromPtr(headerOf(@intFromPtr(first)).?));
    try testing.expect(slot > 16 + 9 * 8);
    @memset(first, other);
    o.release(@intFromPtr(first));
    const second = o.allocate(testType("rrr"), 9 * 8).?;
    try testing.expectEqual(@intFromPtr(first), @intFromPtr(second));
    o.release(@intFromPtr(second));
    try testing.expectEqual(1, headerOf(other).?.count);
    o.release(other);
    try testing.expectEqual(0, o.live);
}

test "a type can release more than the bitmap has" {
    const State = struct {
        var o: Objects = .{};

        /// The first word is the address of a list, but not in the bitmap.
        fn drop(object: *anyopaque) callconv(.c) void {
            o.release(@as(*usize, @ptrCast(@alignCast(object))).*);
        }
    };
    const o = &State.o;
    inline for (.{ "--", "-r" }) |words| {
        var t = testType(words).*;
        t.drop = &State.drop;
        const object: *[2]usize = @ptrCast(@alignCast(o.allocate(&t, 16).?));
        object[0] = @intFromPtr(makeList(o, 1000));
        if (t.pointer_bytes > 0) object[1] = @intFromPtr(makeList(o, 1000));
        o.release(@intFromPtr(object));
        try testing.expectEqual(0, o.live);
    }
}

/// Threads share objects that refer to each other. ThreadSanitizer also runs it.
const Stress = struct {
    all: [8]Objects = @splat(.{ .budget = 20 }),
    /// Each has a reference.
    shared: [16]usize = @splat(0),
    failed: bool = false,

    const Object = extern struct { references: [2]usize, address: usize };

    fn run(stress: *Stress, thread: usize) void {
        var prng: std.Random.DefaultPrng = .init(testing.random_seed +% thread);
        const random = prng.random();
        const o = &stress.all[thread];
        var own: [4]usize = @splat(0);
        for (0..50_000) |_| {
            const mine = &own[random.uintLessThan(usize, own.len)];
            switch (random.uintLessThan(u8, 4)) {
                0 => {
                    const object: *Object = @ptrCast(@alignCast(o.allocate(testType("rr-"), @sizeOf(Object)).?));
                    // It takes one reference over, and adds one to the other.
                    const other = own[random.uintLessThan(usize, own.len)];
                    retain(other, 1);
                    object.* = .{ .references = .{ mine.*, other }, .address = @intFromPtr(object) };
                    mine.* = @intFromPtr(object);
                },
                1 => mine.* = @atomicRmw(usize, &stress.shared[random.uintLessThan(usize, stress.shared.len)], .Xchg, mine.*, .acq_rel),
                2 => {
                    retain(mine.*, 2);
                    o.release(mine.*);
                    o.release(mine.*);
                },
                else => {
                    // Without this, all objects would stay in ever longer lists.
                    o.release(mine.*);
                    mine.* = 0;
                },
            }
            if (mine.* == 0) continue;
            const object: *const Object = @ptrFromInt(mine.*);
            if (object.address != mine.*) @atomicStore(bool, &stress.failed, true, .monotonic);
        }
        for (own) |address| o.release(address);
    }
};

test "threads count the references to one object" {
    const stress = try testing.allocator.create(Stress);
    defer testing.allocator.destroy(stress);
    stress.* = .{};
    var threads: [stress.all.len]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try .spawn(.{}, Stress.run, .{ stress, i });
    for (threads) |thread| thread.join();
    try testing.expect(!stress.failed);
    for (stress.shared) |address| stress.all[0].release(address);
    var live: i64 = 0;
    for (&stress.all) |*o| {
        o.finish();
        live += o.live;
    }
    try testing.expectEqual(0, live);
}
