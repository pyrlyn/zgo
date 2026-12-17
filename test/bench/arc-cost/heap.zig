//! The run-time half of ARC, reduced to what T04 has to measure: size-class
//! slabs, three ways to find an object from an interior pointer, the object
//! header, counts and an iterative drop. This is not the runtime's allocator.
//!
//! Every variant uses the same allocator and the same object placement, so a
//! difference between two variants is the cost of what differs in `Config`.

const std = @import("std");

pub const slab_shift = 16;
pub const slab_size = 1 << slab_shift;
/// Start of a slab or large span, before the first object. Only the `slab`
/// lookup reads what is stored there.
pub const slab_header = 64;
/// Links between free or dying objects are 32-bit offsets in 8-byte units.
const small_len = 16 << 30;
const range_len = 2 * small_len;

/// Slot sizes, header included. 24 and 40 exist for the 8-byte header.
pub const class_sizes = [_]u32{
    16,   24,   32,   40,   48,  64,  80,  96,   112,  128,  160,  192,  224,  256,
    320,  384,  448,  512,  640, 768, 896, 1024, 1280, 1536, 1792, 2048, 2560, 3072,
    4096, 5120, 6144, 8192,
};
pub const max_small = class_sizes[class_sizes.len - 1];
const large_tag = 255;

const Row = extern struct { size: u32 = 0, magic: u32 = 0 };

/// Indexed by the class tag of a map entry. A large span has `magic` 0, so
/// every offset in it resolves to its only object without a branch.
const rows = rows: {
    var table: [256]Row = @splat(.{});
    // Offsets are below 2^16 and sizes below 2^14, so multiplying by the
    // rounded-up reciprocal and shifting by 32 is an exact division.
    for (class_sizes, 1..) |size, tag| table[tag] = .{
        .size = size,
        .magic = @intCast(((1 << 32) + @as(u64, size) - 1) / size),
    };
    break :rows table;
};

fn classFor(size: usize) u8 {
    for (class_sizes, 0..) |class_size, class| if (size <= class_size) return @intCast(class);
    unreachable;
}

const Leaf = [1 << 16]u64;

var range: usize = 0;
/// Both maps hold `span slab number << 8 | class tag`, or 0 for "not heap".
var root: *[1 << 16]?*Leaf = undefined;
var flat: *[range_len >> slab_shift]u64 = undefined;
/// Slabs in the large span that starts at this slab.
var large_slabs: *[range_len >> slab_shift]u32 = undefined;

var lock: std.atomic.Mutex = .unlocked;
var small_cursor: usize = 0;
var large_cursor: usize = 0;
var large_free: u32 = 0;

fn map(len: usize) usize {
    const memory = std.posix.mmap(
        null,
        len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
        -1,
        0,
    ) catch |err| std.debug.panic("cannot reserve {d} bytes: {t}", .{ len, err });
    return @intFromPtr(memory.ptr);
}

/// Reserves the address range. Call once, before any thread starts.
pub fn init() void {
    if (range != 0) return;
    range = std.mem.alignForward(usize, map(range_len + slab_size), slab_size);
    root = @ptrFromInt(map(@sizeOf(@TypeOf(root.*))));
    flat = @ptrFromInt(map(@sizeOf(@TypeOf(flat.*))));
    large_slabs = @ptrFromInt(map(@sizeOf(@TypeOf(large_slabs.*))));
    small_cursor = range;
    large_cursor = range + small_len;
}

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

fn register(span: usize, slabs: usize, tag: u8) void {
    const entry = span >> slab_shift << 8 | tag;
    for (0..slabs) |i| {
        const address = span + i * slab_size;
        flat[(address - range) >> slab_shift] = entry;
        const leaf = root[address >> 32] orelse leaf: {
            const new: *Leaf = @ptrFromInt(map(@sizeOf(Leaf)));
            root[address >> 32] = new;
            break :leaf new;
        };
        leaf[address >> slab_shift & 0xffff] = entry;
    }
}

/// A new slab of a class; returns the address of its first slot.
pub fn newSlab(class: u8) usize {
    acquire();
    defer lock.unlock();
    const slab = small_cursor;
    if (slab + slab_size > range + small_len) @panic("out of small slabs");
    small_cursor += slab_size;
    @as(*Row, @ptrFromInt(slab)).* = rows[class + 1];
    register(slab, 1, class + 1);
    return slab + slab_header;
}

