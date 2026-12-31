//! Memory for objects, and the object of any address inside one.
//!
//! Memory comes in pages. A span is one page or several: with slots of one size
//! class, or with a single large object. `docs/heap.md` explains the design.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const is_darwin = builtin.target.os.tag.isDarwin();

pub const page_shift = 16;
pub const page_size = 1 << page_shift;

/// Larger objects have a span of their own.
pub const max_small = 32 << 10;
/// The largest slot of which a single page holds enough.
const max_in_page = 8 << 10;
const pages_for_larger = 4;

/// Free memory goes back to the system after so many nanoseconds.
const idle_time = std.time.ns_per_s;
/// What the heap asks the system for, in pages. Only what is used takes memory.
const growth = (64 << 20) >> page_shift;

// Size classes.

const class_count = classOf(max_small) + 1;
/// Up to 64 bytes, each multiple of 8 but the first has a class.
const linear_classes = 7;

/// Of a size from 1 to `max_small`. The slots of the class are at most 25% larger,
/// or 8 bytes.
fn classOf(size: usize) u8 {
    assert(size > 0 and size <= max_small);
    if (size <= 16) return 0;
    if (size <= 64) return @intCast((size + 7) / 8 - 2);
    // Four classes between a power of two and the next.
    const last = size - 1;
    const top = std.math.log2_int(usize, last);
    return @intCast(linear_classes + (top - 6) * 4 + (last >> (top - 2) & 3));
}

fn sizeOf(class: u8) u32 {
    if (class < linear_classes) return (@as(u32, class) + 2) * 8;
    const step = class - linear_classes;
    return (@as(u32, step % 4) + 5) << @intCast(step / 4 + 4);
}

fn pagesOf(class: u8) u32 {
    return if (sizeOf(class) <= max_in_page) 1 else pages_for_larger;
}

/// Slots of a class, for `find`.
const Row = struct {
    size: u32 = 0,
    /// The reciprocal of `size` times 2^`magic_shift`, rounded up. An offset is
    /// below 2^18 and a size at most 2^15, so the error is too small to matter.
    magic: u32 = 0,
};
const magic_shift = 35;

const large_tag = 255;

/// By the tag of an entry, which is a class plus 1. All offsets in a large span
/// lead to its start without a branch, because `magic` is 0.
const rows: [256]Row = rows: {
    @setEvalBranchQuota(10_000);
    var table: [256]Row = @splat(.{});
    for (0..class_count) |class| {
        const size = sizeOf(class);
        table[class + 1] = .{ .size = size, .magic = @intCast(((@as(u64, 1) << magic_shift) + size - 1) / size) };
    }
    break :rows table;
};

// The page map.

const leaf_len = 1 << 16;

/// Of 4 GiB of addresses. The system gives it memory where something is written.
const Leaf = struct {
    /// The number of the first page in the span and the tag, or 0 if the page
    /// has no objects.
    entries: [leaf_len]u64,
    pages: [leaf_len]Page,
};

/// By bits 32 to 47 of an address. A leaf stays once it is there.
var root: [1 << 16]?*Leaf = @splat(null);

// The loads need no order. Whoever has the address of an object has got it from
// the thread that has allocated it, and an address outside of the heap leads to 0
// whether or not a leaf is seen that another thread has just made.

fn leafOf(address: usize) ?*Leaf {
    if (address >> 48 != 0) return null;
    return @atomicLoad(?*Leaf, &root[address >> 32], .monotonic);
}

fn entryOf(address: usize) u64 {
    const leaf = leafOf(address) orelse return 0;
    return @atomicLoad(u64, &leaf.entries[address >> page_shift & (leaf_len - 1)], .monotonic);
}

fn setEntries(span: *const Page, entry: u64) void {
    for (0..span.pages) |i| {
        const address = span.start + i * page_size;
        @atomicStore(u64, &leafOf(address).?.entries[address >> page_shift & (leaf_len - 1)], entry, .monotonic);
    }
}

/// The start of the object that an address lies in, or null outside of the heap.
pub inline fn find(address: usize) ?usize {
    const entry = entryOf(address);
    if (entry == 0) return null;
    const start = startOf(entry);
    const row = rows[@as(u8, @truncate(entry))];
    return start + ((address - start) * row.magic >> magic_shift) * row.size;
}

inline fn startOf(entry: u64) usize {
    return entry >> 8 << page_shift;
}

