//! The checks of `zgo build -rcdebug`, which docs/arc.md#Debugging describes.
//! Only libzgort-rcdebug.a has them.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../abi.zig");
const heap = @import("../alloc/heap.zig");
const trace = @import("../trace.zig");
const Header = abi.Header;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

/// The calls that led to something, as return addresses. The first ones are in the
/// runtime, and not shown.
const Stack = [24]usize;

/// In front of the header of each object.
const Record = extern struct {
    state: State,
    /// Of the values.
    size: u64,
    /// What the header has too, unless something has overwritten it.
    count: u64,
    /// The neighbours in the list of objects that are not freed.
    previous: ?*Record,
    /// Also the next one in the quarantine.
    next: ?*Record,
    /// While `reportLeaks` runs: how many references other objects have, and whether
    /// it has found out what keeps the object alive.
    inside: u64,
    is_leaked: bool,
    allocation: Stack,
    /// Of the release of the last reference.
    end: Stack,

    /// Random numbers, so that other memory does not look like a record.
    const State = enum(u64) {
        live = 0x8cb92ba72f3d8dd7,
        /// Without references. It waits for its own references to be released, or is in the
        /// quarantine.
        dead = 0x5e2d58d8b3bcdf1a,
        _,
    };

    fn of(header: *Header) *Record {
        return @ptrFromInt(@intFromPtr(header) - size_in_front);
    }

    fn headerOf(record: *Record) *Header {
        return @ptrFromInt(@intFromPtr(record) + size_in_front);
    }

    fn values(record: *Record) usize {
        return @intFromPtr(record) + size_in_front + @sizeOf(Header);
    }

    fn bytes(record: *Record) []u8 {
        return @as([*]u8, @ptrFromInt(record.values()))[0..record.size];
    }
};

/// The heap aligns objects to 16 bytes.
pub const size_in_front = std.mem.alignForward(usize, @sizeOf(Record), 16);

/// Of the freed objects that wait, in bytes of the heap.
const max_quarantine = 64 << 20;

/// What freed objects are filled with. As an address it is not valid.
const poison = 0xdb;

/// Guards everything below, and the counts, so that no thread sees one of the two without
/// the other.
var mutex: std.c.pthread_mutex_t = .{};
var first: ?*Record = null;
var oldest: ?*Record = null;
var newest: ?*Record = null;
var quarantine_size: usize = 0;

pub fn lock() void {
    assert(std.c.pthread_mutex_lock(&mutex) == .SUCCESS);
}

pub fn unlock() void {
    assert(std.c.pthread_mutex_unlock(&mutex) == .SUCCESS);
}

/// Writes the record of a new object.
pub fn add(header: *Header, size: u64) void {
    lock();
    defer unlock();
    const record: *Record = .of(header);
    record.* = .{
        .state = .live,
        .size = size,
        .count = 1,
        .previous = null,
        .next = first,
        .inside = 0,
        .is_leaked = false,
        .allocation = trace.collect(@typeInfo(Stack).array.len, @frameAddress()),
        .end = @splat(0),
    };
    if (first) |next| next.previous = record;
    first = record;
    counted.objects += 1;
    // The record is not poisoned: that would find the calls of `memcpy` in the runtime too.
    const object = @intFromPtr(record);
    address_sanitizer.poison(record.values() + size, object + heap.sizeAt(object) - (record.values() + size));
}

/// Allows the runtime to write to the memory of a new object. A free slot is poisoned.
pub fn open(object: usize) void {
    address_sanitizer.unpoison(object, heap.sizeAt(object));
}

/// Checks a change of the count before it happens. The caller has the lock.
pub fn retain(header: *Header, address: usize, n: u64) void {
    const record = find(header, address, 0, "new reference to");
    record.count += n;
    counted.retains += n;
}

/// What the program has done so far.
pub const Counted = struct { objects: u64 = 0, retains: u64 = 0, releases: u64 = 0 };
pub var counted: Counted = .{};

/// The same for a reference that goes away.
pub fn release(header: *Header, address: usize) void {
    const record = find(header, address, 0, "release of");
    record.count -= 1;
    counted.releases += 1;
    if (record.count > 0) return;
    record.state = .dead;
    record.end = trace.collect(@typeInfo(Stack).array.len, @frameAddress());
}

