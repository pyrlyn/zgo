//! Maps: hash tables with open addressing, whose entries are in groups. A byte for each entry
//! has a part of its hash, and one comparison looks at all eight of a group (a "Swiss table",
//! as in stock Go and Abseil). docs/maps.md describes them.

const std = @import("std");
const abi = @import("../abi.zig");
const compare = @import("../compare.zig");
const memory = @import("../memory.zig");
const random = @import("../random.zig");
const rc = @import("../rc/objects.zig");
const panic = @import("../panic.zig");
const Iterator = abi.MapIterator;
const Type = abi.Type;
const group_len = abi.map_group;

/// The object of a map.
pub const Map = extern struct {
    /// A power of two of them, or null before the first entry. Places without an entry are
    /// zero, so that the last reference to the groups releases all entries.
    groups: ?[*]u8 = null,
    /// Of a group.
    type: *const Type,
    len: u64 = 0,
    /// The number of groups without 1.
    mask: u64 = 0,
    /// How many places that no entry has had can still get one.
    room: u64 = 0,
    seed: u64,
    clears: u64 = 0,
    keys: Keys,
    /// Someone changes the map now. The program has to take care that nobody else uses it
    /// then, and this finds some of the cases where it does not.
    is_written: bool = false,

    /// Only `groups` is a reference.
    const descriptor: Type = .{
        .size = @sizeOf(Map),
        .unit = @sizeOf(Map),
        .pointer_bytes = abi.word,
        .pointers = &.{1},
        .hash = 0,
        .alignment = @alignOf(Map),
        .kind = .@"struct",
        .flags = .{},
        .drop = null,
        .comparison = null,
        .parts = .{},
        .name = .{ .ptr = "maps.Map", .len = "maps.Map".len },
        .package = .{ .ptr = "internal/runtime/maps", .len = "internal/runtime/maps".len },
        .methods = .{},
        .reflection = null,
    };

    comptime {
        std.debug.assert(@offsetOf(Map, "groups") == 0);
    }

    fn checkRead(m: *const Map, comptime what: []const u8) void {
        rc.check(@intFromPtr(m), @sizeOf(Map));
        if (@atomicLoad(bool, &m.is_written, .monotonic)) panic.fatal("concurrent map " ++ what ++ " and map write", .{});
    }

    fn beginWrite(m: *Map) void {
        rc.check(@intFromPtr(m), @sizeOf(Map));
        if (@atomicLoad(bool, &m.is_written, .monotonic)) panic.fatal("concurrent map writes", .{});
        @atomicStore(bool, &m.is_written, true, .monotonic);
    }

    fn endWrite(m: *Map) void {
        if (!@atomicLoad(bool, &m.is_written, .monotonic)) panic.fatal("concurrent map writes", .{});
        @atomicStore(bool, &m.is_written, false, .monotonic);
    }

    /// Panics if the key has a value that cannot be a key.
    fn hash(m: *const Map, key: *const anyopaque) u64 {
        return switch (m.keys) {
            inline else => |keys| keys.hash(keyType(m.type), key, m.seed),
        };
    }

    fn find(m: *const Map, key: *const anyopaque) ?[*]u8 {
        return switch (m.keys) {
            inline else => |keys| m.findAs(keys, key, keys.hash(keyType(m.type), key, m.seed)),
        };
    }

    /// The entry with this key.
    fn findAs(m: *const Map, comptime keys: Keys, key: *const anyopaque, hash_of_key: u64) ?[*]u8 {
        var probe: Probe = .init(hash_of_key);
        while (probe.group(m)) |group| : (probe.next()) {
            const bytes = group.bytes();
            var candidates = withHash(bytes, hash_of_key);
            while (candidates != 0) : (candidates &= candidates - 1) {
                const entry = group.entry(firstOf(candidates));
                if (keys.equal(keyType(m.type), entry, key)) return entry;
            }
            if (free(bytes) != 0) return null;
        }
        return null;
    }

    /// The place for a new entry, if it is one that no entry has had. The groups have room.
    fn place(m: *const Map, hash_of_key: u64) Place {
        var probe: Probe = .init(hash_of_key);
        while (true) : (probe.next()) {
            const group = probe.group(m).?;
            const places = free(group.bytes());
            if (places != 0) return .{ .group = group, .i = firstOf(places) };
        }
    }

    /// The place of a deleted entry, if the search for the key passes one.
    fn reusable(m: *const Map, hash_of_key: u64) ?Place {
        var probe: Probe = .init(hash_of_key);
        while (probe.group(m)) |group| : (probe.next()) {
            const bytes = group.bytes();
            const places = deleted(bytes);
            if (places != 0) return .{ .group = group, .i = firstOf(places) };
            if (free(bytes) != 0) return null;
        }
        return null;
    }

    /// The entry with this key, which can be a new one without an element.
    fn put(m: *Map, comptime keys: Keys, key: *const anyopaque, hash_of_key: u64) [*]u8 {
        const key_type = keyType(m.type);
        if (m.findAs(keys, key, hash_of_key)) |entry| {
            if (keys == .other) replaceKey(key_type, entry, key);
            return entry;
        }
        const to = m.reusable(hash_of_key) orelse to: {
            if (m.room == 0) m.resize(m.nextSize());
            m.room -= 1;
            break :to m.place(hash_of_key);
        };
        to.group.setByte(to.i, fullByte(hash_of_key));
        m.len += 1;
        const entry = to.group.entry(to.i);
        keys.copy(key_type, entry, key);
        memory.retainAll(key_type, entry, key_type.size);
        return entry;
    }

    /// Without more groups if it is enough to get rid of the places of deleted entries.
    fn nextSize(m: *const Map) u64 {
        if (m.groups == null) return 1;
        const count = m.mask + 1;
        return if (m.len <= count * group_len / 2) count else 2 * count;
    }

    /// Puts the entries into so many new groups.
    fn resize(m: *Map, count: u64) void {
        const old = m.groups;
        const old_count = m.mask + 1;
        const size = m.type.size;
        m.groups = memory.allocate(m.type, std.math.mul(u64, count, size) catch memory.outOfMemory());
        m.mask = count - 1;
        m.room = roomIn(count) - m.len;
        const entries = old orelse return;
        switch (m.keys) {
            inline else => |keys| for (0..old_count) |i| {
                const from: Group = .{ .address = entries + i * size, .type = m.type };
                var left = full(from.bytes());
                while (left != 0) : (left &= left - 1) {
                    const entry = from.entry(firstOf(left));
                    const hash_of_key = keys.hash(keyType(m.type), entry, m.seed);
                    const to = m.place(hash_of_key);
                    to.group.setByte(to.i, fullByte(hash_of_key));
                    const entry_size = from.entrySize();
                    @memcpy(to.group.entry(to.i)[0..entry_size], entry[0..entry_size]);
                }
            },
        }
        // A loop over the map can need the old groups.
        if (rc.isUnique(@intFromPtr(entries))) {
            memory.objects().discard(@intFromPtr(entries));
        } else {
            memory.retainAll(m.type, m.groups.?, count * size);
            memory.objects().release(@intFromPtr(entries));
        }
    }

    fn delete(m: *Map, key: *const anyopaque, hash_of_key: u64) void {
        const entry = switch (m.keys) {
            inline else => |keys| m.findAs(keys, key, hash_of_key),
        } orelse return;
        const t = m.type;
        const at = @intFromPtr(entry) - @intFromPtr(m.groups.?) - abi.word;
        const group: Group = .{ .address = m.groups.? + at / t.size * t.size, .type = t };
        const entry_size = group.entrySize();
        const i = if (entry_size == 0) 0 else at % t.size / entry_size;
        // No search has gone past a group that still has a place that was never used.
        if (m.mask == 0 or free(group.bytes()) != 0) {
            group.setByte(i, 0);
            m.room += 1;
        } else group.setByte(i, deleted_byte);
        m.len -= 1;
        for (t.parts.get()) |part| memory.releaseAll(part.type.?, entry + part.offset - abi.word, part.type.?.size);
        @memset(entry[0..entry_size], 0);
    }

    fn clear(m: *Map) void {
        const groups = m.groups orelse return;
        const size = (m.mask + 1) * m.type.size;
        memory.releaseAll(m.type, groups, size);
        @memset(groups[0..size], 0);
        m.len = 0;
        m.room = roomIn(m.mask + 1);
        m.clears += 1;
    }
};