/// What the object at this address, which `find` has returned, can use.
pub fn sizeAt(object: usize) usize {
    const entry = entryOf(object);
    const tag: u8 = @truncate(entry);
    return if (tag == large_tag) pageAt(object).pages * page_size else rows[tag].size;
}

/// The description of a page in a leaf that exists.
fn pageAt(address: usize) *Page {
    return &leafOf(address).?.pages[address >> page_shift & (leaf_len - 1)];
}

/// Like `pageAt`, if the heap has ever had the page.
fn knownPageAt(address: usize) ?*Page {
    const leaf = leafOf(address) orelse return null;
    return &leaf.pages[address >> page_shift & (leaf_len - 1)];
}

/// A freed slot has the address of the next one.
const Slot = struct { next: ?*Slot };

/// What the heap knows about a page. Only that of the first page of a span is
/// used, and of a free span also that of the last.
const Page = struct {
    /// Threads that own neighbours do not disturb each other.
    start: usize align(std.atomic.cache_line),
    state: enum(u8) { unknown, used, dirty, returned },
    /// Whether the memory is zero, except for the slots before `next`.
    is_zero: bool,
    class: u8,
    /// In the span.
    pages: u32,

    // For a span with slots. Only the owner uses these.
    owner: *Cache,
    free: ?*Slot,
    /// The first slot that was never used, and where the slots end.
    next: usize,
    limit: usize,
    /// Slots that have objects.
    used: u32,

    /// In a list of `Cache.partial`, or of `Spans`.
    node: std.DoublyLinkedList.Node,

    // For a free span.
    freed_at: u64,
    /// In `Central.dirty_by_age`.
    age_node: std.DoublyLinkedList.Node,

    fn isFull(page: *const Page) bool {
        return page.free == null and page.next == page.limit;
    }

    fn ofNode(node: *std.DoublyLinkedList.Node) *Page {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn end(span: *const Page) usize {
        return span.start + @as(usize, span.pages) * page_size;
    }
};

pub const Memory = struct {
    address: usize,
    /// Whether all of it is zero already.
    is_zero: bool,
};

/// Allocates without locks. Only one thread may use it at a time. It has to stay
/// where it is, because its spans refer to it.
pub const Cache = struct {
    /// Where the next object of a class comes from. Such a span is not in `partial`.
    current: [class_count]*Page = @splat(&full),
    /// Other spans that have room.
    partial: [class_count]std.DoublyLinkedList = @splat(.{}),
    /// Objects that others have freed. They only add to it, and only the owner
    /// takes all of it, so no address can come back in between.
    remote: ?*Slot align(std.atomic.cache_line) = null,

    /// Makes room for `size` bytes, or returns null if the system has none. An
    /// address is a multiple of 8, and of 16 if the size is.
    pub inline fn allocate(cache: *Cache, size: usize) ?Memory {
        if (size > max_small) return allocateLarge(size);
        const class = classOf(size);
        return take(cache.current[class]) orelse cache.refill(class);
    }

    inline fn take(page: *Page) ?Memory {
        if (page.free) |slot| {
            page.free = slot.next;
            page.used += 1;
            return .{ .address = @intFromPtr(slot), .is_zero = false };
        }
        if (page.next == page.limit) return null;
        const address = page.next;
        page.next += rows[page.class + 1].size;
        page.used += 1;
        return .{ .address = address, .is_zero = page.is_zero };
    }

    noinline fn refill(cache: *Cache, class: u8) ?Memory {
        cache.collect();
        const page = page: {
            if (!cache.current[class].isFull()) break :page cache.current[class];
            if (cache.partial[class].popFirst()) |node| break :page Page.ofNode(node);
            const page = central.take(pagesOf(class)) orelse return null;
            const size = sizeOf(class);
            page.class = class;
            page.owner = cache;
            page.free = null;
            page.used = 0;
            page.next = page.start;
            page.limit = page.start + page.pages * page_size / size * size;
            setEntries(page, page.start >> page_shift << 8 | (class + 1));
            break :page page;
        };
        cache.current[class] = page;
        return take(page).?;
    }

    /// Frees an object, whichever cache it is from.
    pub fn free(cache: *Cache, object: usize) void {
        const entry = entryOf(object);
        const page = pageAt(startOf(entry));
        if (@as(u8, @truncate(entry)) == large_tag) {
            setEntries(page, 0);
            return central.give(page);
        }
        const slot: *Slot = @ptrFromInt(object);
        if (page.owner == cache) return cache.freeOwn(page, slot);
        const remote = &page.owner.remote;
        var first = @atomicLoad(?*Slot, remote, .monotonic);
        while (true) {
            slot.next = first;
            first = @cmpxchgWeak(?*Slot, remote, first, slot, .release, .monotonic) orelse return;
        }
    }

    fn freeOwn(cache: *Cache, page: *Page, slot: *Slot) void {
        const was_full = page.isFull();
        slot.next = page.free;
        page.free = slot;
        page.used -= 1;
        // It stays even when it is empty, so that a loop with one object does not
        // get a new span each time.
        if (page == cache.current[page.class]) return;
        const partial = &cache.partial[page.class];
        if (page.used > 0) {
            if (was_full) partial.prepend(&page.node);
            return;
        }
        if (!was_full) partial.remove(&page.node);
        setEntries(page, 0);
        central.give(page);
    }

    /// Takes back what others have freed. A cache does so when a span is full. One
    /// that allocates nothing for a while should get a call, or its memory stays.
    pub fn collect(cache: *Cache) void {
        if (@atomicLoad(?*Slot, &cache.remote, .monotonic) == null) return;
        var next = @atomicRmw(?*Slot, &cache.remote, .Xchg, null, .acquire);
        while (next) |slot| {
            next = slot.next;
            cache.freeOwn(pageAt(startOf(entryOf(@intFromPtr(slot)))), slot);
        }
    }

    fn allocateLarge(size: usize) ?Memory {
        const pages = std.math.cast(u32, std.math.divCeil(usize, size, page_size) catch unreachable) orelse return null;
        const span = central.take(pages) orelse return null;
        setEntries(span, span.start >> page_shift << 8 | large_tag);
        return .{ .address = span.start, .is_zero = span.is_zero };
    }
};

/// What a cache has before it gets a span.
var full: Page = full: {
    var page = std.mem.zeroInit(Page, .{ .state = .used, .owner = @as(*Cache, undefined) });
    page.used = 1;
    break :full page;
};

/// Gives memory back to the system that no object has used for a while. The heap
/// does so itself whenever a span is freed, so only an idle program needs it.
pub fn trim() void {
    central.lock();
    defer central.unlock();
    central.trimUntil(now() -| idle_time);
}

var central: Central = .{};

/// The free spans of all caches. Those that still have memory are `dirty`; those
/// that the program has never used, or that it has given back, are `returned`.
const Central = struct {
    mutex: std.c.pthread_mutex_t = .{},
    dirty: Spans = .{},
    returned: Spans = .{},
    /// First the one that was freed first.
    dirty_by_age: std.DoublyLinkedList = .{},

    fn lock(c: *Central) void {
        assert(std.c.pthread_mutex_lock(&c.mutex) == .SUCCESS);
    }

    fn unlock(c: *Central) void {
        assert(std.c.pthread_mutex_unlock(&c.mutex) == .SUCCESS);
    }

    /// A span with so many pages. It is not in the page map.
    fn take(c: *Central, pages: u32) ?*Page {
        c.lock();
        defer c.unlock();
        const span = c.dirty.find(pages) orelse c.returned.find(pages) orelse grown: {
            if (c.grow(pages)) break :grown c.returned.find(pages).?;
            // Together with their neighbours, some spans can be large enough.
            c.trimUntil(std.math.maxInt(u64));
            break :grown c.returned.find(pages) orelse return null;
        };
        const state = span.state;
        c.remove(span);
        if (span.pages > pages) {
            const rest = pageAt(span.start + @as(usize, pages) * page_size);
            rest.start = span.start + @as(usize, pages) * page_size;
            rest.pages = span.pages - pages;
            rest.is_zero = span.is_zero;
            rest.freed_at = span.freed_at;
            span.pages = pages;
            c.add(rest, state);
        }
        span.state = .used;
        pageAt(span.end() - page_size).state = .used;
        // An error means that the system has kept the memory.
        if (is_darwin and state == .returned and !span.is_zero) advise(span, std.c.MADV.FREE_REUSE) catch {};
        return span;
    }

    /// Takes a span back that is not in the page map any more.
    fn give(c: *Central, span: *Page) void {
        c.lock();
        defer c.unlock();
        span.is_zero = false;
        span.freed_at = now();
        const merged = c.merge(span, .dirty);
        merged.freed_at = span.freed_at;
        c.add(merged, .dirty);
        c.trimUntil(merged.freed_at -| idle_time);
    }

    /// Gives back what was freed up to a time.
    fn trimUntil(c: *Central, time: u64) void {
        while (c.dirty_by_age.first) |node| {
            const span: *Page = @alignCast(@fieldParentPtr("age_node", node));
            if (span.freed_at > time) return;
            c.remove(span);
            // Without it, the system takes the memory when it needs some.
            if (advise(span, if (is_darwin) std.c.MADV.FREE_REUSABLE else std.c.MADV.DONTNEED)) {
                // Linux promises zeros, but macOS does not.
                span.is_zero = !is_darwin;
            } else |_| {}
            c.add(c.merge(span, .returned), .returned);
        }
    }

    /// Joins a span that is in no list with the free ones before and after it.
    fn merge(c: *Central, span: *Page, state: @FieldType(Page, "state")) *Page {
        var first = span;
        if (knownPageAt(span.start - page_size)) |last| if (last.state == state) {
            first = pageAt(last.start);
            c.remove(first);
            first.pages += span.pages;
            first.is_zero = first.is_zero and span.is_zero;
        };
        if (knownPageAt(first.end())) |next| if (next.state == state) {
            c.remove(next);
            first.pages += next.pages;
            first.is_zero = first.is_zero and next.is_zero;
        };
        return first;
    }

    fn add(c: *Central, span: *Page, state: @FieldType(Page, "state")) void {
        span.state = state;
        const last = pageAt(span.end() - page_size);
        last.state = state;
        last.start = span.start;
        if (state == .returned) return c.returned.add(span);
        c.dirty.add(span);
        // What is left of a span is as old as the span was.
        var older = c.dirty_by_age.last;
        while (older) |node| : (older = node.prev) {
            const other: *const Page = @alignCast(@fieldParentPtr("age_node", node));
            if (other.freed_at <= span.freed_at) return c.dirty_by_age.insertAfter(node, &span.age_node);
        }
        c.dirty_by_age.prepend(&span.age_node);
    }

    fn remove(c: *Central, span: *Page) void {
        if (span.state == .returned) return c.returned.remove(span);
        c.dirty.remove(span);
        c.dirty_by_age.remove(&span.age_node);
    }

    /// Adds pages from the system.
    fn grow(c: *Central, pages: u32) bool {
        const start, const len = map(@max(pages, growth)) orelse map(pages) orelse return false;
        for (start >> 32..(start + (@as(usize, len) << page_shift) - 1 >> 32) + 1) |i| {
            if (i >= root.len) return false;
            if (root[i] != null) continue;
            const leaf = mapBytes(@sizeOf(Leaf)) orelse return false;
            @atomicStore(?*Leaf, &root[i], @ptrCast(leaf.ptr), .monotonic);
        }
        const span = pageAt(start);
        span.start = start;
        span.pages = len;
        span.is_zero = true;
        c.add(c.merge(span, .returned), .returned);
        return true;
    }

    /// For tests: no free spans of the same kind are neighbours, and each is where it
    /// belongs.
    fn check(c: *Central) !void {
        c.lock();
        defer c.unlock();
        var dirty: usize = 0;
        for ([_]*Spans{ &c.dirty, &c.returned }) |spans| for (&spans.lists) |*list| {
            var next = list.first;
            while (next) |node| : (next = node.next) {
                const span = Page.ofNode(node);
                const state = span.state;
                if (state == .dirty) dirty += 1;
                try testing.expectEqual(if (state == .dirty) &c.dirty else &c.returned, spans);
                try testing.expectEqual(spans.listOf(span.pages), list);
                try testing.expectEqual(state, pageAt(span.end() - page_size).state);
                if (knownPageAt(span.start - page_size)) |before| try testing.expect(before.state != state);
                if (knownPageAt(span.end())) |after| try testing.expect(after.state != state);
                try testing.expectEqual(null, find(span.start));
            }
        };
        var time: u64 = 0;
        var next = c.dirty_by_age.first;
        while (next) |node| : (next = node.next) {
            const span: *const Page = @alignCast(@fieldParentPtr("age_node", node));
            try testing.expect(span.freed_at >= time);
            time = span.freed_at;
            dirty -= 1;
        }
        try testing.expectEqual(0, dirty);
    }

    fn map(pages: u32) ?struct { usize, u32 } {
        const len = @as(usize, pages) << page_shift;
        // One page more, because the start may lie inside one.
        const memory = mapBytes(len + page_size) orelse return null;
        const start = std.mem.alignForward(usize, @intFromPtr(memory.ptr), page_size);
        return .{ start, pages };
    }
};

/// Free spans by their length.
const Spans = struct {
    /// The last list has all that are longer.
    lists: [64]std.DoublyLinkedList = @splat(.{}),

    fn listOf(spans: *Spans, pages: u32) *std.DoublyLinkedList {
        return &spans.lists[@min(pages, spans.lists.len) - 1];
    }

    fn add(spans: *Spans, span: *Page) void {
        spans.listOf(span.pages).prepend(&span.node);
    }

    fn remove(spans: *Spans, span: *Page) void {
        spans.listOf(span.pages).remove(&span.node);
    }

    /// The shortest that is long enough. It stays in its list.
    fn find(spans: *Spans, pages: u32) ?*Page {
        var best: ?*Page = null;
        for (spans.lists[@min(pages, spans.lists.len) - 1 ..]) |list| {
            var next = list.first;
            while (next) |node| : (next = node.next) {
                const span = Page.ofNode(node);
                if (span.pages == pages) return span;
                if (span.pages > pages and (best == null or span.pages < best.?.pages)) best = span;
                if (span.pages < spans.lists.len) break; // All in the list are as long.
            }
            if (best != null) return best;
        }
        return null;
    }
};

fn mapBytes(len: usize) ?[]align(std.heap.page_size_min) u8 {
    return std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch null;
}

fn advise(span: *const Page, advice: u32) !void {
    try std.posix.madvise(@ptrFromInt(span.start), @as(usize, span.pages) * page_size, advice);
}

/// Nanoseconds from some start on.
fn now() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &time) != 0) return 0;
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