/// Address of a slot for `size` bytes, and whether its memory is untouched.
fn allocLarge(size: usize) struct { usize, bool } {
    const slabs = (size + slab_header + slab_size - 1) >> slab_shift;
    acquire();
    defer lock.unlock();
    var link: *u32 = &large_free;
    while (link.* != 0) {
        const slot = fromLink(link.*);
        const next: *u32 = @ptrFromInt(slot);
        if (large_slabs[(slot - range) >> slab_shift] == slabs) {
            link.* = next.*;
            return .{ slot, false };
        }
        link = next;
    }
    const span = large_cursor;
    if (span + slabs * slab_size > range + range_len) @panic("out of large spans");
    large_cursor += slabs * slab_size;
    register(span, slabs, large_tag);
    large_slabs[(span - range) >> slab_shift] = @intCast(slabs);
    return .{ span + slab_header, true };
}

fn toLink(slot: usize) u32 {
    return @intCast((slot - range) >> 3);
}

fn fromLink(link: u32) usize {
    return range + (@as(usize, link) << 3);
}

fn entryOf(slot: usize) u64 {
    return flat[(slot - range) >> slab_shift];
}

/// Usable bytes in a slot, header included.
fn slotSize(slot: usize) usize {
    const tag: u8 = @truncate(entryOf(slot));
    if (tag != large_tag) return rows[tag].size;
    return @as(usize, large_slabs[(slot - range) >> slab_shift]) * slab_size - slab_header;
}

pub const Lookup = enum { base, pagemap, flat, slab };

inline fn resolve(address: usize, entry: u64) ?usize {
    if (entry == 0) return null;
    return index(address, entry >> 8 << slab_shift, rows[@as(u8, @truncate(entry))]);
}

inline fn index(address: usize, span: usize, row: Row) usize {
    const offset: u32 = @truncate(address - span - slab_header);
    const slot = @as(u64, offset) * row.magic >> 32;
    return span + slab_header + slot * row.size;
}

/// The slot that contains an address, or null outside the heap.
pub inline fn find(comptime lookup: Lookup, address: usize) ?usize {
    switch (lookup) {
        .base => comptime unreachable,
        // PLAN.md section 6.3: two levels that cover a 48-bit address space.
        .pagemap => {
            if (address >> 48 != 0) return null;
            const leaf = root[address >> 32] orelse return null;
            return resolve(address, leaf[address >> slab_shift & 0xffff]);
        },
        // One level, because the heap is one reserved range.
        .flat => {
            const offset = address -% range;
            if (offset >= range_len) return null;
            return resolve(address, flat[offset >> slab_shift]);
        },
        // Aligned slabs that describe themselves. A large object has no
        // header in its later slabs, so it still needs a map.
        .slab => {
            if (address -% range >= small_len) return find(.flat, address);
            const slab = address & ~@as(usize, slab_size - 1);
            return index(address, slab, @as(*const Row, @ptrFromInt(slab)).*);
        },
    }
}

/// What a type descriptor holds: words per element and which are managed.
/// The elements of an array fill its slot; unused ones are zero.
const Type = struct { words: u32, pointers: u64 = 0, array: bool = false };

pub const TypeId = enum(u32) { node, link, item, pointers, words, block };

const types = [_]Type{
    .{ .words = 2, .pointers = 0b11 }, // node: left, right
    .{ .words = 2, .pointers = 0b01 }, // link: next, value
    .{ .words = 1 }, // item: value
    .{ .words = 1, .pointers = 1, .array = true }, // pointers
    .{ .words = 1, .array = true }, // words
    .{ .words = 64 }, // block
};

pub const Config = struct {
    /// `none` frees an object at its only release and counts nothing.
    /// `dynamic` tests the *local* bit of the header on every operation.
    count: enum { none, local, atomic, dynamic } = .none,
    /// Skip the atomic decrement when the count is 1: the caller holds the
    /// only reference, so no other thread can change the count.
    unique: bool = false,
    /// Read the count first and leave it alone if the object is immortal.
    immortal: bool = true,
    /// Whether the workloads place counts naively; see workloads.zig.
    naive: bool = false,
    lookup: Lookup = .base,
    /// `full` is the 16-byte header of PLAN.md section 6.1. `compact` is a
    /// 32-bit count and a 32-bit type number.
    header: enum { full, compact } = .full,
    stats: bool = false,
};