/// Checks that these bytes of the program are in one object, if they are on the heap.
pub fn check(header: *Header, address: usize, size: u64) void {
    lock();
    defer unlock();
    _ = find(header, address, size, "use of");
}

/// The record of a live object that has the address.
fn find(header: *Header, address: usize, size: u64, what: []const u8) *Record {
    const record: *Record = .of(header);
    switch (record.state) {
        .live => {},
        .dead => fail(record, "{s} a freed object", .{what}),
        _ => fail(null, "{s} memory without an object at 0x{x}", .{ what, address }),
    }
    const values = record.values();
    // Zero bytes are not at the end either, where another object can be.
    if (address < values or address - values >= record.size or size > record.size - (address - values))
        fail(record, "{s} {d} bytes at offset {d}, outside of the object", .{ what, size, @as(i64, @bitCast(address -% values)) });
    if (header.count != record.count) fail(record, "the count of the object is {d} and not {d}", .{ header.count, record.count });
    return record;
}

/// Fills an object without references, and keeps it for a while.
pub fn bury(header: *Header) void {
    lock();
    defer unlock();
    const record: *Record = .of(header);
    if (record.previous) |previous| previous.next = record.next else first = record.next;
    if (record.next) |next| next.previous = record.previous;
    record.next = null;
    @memset(record.bytes(), poison);
    address_sanitizer.poison(record.values(), record.size);
    if (newest) |last| last.next = record else oldest = record;
    newest = record;
    quarantine_size += heap.sizeAt(@intFromPtr(record));
}

/// A buried object for the heap, if there are too many.
pub fn exhume() ?usize {
    lock();
    defer unlock();
    if (quarantine_size <= max_quarantine) return null;
    const record = oldest.?;
    if (std.mem.findNone(u8, record.bytes(), &.{poison})) |offset|
        fail(record, "something has changed the byte at offset {d} of a freed object", .{offset});
    oldest = record.next;
    if (oldest == null) newest = null;
    // Nothing takes the memory for an object before the heap uses it again.
    record.state = @fromBackingInt(0);
    quarantine_size -= heap.sizeAt(@intFromPtr(record));
    return @intFromPtr(record);
}

fn fail(record: ?*Record, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    writeFailure(stderr.terminal().writer, record, format, args) catch {};
    std.process.exit(2);
}

fn writeFailure(w: *Writer, record: ?*Record, comptime format: []const u8, args: anytype) Writer.Error!void {
    try w.print("fatal error: rcdebug: " ++ format ++ "\n", args);
    try w.print("{f}", .{trace.Running{ .frame = @frameAddress() }});
    if (record) |r| {
        try w.print("\n{f}, allocated by:\n", .{describe(r)});
        try trace.printStack(w, &r.allocation);
        if (r.state == .dead) {
            try w.writeAll("\nIts last reference was released by:\n");
            try trace.printStack(w, &r.end);
        }
    }
    try w.flush();
}

const Description = struct {
    record: *Record,

    pub fn format(d: Description, w: *Writer) Writer.Error!void {
        const name = d.record.headerOf().type.name.get();
        try w.print("The object of {d} bytes for {s}", .{ d.record.size, if (name.len > 0) name else "bytes" });
    }
};

fn describe(record: *Record) Description {
    return .{ .record = record };
}

/// Writes about the objects that are not freed when a program ends, after all variables
/// are. Whether there is one that does not belong to a cycle.
pub fn reportLeaks() bool {
    lock();
    defer unlock();
    var buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const w = stderr.terminal().writer;
    return writeLeaks(w) catch true;
}

/// Records with an owner.
fn liveRecordAt(address: usize) ?*Record {
    const object = heap.find(address) orelse return null;
    const record: *Record = @ptrFromInt(object);
    return if (record.state == .live) record else null;
}