/// How to hash and compare the keys. Those that most maps have are fast.
const Keys = enum(u8) {
    int32,
    int64,
    string,
    other,

    fn of(t: *const Type) Keys {
        if (compare.is(t, .string)) return .string;
        if (!compare.is(t, .bytes)) return .other;
        return switch (t.size) {
            4 => .int32,
            8 => .int64,
            else => .other,
        };
    }

    /// Keys like these are their bytes.
    fn Int(comptime keys: Keys) type {
        return if (keys == .int32) u32 else u64;
    }

    fn hash(comptime keys: Keys, t: *const Type, key: *const anyopaque, seed: u64) u64 {
        return switch (keys) {
            // An odd number without a pattern, as each bit of a product depends only on those
            // below it, and folding adds the others.
            .int32, .int64 => random.fold(keys.read(key) ^ seed, 0x9e3779b97f4a7c15),
            .string => compare.String.hash(t, key, seed),
            .other => t.comparison.?.hash(t, key, seed),
        };
    }

    fn equal(comptime keys: Keys, t: *const Type, a: *const anyopaque, b: *const anyopaque) bool {
        return switch (keys) {
            .int32, .int64 => keys.read(a) == keys.read(b),
            .string => compare.String.equal(t, a, b),
            .other => t.comparison.?.equal(t, a, b),
        };
    }

    fn copy(comptime keys: Keys, t: *const Type, to: [*]u8, key: *const anyopaque) void {
        const from: [*]const u8 = @ptrCast(key);
        switch (keys) {
            .int32, .int64 => to[0..@sizeOf(keys.Int())].* = from[0..@sizeOf(keys.Int())].*,
            .string => to[0..@sizeOf(abi.String)].* = from[0..@sizeOf(abi.String)].*,
            .other => @memcpy(to[0..t.size], from[0..t.size]),
        }
    }

    /// The key can also be a struct with less alignment.
    fn read(comptime keys: Keys, key: *const anyopaque) keys.Int() {
        return @as(*align(1) const keys.Int(), @ptrCast(key)).*;
    }
};