// Tests.

const testing = std.testing;

/// Of a class, or of a large object.
fn randomSize(random: std.Random) usize {
    return switch (random.uintLessThan(u8, 20)) {
        0 => random.intRangeAtMost(usize, max_small + 1, 20 * page_size),
        1...5 => random.intRangeAtMost(usize, 1, max_small),
        else => random.intRangeAtMost(usize, 1, 512),
    };
}

test "size classes" {
    var last: u32 = 0;
    for (0..class_count) |i| {
        const class: u8 = @intCast(i);
        const size = sizeOf(class);
        try testing.expect(size > last and size % 8 == 0);
        // All sizes above the last class are in this one.
        for (last + 1..size + 1) |smaller| {
            try testing.expectEqual(class, classOf(smaller));
            try testing.expect(size - smaller <= @max(smaller / 4, 15));
            if (smaller % 16 == 0) try testing.expect(size % 16 == 0);
        }
        // At most an eighth of a span has no slot.
        const len = pagesOf(class) * page_size;
        try testing.expect(len / size >= 8 and len % size <= len / 8);
        // The reciprocal is exact for each offset.
        for (0..len) |offset| {
            try testing.expectEqual(offset / size, offset * rows[class + 1].magic >> magic_shift);
        }
        last = size;
    }
    try testing.expectEqual(max_small, last);
}