fn writeLeaks(w: *Writer) !bool {
    var next = first;
    while (next) |record| : (next = record.next) {
        var references = referencesOf(record);
        while (references.next()) |target| target.inside += 1;
    }
    // Something else has had the other references, and did not release them.
    var leaked: usize = 0;
    var rest: std.ArrayList(*Record) = .empty;
    const gpa = std.heap.c_allocator;
    defer rest.deinit(gpa);
    next = first;
    while (next) |record| : (next = record.next) if (record.count > record.inside) {
        record.is_leaked = true;
        leaked += 1;
        try rest.append(gpa, record);
    };
    var places: Places = .empty;
    defer places.deinit(gpa);
    for (rest.items) |record| try addPlace(&places, gpa, record);
    var reachable: usize = 0;
    while (rest.pop()) |record| {
        var references = referencesOf(record);
        while (references.next()) |target| if (!target.is_leaked) {
            target.is_leaked = true;
            reachable += 1;
            try rest.append(gpa, target);
        };
    }
    if (leaked > 0) {
        try w.print("rcdebug: {d} objects are leaked, and {d} more are only reachable from them\n", .{ leaked, reachable });
        try writePlaces(w, &places);
    }

    places.clearRetainingCapacity();
    next = first;
    var in_cycles: usize = 0;
    while (next) |record| : (next = record.next) if (!record.is_leaked) {
        in_cycles += 1;
        try addPlace(&places, gpa, record);
    };
    if (in_cycles > 0) {
        if (leaked > 0) try w.writeByte('\n');
        try w.print("rcdebug: {d} objects are kept alive by cycles\n", .{in_cycles});
        try writePlaces(w, &places);
    }
    try w.flush();
    return leaked > 0;
}

const References = struct {
    values: usize,
    offsets: abi.Type.References,

    /// The object of the next reference that has one.
    fn next(r: *References) ?*Record {
        while (r.offsets.next()) |offset| {
            const address = @as(*const usize, @ptrFromInt(r.values + offset)).*;
            if (liveRecordAt(address)) |record| return record;
        }
        return null;
    }
};

fn referencesOf(record: *Record) References {
    return .{ .values = record.values(), .offsets = record.headerOf().type.references(record.size) };
}

/// By the place of the allocation, the first object and how many there are.
const Places = std.AutoArrayHashMapUnmanaged(Stack, struct { record: *Record, count: usize });

fn addPlace(places: *Places, gpa: std.mem.Allocator, record: *Record) !void {
    const entry = try places.getOrPutValue(gpa, record.allocation, .{ .record = record, .count = 0 });
    entry.value_ptr.count += 1;
}

fn writePlaces(w: *Writer, places: *const Places) Writer.Error!void {
    const max = 20;
    for (places.values()[0..@min(places.count(), max)]) |place| {
        try w.print("\n{f}", .{describe(place.record)});
        if (place.count > 1) try w.print(", and {d} more", .{place.count - 1});
        try w.writeAll(", allocated by:\n");
        try trace.printStack(w, &place.record.allocation);
    }
    if (places.count() > max) try w.print("\nand objects of {d} other places\n", .{places.count() - max});
}

/// The interface of AddressSanitizer, which a program has if code of it is built with that. It
/// then finds uses in that code too, such as in C.
const address_sanitizer = struct {
    const Function = fn (*const anyopaque, usize) callconv(.c) void;

    var is_known = false;
    var poison_region: ?*const Function = null;
    var unpoison_region: ?*const Function = null;

    /// The linker for macOS does not accept a weak reference to what is nowhere.
    fn findFunctions() void {
        // `RTLD_DEFAULT`
        const everywhere: ?*anyopaque = @ptrFromInt(if (builtin.target.os.tag.isDarwin()) std.math.maxInt(usize) - 1 else 0);
        poison_region = @ptrCast(@alignCast(std.c.dlsym(everywhere, "__asan_poison_memory_region")));
        unpoison_region = @ptrCast(@alignCast(std.c.dlsym(everywhere, "__asan_unpoison_memory_region")));
        is_known = true;
    }

    fn poison(address: usize, size: usize) void {
        if (poison_region) |f| f(@ptrFromInt(address), size);
    }

    fn unpoison(address: usize, size: usize) void {
        // Every object comes here first.
        if (!is_known) findFunctions();
        if (unpoison_region) |f| f(@ptrFromInt(address), size);
    }
};