/// Equal keys can look different, such as `0.0` and `-0.0`. The map has the last one.
fn replaceKey(t: *const Type, old: [*]u8, new: *const anyopaque) void {
    const bytes = @as([*]const u8, @ptrCast(new))[0..t.size];
    if (std.mem.eql(u8, old[0..t.size], bytes)) return;
    memory.retainAll(t, bytes.ptr, t.size);
    memory.releaseAll(t, old, t.size);
    @memcpy(old[0..t.size], bytes);
}

const Place = struct { group: Group, i: u64 };

const Group = struct {
    address: [*]u8,
    type: *const Type,

    fn bytes(group: Group) u64 {
        return @as(*const u64, @ptrCast(@alignCast(group.address))).*;
    }

    fn setByte(group: Group, i: u64, byte: u8) void {
        group.address[i] = byte;
    }

    fn entrySize(group: Group) u64 {
        return (group.type.size - abi.word) / group_len;
    }

    fn entry(group: Group, i: u64) [*]u8 {
        return group.address + abi.word + i * group.entrySize();
    }
};

/// The groups where a key can be, in the order in which it takes them. Each of them comes
/// once.
const Probe = struct {
    i: u64,
    steps: u64 = 0,

    fn init(hash: u64) Probe {
        return .{ .i = hash >> 7 };
    }

    fn group(probe: Probe, m: *const Map) ?Group {
        if (probe.steps > m.mask) return null;
        const groups = m.groups orelse return null;
        return .{ .address = groups + (probe.i & m.mask) * m.type.size, .type = m.type };
    }

    fn next(probe: *Probe) void {
        probe.steps += 1;
        probe.i +%= probe.steps;
    }
};

// The byte of a place is 0 if it has had no entry since the groups are there, 1 if the entry
// is deleted, and otherwise `fullByte`. The functions below return the highest bit of each byte
// that fits.
const deleted_byte = 1;

fn fullByte(hash: u64) u8 {
    return 0x80 | @as(u8, @truncate(hash));
}

const ones: u64 = 0x0101010101010101;
const highest: u64 = ones << 7;

/// Can also have the entry behind one that fits.
fn withHash(bytes: u64, hash: u64) u64 {
    const other = bytes ^ ones * fullByte(hash);
    return (other -% ones) & ~other & highest;
}

fn full(bytes: u64) u64 {
    return bytes & highest;
}