/// One thread's allocator state. It is passed around, as generated code
/// would reach it through a register, because thread-local storage costs a
/// call on macOS.
pub const Heap = struct {
    free: [class_sizes.len]u32 = @splat(0),
    next: [class_sizes.len]usize = @splat(0),
    end: [class_sizes.len]usize = @splat(0),
    /// Updated only with `Config.stats`.
    stats: Stats = .{},

    pub const Stats = struct { allocs: u64 = 0, frees: u64 = 0, counts: u64 = 0 };

    /// Address of a slot, and whether its memory is untouched.
    inline fn take(heap: *Heap, class: u8) struct { usize, bool } {
        const link = heap.free[class];
        if (link != 0) {
            const slot = fromLink(link);
            heap.free[class] = @as(*const u32, @ptrFromInt(slot)).*;
            return .{ slot, false };
        }
        if (heap.next[class] == heap.end[class]) heap.refill(class);
        const slot = heap.next[class];
        heap.next[class] += class_sizes[class];
        return .{ slot, true };
    }

    noinline fn refill(heap: *Heap, class: u8) void {
        const first = newSlab(class);
        const size = class_sizes[class];
        heap.next[class] = first;
        heap.end[class] = first + (slab_size - slab_header) / size * size;
    }

    inline fn give(heap: *Heap, slot: usize, class: u8) void {
        @as(*u32, @ptrFromInt(slot)).* = heap.free[class];
        heap.free[class] = toLink(slot);
    }

    fn giveAny(heap: *Heap, slot: usize) void {
        const tag: u8 = @truncate(entryOf(slot));
        if (tag != large_tag) return heap.give(slot, tag - 1);
        acquire();
        defer lock.unlock();
        @as(*u32, @ptrFromInt(slot)).* = large_free;
        large_free = toLink(slot);
    }
};