test "each address inside random objects leads to the object" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    var cache: Cache = .{};
    var objects: [2000]struct { address: usize, size: usize } = undefined;
    for (&objects) |*object| {
        object.size = randomSize(random);
        object.address = cache.allocate(object.size).?.address;
        try testing.expect(sizeAt(object.address) >= object.size);
    }
    for (objects) |object| {
        for (object.address..object.address + object.size) |address| {
            if (find(address) != object.address) return testing.expectEqual(object.address, find(address));
        }
        // The slot has nothing else, so the neighbours are not in the object.
        try testing.expectEqual(object.address, find(object.address + sizeAt(object.address) - 1));
        try testing.expect(find(object.address - 1) != object.address);
        try testing.expect(find(object.address + sizeAt(object.address)) != object.address);
    }
    for (objects) |object| cache.free(object.address);
}

test "other addresses are not in the heap" {
    var cache: Cache = .{};
    const small = cache.allocate(100).?.address;
    const large = cache.allocate(max_small + 1).?.address;
    var on_stack: u64 = 0;
    const outside = mapBytes(page_size).?;
    defer std.posix.munmap(outside);
    for ([_]usize{ 0, 1, @intFromPtr(&on_stack), @intFromPtr(&rows), @intFromPtr(outside.ptr), 1 << 47, 1 << 48, std.math.maxInt(usize) }) |address| {
        try testing.expectEqual(null, find(address));
    }
    cache.free(large);
    try testing.expectEqual(null, find(large));
    cache.free(small);
}