fn free(bytes: u64) u64 {
    return ~bytes & ~(bytes << 7) & highest;
}

fn deleted(bytes: u64) u64 {
    return ~bytes & bytes << 7 & highest;
}

/// The number of the first byte.
fn firstOf(bytes: u64) u64 {
    return @ctz(bytes) / 8;
}

/// How many entries can be in so many groups. A search ends at a place that was never used,
/// so some of them stay free, unless there is only one group.
fn roomIn(groups: u64) u64 {
    return if (groups == 1) group_len else groups * 7;
}

fn keyType(group: *const Type) *const Type {
    return group.parts.ptr.?[0].type.?;
}

fn elemOf(group: *const Type, entry: [*]u8) [*]u8 {
    return entry + group.parts.ptr.?[1].offset - abi.word;
}

// Generated code calls these. `t` is the type of a group, and the keys are in memory that
// keeps its references.

/// With room for so many entries, if the number makes sense.
export fn zgo_make_map(t: *const Type, hint: i64) callconv(.c) *Map {
    const m: *Map = @ptrCast(@alignCast(memory.allocate(&Map.descriptor, @sizeOf(Map))));
    m.* = .{ .type = t, .seed = random.next(), .keys = .of(keyType(t)) };
    // Many maps stay empty.
    if (hint <= group_len) return m;
    const count = std.math.ceilPowerOfTwo(u64, @intCast(@divFloor(hint - 1, 7) + 1)) catch return m;
    const size = std.math.mul(u64, count, t.size) catch return m;
    if (size <= memory.max_size) m.resize(count);
    return m;
}

/// The address of the element for the key, or null.
export fn zgo_map_find(t: *const Type, map: ?*const Map, key: *const anyopaque) callconv(.c) ?[*]u8 {
    const m = map orelse return checkKey(t, key);
    m.checkRead("read");
    if (m.len == 0) return checkKey(t, key);
    return elemOf(t, m.find(key) orelse return null);
}

/// What cannot be a key panics in an empty map, too, with another text in stock Go.
fn checkKey(t: *const Type, key: *const anyopaque) ?[*]u8 {
    const found = compare.unhashable(keyType(t), key) orelse return null;
    panic.failPlain("hash of unhashable type: {s}", .{found.name.get()});
}

/// The address where the element for the key belongs. It is zero if the map had none.
export fn zgo_map_put(map: ?*Map, key: *const anyopaque) callconv(.c) [*]u8 {
    const m = map orelse panic.failPlain("assignment to entry in nil map", .{});
    const entry = switch (m.keys) {
        inline else => |keys| entry: {
            const hash = keys.hash(keyType(m.type), key, m.seed);
            m.beginWrite();
            break :entry m.put(keys, key, hash);
        },
    };
    m.endWrite();
    return elemOf(m.type, entry);
}

export fn zgo_map_delete(t: *const Type, map: ?*Map, key: *const anyopaque) callconv(.c) void {
    const m = map orelse {
        _ = checkKey(t, key);
        return;
    };
    if (m.len == 0) {
        _ = checkKey(t, key);
        return;
    }
    const hash = m.hash(key);
    m.beginWrite();
    m.delete(key, hash);
    m.endWrite();
}

export fn zgo_map_clear(map: ?*Map) callconv(.c) void {
    const m = map orelse return;
    m.beginWrite();
    m.clear();
    m.endWrite();
}

export fn zgo_map_len(map: ?*const Map) callconv(.c) u64 {
    const m = map orelse return 0;
    rc.check(@intFromPtr(m), @sizeOf(Map));
    return m.len;
}

/// For `maps.Clone`.
export fn zgo_map_clone(map: ?*const Map) callconv(.c) ?*Map {
    const m = map orelse return null;
    m.checkRead("clone");
    const new: *Map = @ptrCast(@alignCast(memory.allocate(&Map.descriptor, @sizeOf(Map))));
    new.* = m.*;
    const groups = m.groups orelse return new;
    const size = (m.mask + 1) * m.type.size;
    new.groups = memory.allocate(m.type, size);
    @memcpy(new.groups.?, groups[0..size]);
    memory.retainAll(m.type, groups, size);
    return new;
}