pub fn Rc(comptime config: Config) type {
    return struct {
        pub const naive = config.naive;

        const Count = if (config.header == .full) u64 else u32;
        const Header = extern struct {
            count: Count,
            type: if (config.header == .full) *const Type else u32,
        };
        pub const header_size = @sizeOf(Header);

        const immortal: Count = 1 << (@bitSizeOf(Count) - 1);
        const local: Count = 1 << (@bitSizeOf(Count) - 2);
        const first: Count = 1 | if (config.count == .dynamic) local else 0;

        /// The class of each fixed-size type.
        const type_class = classes: {
            var table: [types.len]u8 = undefined;
            for (types, &table) |t, *class| class.* = classFor(header_size + t.words * 8);
            break :classes table;
        };

        /// A zeroed object with one reference.
        pub inline fn alloc(heap: *Heap, comptime id: TypeId, comptime T: type) *T {
            const t = comptime types[@backingInt(id)];
            comptime std.debug.assert(!t.array and @sizeOf(T) == t.words * 8);
            const slot, const untouched = heap.take(type_class[@backingInt(id)]);
            const payload: *[t.words]u64 = @ptrFromInt(slot + header_size);
            if (!untouched) payload.* = @splat(0);
            setHeader(heap, slot, id);
            return @ptrCast(payload);
        }

        /// A zeroed array with one reference.
        pub fn allocArray(heap: *Heap, comptime id: TypeId, comptime T: type, len: usize) []T {
            comptime std.debug.assert(types[@backingInt(id)].array and @sizeOf(T) == 8);
            const size = header_size + len * 8;
            const slot, const untouched =
                if (size <= max_small) heap.take(classFor(size)) else allocLarge(size);
            const words: [*]u64 = @ptrFromInt(slot + header_size);
            // The drop visits the whole slot, so clear what is past `len` too.
            if (!untouched) @memset(words[0 .. (slotSize(slot) - header_size) / 8], 0);
            setHeader(heap, slot, id);
            return @as([*]T, @ptrCast(words))[0..len];
        }

        inline fn setHeader(heap: *Heap, slot: usize, id: TypeId) void {
            if (config.stats) heap.stats.allocs += 1;
            headerAt(slot).* = .{
                .count = first,
                .type = if (config.header == .full) &types[@backingInt(id)] else @backingInt(id),
            };
        }

        inline fn headerAt(slot: usize) *Header {
            return @ptrFromInt(slot);
        }

        inline fn headerOf(address: usize) ?*Header {
            if (config.lookup == .base) {
                // Spares a test for null after the subtraction.
                if (address <= header_size) unreachable;
                return headerAt(address - header_size);
            }
            return headerAt(find(config.lookup, address) orelse return null);
        }

        /// Marks an object as never counted.
        pub fn makeImmortal(object: anytype) void {
            headerOf(@intFromPtr(object)).?.count |= immortal;
        }

        pub fn countOf(object: anytype) Count {
            return headerOf(@intFromPtr(object)).?.count & (local - 1);
        }

        // Plain counts use monotonic loads and stores. They compile to the
        // same instructions, but LLVM does not fold a retain into the next
        // release, which would hide the cost being measured.

        pub inline fn retain(heap: *Heap, object: anytype) void {
            if (config.count == .none) return;
            const address = @intFromPtr(object);
            if (address == 0) return;
            const header = headerOf(address) orelse return;
            const old = peek(header);
            if (old & immortal != 0) return;
            if (config.stats) heap.stats.counts += 1;
            if (plain(old)) {
                @atomicStore(Count, &header.count, old + 1, .monotonic);
            } else {
                _ = @atomicRmw(Count, &header.count, .Add, 1, .monotonic);
            }
        }

        pub inline fn release(heap: *Heap, object: anytype) void {
            const address = @intFromPtr(object);
            if (address == 0) return;
            if (decrement(heap, address)) |header| drop(heap, header);
        }

        inline fn peek(header: *const Header) Count {
            if (config.count == .atomic and !config.unique and !config.immortal) return 0;
            return @atomicLoad(Count, &header.count, .monotonic);
        }

        inline fn plain(old: Count) bool {
            return switch (config.count) {
                .none => comptime unreachable,
                .local => true,
                .atomic => false,
                .dynamic => old & local != 0,
            };
        }

        /// Gives up one reference; returns the header if it was the last.
        inline fn decrement(heap: *Heap, address: usize) ?*Header {
            const header = headerOf(address) orelse return null;
            if (config.count == .none) return header;
            const old = peek(header);
            if (old & immortal != 0) return null;
            if (config.stats) heap.stats.counts += 1;
            if (plain(old)) {
                if (old & (local - 1) == 1) return header;
                @atomicStore(Count, &header.count, old - 1, .monotonic);
                return null;
            }
            if (!config.unique or old != 1) {
                if (@atomicRmw(Count, &header.count, .Sub, 1, .release) != 1) return null;
            }
            // Pairs with the release above in the threads that went before.
            _ = @atomicLoad(Count, &header.count, .acquire);
            return header;
        }

        /// Releases what a dead object refers to, then frees it. Objects that
        /// die on the way are linked through their unused counts, so the
        /// depth of a structure costs neither stack nor memory.
        noinline fn drop(heap: *Heap, dead: *Header) void {
            dead.count = 0;
            var pending = toLink(@intFromPtr(dead));
            while (pending != 0) {
                const slot = fromLink(pending);
                const header = headerAt(slot);
                pending = @intCast(header.count);
                const id = if (config.header == .full) header.type - &types[0] else header.type;
                const t = types[id];
                if (t.pointers != 0) {
                    var element: [*]const usize = @ptrFromInt(slot + header_size);
                    var left = if (t.array) (slotSize(slot) - header_size) / (t.words * 8) else 1;
                    while (left != 0) : (left -= 1) {
                        var bits = t.pointers;
                        while (bits != 0) : (bits &= bits - 1) {
                            const child = element[@ctz(bits)];
                            if (child == 0) continue;
                            const child_header = decrement(heap, child) orelse continue;
                            child_header.count = pending;
                            pending = toLink(@intFromPtr(child_header));
                        }
                        element += t.words;
                    }
                }
                if (config.stats) heap.stats.frees += 1;
                if (t.array) heap.giveAny(slot) else heap.give(slot, type_class[id]);
            }
        }
    };
}

test "every interior address resolves to its slot" {
    init();
    var heap: Heap = .{};
    inline for (.{ .pagemap, .flat, .slab }) |lookup| {
        for (class_sizes, 0..) |size, class| {
            // First, middle and last slot of a slab.
            const start = newSlab(@intCast(class));
            const count = (slab_size - slab_header) / size;
            for ([_]usize{ 0, count / 2, count - 1 }) |slot_index| {
                const slot = start + slot_index * size;
                for (slot..slot + size) |address| {
                    try std.testing.expectEqual(slot, find(lookup, address));
                }
            }
        }
        const R = Rc(.{ .count = .atomic, .lookup = lookup });
        const large = R.allocArray(&heap, .words, u64, 100_000);
        const slot = @intFromPtr(large.ptr) - R.header_size;
        for (large) |*word| try std.testing.expectEqual(slot, find(lookup, @intFromPtr(word)));
        try std.testing.expectEqual(slot, find(lookup, @intFromPtr(large.ptr) + large.len * 8 - 1));
        R.release(&heap, large.ptr);
    }
}