test "random operations keep objects apart" {
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    // Objects also go to the other cache before they are freed.
    var caches: [2]Cache = @splat(.{});
    var objects: std.ArrayList([]u64) = .empty;
    defer objects.deinit(testing.allocator);
    for (0..200_000) |step| {
        const cache = &caches[random.uintLessThan(usize, caches.len)];
        // The number of objects goes up and down.
        const wanted: usize = if (step / 20_000 % 2 == 0) 3000 else 10;
        if (objects.items.len == 0 or random.uintLessThan(usize, objects.items.len + wanted) < wanted) {
            const words = randomSize(random) / 8 + 1;
            const memory = cache.allocate(words * 8).?;
            const object = @as([*]u64, @ptrFromInt(memory.address))[0..words];
            if (memory.is_zero) try testing.expect(std.mem.allEqual(u64, object, 0));
            @memset(object, memory.address);
            try objects.append(testing.allocator, object);
        } else {
            const object = objects.swapRemove(random.uintLessThan(usize, objects.items.len));
            try testing.expect(std.mem.allEqual(u64, object, @intFromPtr(object.ptr)));
            cache.free(@intFromPtr(object.ptr));
        }
        if (step % 10_000 == 0) try central.check();
    }
    for (objects.items) |object| caches[0].free(@intFromPtr(object.ptr));
    for (&caches) |*cache| {
        cache.collect();
        for (cache.current, cache.partial) |page, partial| {
            try testing.expectEqual(null, partial.first);
            if (page != &full) try testing.expectEqual(0, page.used);
        }
    }
    try central.check();
}