/// Of the objects that generated code makes for loops.
const iterator_type: Type = .{
    .size = @sizeOf(Iterator),
    .unit = @sizeOf(Iterator),
    .pointer_bytes = abi.word,
    .pointers = &.{1},
    .hash = 0,
    .alignment = @alignOf(Iterator),
    .kind = .@"struct",
    .flags = .{},
    .drop = null,
    .comparison = null,
    .parts = .{},
    .name = .{ .ptr = "maps.Iter", .len = "maps.Iter".len },
    .package = .{ .ptr = "internal/runtime/maps", .len = "internal/runtime/maps".len },
    .methods = .{},
    .reflection = null,
};

comptime {
    std.debug.assert(@offsetOf(Iterator, "groups") == 0);
    @export(&iterator_type, .{ .name = Iterator.symbol });
}

/// Starts a loop.
export fn zgo_map_range(map: ?*const Map, it: *Iterator) callconv(.c) void {
    const m = map orelse return;
    m.checkRead("iteration");
    if (m.len == 0) return;
    memory.retain(@intFromPtr(m.groups));
    const capacity = (m.mask + 1) * group_len;
    it.* = .{ .groups = m.groups, .capacity = capacity, .start = random.next() & (capacity - 1), .clears = m.clears };
}

/// The addresses of a key and its element. Both are null after the last one.
const Entry = extern struct { key: ?[*]u8 = null, elem: ?[*]u8 = null };

/// The next one of a loop. The places of the groups with which the loop has begun say what
/// comes, so nothing comes twice. If the map has others now, those say what the entries are.
export fn zgo_map_next(map: ?*const Map, it: *Iterator) callconv(.c) Entry {
    const groups = it.groups orelse return .{};
    const m = map.?;
    m.checkRead("iteration");
    while (it.seen < it.capacity) {
        const at = (it.start + it.seen) & (it.capacity - 1);
        const group: Group = .{ .address = groups + at / group_len * m.type.size, .type = m.type };
        const in_front = at % group_len;
        const left = full(group.bytes()) >> @intCast(8 * in_front);
        if (left == 0) {
            it.seen += group_len - in_front;
            continue;
        }
        it.seen += firstOf(left) + 1;
        // The loop has begun in this group, and has seen the rest of it.
        if (it.seen > it.capacity) break;
        const entry = group.entry(in_front + firstOf(left));
        if (groups == m.groups) return .{ .key = entry, .elem = elemOf(m.type, entry) };
        if (m.find(entry)) |now| return .{ .key = now, .elem = elemOf(m.type, now) };
        // Only `clear` can delete a key that is not equal to itself.
        const key_type = keyType(m.type);
        if (it.clears == m.clears and !key_type.comparison.?.equal(key_type, entry, entry)) {
            return .{ .key = entry, .elem = elemOf(m.type, entry) };
        }
    }
    it.groups = null;
    memory.objects().release(@intFromPtr(groups));
    return .{};
}

const testing = std.testing;
const testType = rc.testType;

/// How values of these types are compared.
fn testKey(comptime words: []const u8, comptime how: abi.Comparison.How) *const Type {
    comptime var t = testType(words).*;
    t.comparison = @extern(*const abi.Comparison, .{ .name = how.symbol() });
    const constant = t;
    return &constant;
}

fn testGroup(comptime key: []const u8, comptime how: abi.Comparison.How, comptime elem: []const u8) *const Type {
    const parts = struct {
        const all: [2]abi.Part = .{
            .{ .offset = abi.word, .count = 1, .type = testKey(key, how) },
            .{ .offset = abi.word * (1 + key.len), .count = 1, .type = testType(elem) },
        };
    };
    comptime var words: []const u8 = "-";
    inline for (0..group_len) |_| words = words ++ key ++ elem;
    comptime var t = testType(words).*;
    t.parts = .{ .ptr = &parts.all, .len = parts.all.len };
    const constant = t;
    return &constant;
}

fn newObject(o: *rc.Objects, number: u64) *u64 {
    const object: *u64 = @ptrCast(@alignCast(o.allocate(testType("-"), 8).?));
    object.* = number;
    return object;
}