test "addresses outside the heap resolve to nothing" {
    init();
    var on_stack: u64 = 0;
    const outside = [_]usize{
        1,                      @intFromPtr(&on_stack), @intFromPtr(&rows),
        range - 1,              range + range_len - 1,  range + range_len,
        std.math.maxInt(usize),
    };
    for (outside) |address| {
        try std.testing.expectEqual(null, find(.pagemap, address));
        try std.testing.expectEqual(null, find(.flat, address));
        // The `slab` lookup would read the header of a slab that does not
        // exist, but only a wild pointer can lead there.
        try std.testing.expectEqual(null, find(.slab, address));
    }
}

const Link = extern struct { next: ?*Link, value: u64 };

const test_configs = [_]Config{
    .{ .count = .local, .stats = true },
    .{ .count = .atomic, .stats = true },
    .{ .count = .atomic, .unique = true, .stats = true },
    .{ .count = .atomic, .immortal = false, .stats = true },
    .{ .count = .dynamic, .stats = true },
    .{ .count = .atomic, .lookup = .pagemap, .stats = true },
    .{ .count = .atomic, .lookup = .flat, .stats = true },
    .{ .count = .atomic, .lookup = .slab, .stats = true },
    .{ .count = .local, .header = .compact, .stats = true },
    .{ .count = .atomic, .header = .compact, .stats = true },
};

test "an object lives until its last reference goes" {
    init();
    inline for (test_configs) |config| {
        const R = Rc(config);
        var heap: Heap = .{};
        const tail = R.alloc(&heap, .link, Link);
        const head = R.alloc(&heap, .link, Link);
        head.next = tail;
        R.retain(&heap, tail);
        try std.testing.expectEqual(2, R.countOf(tail));

        R.release(&heap, head);
        try std.testing.expectEqual(1, heap.stats.frees);
        try std.testing.expectEqual(1, R.countOf(tail));
        R.release(&heap, tail);
        try std.testing.expectEqual(2, heap.stats.frees);

        // Freed memory comes back zeroed.
        const again = R.alloc(&heap, .link, Link);
        try std.testing.expectEqual(tail, again);
        try std.testing.expectEqual(Link{ .next = null, .value = 0 }, again.*);

        if (!config.immortal) continue;
        R.makeImmortal(again);
        R.retain(&heap, again);
        R.release(&heap, again);
        R.release(&heap, again);
        try std.testing.expectEqual(1, R.countOf(again));
    }
}

test "an interior pointer keeps its object alive" {
    init();
    inline for (.{ .pagemap, .flat, .slab }) |lookup| {
        const R = Rc(.{ .count = .atomic, .lookup = lookup, .stats = true });
        var heap: Heap = .{};
        const link = R.alloc(&heap, .link, Link);
        R.retain(&heap, &link.value);
        R.release(&heap, link);
        try std.testing.expectEqual(0, heap.stats.frees);
        R.release(&heap, &link.value);
        try std.testing.expectEqual(1, heap.stats.frees);
    }
}

test "dropping arrays and long lists releases each reference once" {
    init();
    inline for (test_configs) |config| {
        const R = Rc(config);
        var heap: Heap = .{};
        for ([_]usize{ 1, 1000, 20_000 }) |len| {
            const array = R.allocArray(&heap, .pointers, ?*Link, len);
            const shared = R.alloc(&heap, .link, Link);
            for (array, 0..) |*element, i| {
                element.* = if (i % 2 == 0) shared else R.alloc(&heap, .link, Link);
                if (i % 2 == 0) R.retain(&heap, shared);
            }
            R.release(&heap, array.ptr);
            try std.testing.expectEqual(1, R.countOf(shared));
            R.release(&heap, shared);
        }
        // Recursion this deep would overflow the stack.
        var head: ?*Link = null;
        for (0..1_000_000) |_| {
            const link = R.alloc(&heap, .link, Link);
            link.next = head;
            head = link;
        }
        R.release(&heap, head);
        try std.testing.expectEqual(heap.stats.allocs, heap.stats.frees);
    }
}