test "free memory goes back to the system and comes again" {
    var cache: Cache = .{};
    const size = 10 * page_size;
    const first = cache.allocate(size).?.address;
    const bytes = @as([*]u8, @ptrFromInt(first))[0..size];
    @memset(bytes, 1);
    cache.free(first);
    try testing.expectEqual(.dirty, pageAt(first).state);
    trim(); // Too early.
    try testing.expectEqual(.dirty, pageAt(first).state);
    {
        central.lock();
        defer central.unlock();
        central.trimUntil(std.math.maxInt(u64));
        try testing.expectEqual(null, central.dirty_by_age.first);
    }
    try central.check();
    for (0..100) |_| {
        const again = cache.allocate(size).?;
        const words = @as([*]u8, @ptrFromInt(again.address))[0..size];
        if (again.is_zero) try testing.expect(std.mem.allEqual(u8, words, 0));
        @memset(words, 2);
        try testing.expect(std.mem.allEqual(u8, words, 2));
        cache.free(again.address);
    }
}

test "what the system does not have" {
    var cache: Cache = .{};
    try testing.expectEqual(null, cache.allocate(1 << 47));
    try testing.expectEqual(null, cache.allocate(std.math.maxInt(usize)));
    try central.check();
}

/// Threads allocate objects, pass them on through shared places, and free what they
/// find there. ThreadSanitizer also runs it.
const Stress = struct {
    caches: [8]Cache = @splat(.{}),
    shared: [64]?*[2]usize = @splat(null),
    failed: bool = false,

    fn run(stress: *Stress, thread: usize) void {
        var prng: std.Random.DefaultPrng = .init(testing.random_seed +% thread);
        const random = prng.random();
        const cache = &stress.caches[thread];
        for (0..50_000) |_| {
            const size = @max(16, randomSize(random));
            const object: *[2]usize = @ptrFromInt(cache.allocate(size).?.address);
            object.* = .{ @intFromPtr(object), size };
            const old = @atomicRmw(?*[2]usize, &stress.shared[random.uintLessThan(usize, stress.shared.len)], .Xchg, object, .acq_rel) orelse continue;
            const address, const old_size = old.*;
            const inside = address + random.uintLessThan(usize, old_size);
            if (address != @intFromPtr(old) or find(inside) != address or sizeAt(address) < old_size) {
                @atomicStore(bool, &stress.failed, true, .monotonic);
            }
            cache.free(address);
        }
    }
};

test "threads free the objects of others" {
    const stress = try testing.allocator.create(Stress);
    defer testing.allocator.destroy(stress);
    stress.* = .{};
    var threads: [stress.caches.len]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try .spawn(.{}, Stress.run, .{ stress, i });
    for (threads) |thread| thread.join();
    try testing.expect(!stress.failed);
    for (stress.shared) |object| if (object) |o| stress.caches[0].free(o[0]);
    for (&stress.caches) |*cache| {
        cache.collect();
        for (cache.current, cache.partial) |page, partial| {
            try testing.expectEqual(null, partial.first);
            if (page != &full) try testing.expectEqual(0, page.used);
        }
    }
    try central.check();
}