/// A map from numbers to numbers, whose keys and elements are in objects, and what has to
/// be in there.
const Checked = struct {
    o: *rc.Objects,
    map: *Map,
    model: std.AutoArrayHashMapUnmanaged(u64, u64) = .empty,
    next: u64 = 0,

    const t = testGroup("r-", .string, "r");

    /// The string has the bytes of the number.
    fn string(key: *const u64) abi.String {
        return .{ .ptr = @ptrCast(key), .len = 8 };
    }

    fn numberAt(address: [*]u8) u64 {
        return @as(**const u64, @ptrCast(@alignCast(address))).*.*;
    }

    fn put(c: *Checked, number: u64) !void {
        const key = newObject(c.o, number);
        const text = string(key);
        const elem: *?*u64 = @ptrCast(@alignCast(zgo_map_put(c.map, &text)));
        c.o.release(@intFromPtr(key));
        try testing.expectEqual(c.model.contains(number), elem.* != null);
        if (elem.*) |old| c.o.release(@intFromPtr(old));
        c.next += 1;
        elem.* = newObject(c.o, c.next);
        try c.model.put(testing.allocator, number, c.next);
    }

    fn delete(c: *Checked, number: u64) void {
        zgo_map_delete(t, c.map, &string(&number));
        _ = c.model.swapRemove(number);
    }

    fn clear(c: *Checked) void {
        zgo_map_clear(c.map);
        c.model.clearRetainingCapacity();
    }

    /// Each entry has one object for the key and one for the element, and nothing is left of
    /// the others.
    fn check(c: *Checked, range: u64, others: u64) !void {
        try testing.expectEqual(zgo_map_len(c.map), c.model.count());
        for (0..range) |number| {
            const elem = zgo_map_find(t, c.map, &string(&number));
            try testing.expectEqual(c.model.get(number), if (elem) |e| numberAt(e) else null);
        }
        try testing.expectEqual(2 * c.model.count() + @intFromBool(c.map.groups != null) + others, @as(u64, @intCast(c.o.live)));
    }
};

test "random operations do what a simple map does and count the references" {
    var o: rc.Objects = .{ .budget = std.math.maxInt(u64) };
    const previous = memory.objects();
    memory.use(&o);
    defer memory.use(previous);
    for (0..40) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        // Small numbers of keys stay in one group, or fill others with deleted entries.
        const range = ([_]u64{ 6, 20, 100, 2000 })[seed % 4];
        var c: Checked = .{ .o = &o, .map = zgo_make_map(Checked.t, r.intRangeAtMost(i64, -1, 200)) };
        defer c.model.deinit(testing.allocator);
        for (0..3000) |i| {
            switch (r.uintLessThan(u32, 1000)) {
                0 => c.clear(),
                1...450 => c.delete(r.uintLessThan(u64, range)),
                else => try c.put(r.uintLessThan(u64, range)),
            }
            if (i % 100 == 0) try c.check(range, 1);
        }
        try c.check(range, 1);

        // A clone has the same entries, and shares only the objects.
        const old = c.map;
        c.map = zgo_map_clone(old).?;
        try c.check(range, 2 + @as(u64, @intFromBool(old.groups != null)));
        o.release(@intFromPtr(old));
        try c.check(range, 1);
        o.release(@intFromPtr(c.map));
        try testing.expectEqual(0, o.live);
    }
}

test "a loop over a map that changes" {
    const gpa = testing.allocator;
    var o: rc.Objects = .{ .budget = std.math.maxInt(u64) };
    const previous = memory.objects();
    memory.use(&o);
    defer memory.use(previous);
    for (0..400) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        const range = ([_]u64{ 4, 12, 60, 500 })[seed % 4];
        var c: Checked = .{ .o = &o, .map = zgo_make_map(Checked.t, 0) };
        defer c.model.deinit(gpa);
        for (0..r.uintLessThan(u64, range)) |_| try c.put(r.uintLessThan(u64, range));

        // Those that have been there all the time have to come, and the others can.
        var missing: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        defer missing.deinit(gpa);
        for (c.model.keys()) |number| try missing.put(gpa, number, {});
        // Those that may not come again.
        var seen: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(gpa);
        const changes = r.uintLessThan(u32, 12);
        const end = if (r.uintLessThan(u32, 4) == 0) r.uintLessThan(u64, range) else range * 20;

        var it: Iterator = .{};
        zgo_map_range(c.map, &it);
        for (0..end) |_| {
            const entry = zgo_map_next(c.map, &it);
            const key = entry.key orelse break;
            const number = Checked.numberAt(key);
            try testing.expectEqual(c.model.get(number), Checked.numberAt(entry.elem.?));
            try testing.expect(!seen.contains(number));
            try seen.put(gpa, number, {});
            _ = missing.swapRemove(number);
            for (0..changes) |_| {
                const other = r.uintLessThan(u64, range);
                switch (r.uintLessThan(u32, 200)) {
                    0 => {
                        c.clear();
                        missing.clearRetainingCapacity();
                        seen.clearRetainingCapacity();
                    },
                    1...90 => {
                        c.delete(other);
                        _ = missing.swapRemove(other);
                        _ = seen.swapRemove(other);
                    },
                    else => try c.put(other),
                }
            }
        } else if (it.groups) |groups| {
            // The program has left the loop.
            missing.clearRetainingCapacity();
            o.release(@intFromPtr(groups));
        }
        try testing.expectEqual(0, missing.count());
        try c.check(range, 1);
        o.release(@intFromPtr(c.map));
        try testing.expectEqual(0, o.live);
    }
}

