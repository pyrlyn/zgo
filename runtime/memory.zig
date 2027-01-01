//! Objects on the heap, for the rest of the runtime and for generated code.

const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc/objects.zig");
const Type = abi.Type;

/// What a program can address. No object is larger.
pub const max_size = 1 << 48;

/// Those of the processor that the thread has (see sched/scheduler.zig).
threadlocal var own: *rc.Objects = &first;
/// For code that runs without the scheduler, such as tests.
var first: rc.Objects = .{};

/// How much one release may do, for all `Objects`.
pub var budget: u64 = rc.Objects.default_budget;

/// Whether a program that comes to its end has to have freed all objects.
pub var finds_leaks = false;
pub var prints_counts = false;

/// Every object without a size has this address.
var nothing: u8 align(8) = 0;

/// Of strings, and of slices that the runtime makes for bytes and runes.
pub const no_references: Type = .{
    .size = 1,
    .unit = 1,
    .pointer_bytes = 0,
    .pointers = null,
    .hash = 0,
    .alignment = 1,
    .kind = .uint8,
    .flags = .{},
    .drop = null,
    .comparison = null,
    .parts = .{},
    .name = .{},
    .package = .{},
    .methods = .{},
    .reflection = null,
};

/// Another thread can run a goroutine after it has parked, so nothing may keep the
/// result until then.
pub fn objects() *rc.Objects {
    return own;
}

/// What the thread that calls this uses from now on.
pub fn use(of: *rc.Objects) void {
    own = of;
}

/// A new object with so many bytes for values of the type, all zero.
pub fn allocate(t: *const Type, size: u64) [*]u8 {
    if (size == 0) return @ptrCast(&nothing);
    if (size > max_size) outOfMemory();
    return objects().allocate(t, size) orelse outOfMemory();
}

/// Takes the settings of the heap from `name=value,...`. What it does not know is
/// for others, or a mistake that changes nothing, as in GODEBUG of stock Go.
pub fn configure(settings: []const u8) void {
    var all = std.mem.splitScalar(u8, settings, ',');
    while (all.next()) |setting| {
        const name, const value = std.mem.cutScalar(u8, setting, '=') orelse continue;
        if (std.mem.eql(u8, name, "leakcheck")) finds_leaks = std.mem.eql(u8, value, "1");
        if (std.mem.eql(u8, name, "rccounts")) prints_counts = std.mem.eql(u8, value, "1");
        if (!std.mem.eql(u8, name, "releasebudget")) continue;
        const number = std.fmt.parseInt(u64, value, 10) catch continue;
        budget = if (number == 0) std.math.maxInt(u64) else number;
    }
}

/// Adds a reference to the object that the address lies in.
pub fn retain(address: usize) void {
    rc.retain(address, 1);
}

/// Adds a reference to everything that values of the type refer to.
pub fn retainAll(t: *const Type, values: [*]const u8, size: u64) void {
    // Others can have less alignment than an address.
    if (t.pointer_bytes == 0) return;
    const words: [*]const usize = @ptrCast(@alignCast(values));
    var references = t.references(size);
    while (references.next()) |offset| retain(words[offset / abi.word]);
}

/// Releases all that values of the type refer to.
pub fn releaseAll(t: *const Type, values: [*]const u8, size: u64) void {
    if (t.pointer_bytes == 0) return;
    const words: [*]const usize = @ptrCast(@alignCast(values));
    var references = t.references(size);
    while (references.next()) |offset| objects().release(words[offset / abi.word]);
}

/// The bytes of a string of the program.
pub fn textOf(string: abi.String) []const u8 {
    rc.check(@intFromPtr(string.ptr), string.len);
    return string.get();
}

pub fn outOfMemory() noreturn {
    std.debug.print("fatal error: runtime: out of memory\n", .{});
    std.process.exit(2);
}

// Generated code calls the following functions. An address can be anywhere in an
// object, or outside of the heap, where nothing is counted.

export fn zgo_alloc(t: *const Type, count: u64) callconv(.c) [*]u8 {
    return allocate(t, std.math.mul(u64, t.size, count) catch outOfMemory());
}

export fn zgo_retain(address: usize, n: u64) callconv(.c) void {
    rc.retain(address, n);
}

export fn zgo_release(address: usize) callconv(.c) void {
    objects().release(address);
}

test configure {
    defer budget = rc.Objects.default_budget;
    configure("other=1,releasebudget=5,releasebudget=x,releasebudget,=,");
    try std.testing.expectEqual(5, budget);
    configure("releasebudget=0");
    try std.testing.expectEqual(std.math.maxInt(u64), budget);
}

test "objects without bytes are aligned like the others" {
    try std.testing.expect(std.mem.isAligned(@intFromPtr(allocate(&no_references, 0)), 8));
}