test "keys that are equal but not the same, and keys that equal nothing" {
    var o: rc.Objects = .{ .budget = std.math.maxInt(u64) };
    const previous = memory.objects();
    memory.use(&o);
    defer memory.use(previous);
    const t = testGroup("-", .float64, "-");
    const m = zgo_make_map(t, 0);
    const zero: f64 = 0;
    const minus: f64 = -zero;
    const nan = std.math.nan(f64);
    const elem = zgo_map_put(m, &zero);
    try testing.expectEqual(elem, zgo_map_put(m, &minus));
    try testing.expectEqual(elem, zgo_map_find(t, m, &zero));

    var it: Iterator = .{};
    zgo_map_range(m, &it);
    const first = zgo_map_next(m, &it).key.?;
    try testing.expect(std.math.signbit(@as(*const f64, @ptrCast(@alignCast(first))).*));

    // Growth keeps them, also for a loop with the old groups.
    for (0..100) |_| _ = zgo_map_put(m, &nan);
    try testing.expectEqual(101, zgo_map_len(m));
    zgo_map_delete(t, m, &nan);
    try testing.expectEqual(101, zgo_map_len(m));
    try testing.expectEqual(null, zgo_map_find(t, m, &nan));
    // Those that came before the growth are there, too.
    while (zgo_map_next(m, &it).key) |_| {}
    zgo_map_range(m, &it);
    for (0..200) |_| _ = zgo_map_put(m, &nan);
    for (0..101) |_| try testing.expect(zgo_map_next(m, &it).key != null);
    while (zgo_map_next(m, &it).key) |_| {}

    zgo_map_range(m, &it);
    for (0..1000) |_| _ = zgo_map_put(m, &nan);
    zgo_map_clear(m);
    try testing.expectEqual(null, zgo_map_next(m, &it).key);
    o.release(@intFromPtr(m));
    try testing.expectEqual(0, o.live);
}

test "entries without bytes" {
    var o: rc.Objects = .{ .budget = std.math.maxInt(u64) };
    const previous = memory.objects();
    memory.use(&o);
    defer memory.use(previous);
    const t = testGroup("", .bytes, "");
    const m = zgo_make_map(t, 0);
    const key: u8 = 0;
    for (0..3) |_| {
        _ = zgo_map_put(m, &key);
        try testing.expectEqual(1, zgo_map_len(m));
        try testing.expect(zgo_map_find(t, m, &key) != null);
        zgo_map_delete(t, m, &key);
        try testing.expectEqual(0, zgo_map_len(m));
    }
    o.release(@intFromPtr(m));
    try testing.expectEqual(0, o.live);
}

test "the order of a loop is not always the same" {
    var o: rc.Objects = .{ .budget = std.math.maxInt(u64) };
    const previous = memory.objects();
    memory.use(&o);
    defer memory.use(previous);
    const m = zgo_make_map(testGroup("-", .bytes, "-"), 0);
    defer o.release(@intFromPtr(m));
    for (0..5) |key| _ = zgo_map_put(m, &key);
    var was_first: [5]bool = @splat(false);
    for (0..1000) |_| {
        var it: Iterator = .{};
        zgo_map_range(m, &it);
        was_first[@as(*const u64, @ptrCast(@alignCast(zgo_map_next(m, &it).key.?))).*] = true;
        o.release(@intFromPtr(it.groups));
    }
    try testing.expectEqual(@as([5]bool, @splat(true)), was_first);
}
