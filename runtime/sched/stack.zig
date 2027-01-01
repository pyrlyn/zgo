//! Stacks of goroutines. A stack is a fixed range of addresses, and the system gives
//! memory to a page of it when something first uses the page. Stacks never move, so
//! addresses in them stay valid. Only one thread can use a pool at a time.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../abi.zig");
const assert = std.debug.assert;

const is_darwin = builtin.os.tag.isDarwin();

/// So many of the free stacks keep their memory.
const max_warm = 256;
/// The pool gets addresses for about so many bytes of stacks at once.
const area_size = 64 << 20;

pub const Stack = struct {
    /// The guard is below it.
    low: usize,
    /// The stack grows down from here.
    high: usize,

    pub fn contains(stack: Stack, address: usize) bool {
        return address >= stack.low and address < stack.high;
    }

    pub fn guards(stack: Stack, address: usize) bool {
        return address < stack.low and address >= stack.low - abi.stack_guard;
    }

    fn bytes(stack: Stack) []align(std.heap.page_size_min) u8 {
        return @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(stack.low))[0 .. stack.high - stack.low];
    }
};

pub const Error = error{
    OutOfMemory,
    /// The system does not allow more mappings, and each guard needs some.
    TooManyMappings,
};

/// Stacks of one size.
pub const Pool = struct {
    size: usize,
    /// Free stacks, by their lowest addresses. The last one is used next, as its memory
    /// is probably in a cache.
    free: std.ArrayList(usize) = .empty,
    /// The first ones in `free`, which have no memory.
    cold: usize = 0,
    /// Addresses for stacks that have not been used yet.
    next: usize = 0,
    end: usize = 0,
    /// How many stacks have been made.
    count: usize = 0,

    /// The stacks have at least `size` bytes.
    pub fn init(size: usize) Pool {
        assert(size >= abi.stack_size.min and size <= abi.stack_size.max);
        return .{ .size = std.mem.alignForward(usize, size, std.heap.pageSize()) };
    }

    pub fn take(pool: *Pool) Error!Stack {
        const low = pool.free.pop() orelse return pool.make();
        const stack: Stack = .{ .low = low, .high = low + pool.size };
        if (pool.free.items.len < pool.cold) {
            pool.cold = pool.free.items.len;
            // Else the system does not count the memory for the program.
            if (is_darwin) std.posix.madvise(stack.bytes().ptr, pool.size, std.c.MADV.FREE_REUSE) catch {};
        }
        return stack;
    }

    pub fn give(pool: *Pool, stack: Stack) void {
        assert(stack.high - stack.low == pool.size);
        pool.free.appendAssumeCapacity(stack.low);
        while (pool.free.items.len - pool.cold > max_warm) : (pool.cold += 1) {
            const low = pool.free.items[pool.cold];
            const bytes = (Stack{ .low = low, .high = low + pool.size }).bytes();
            // The stack works without it too.
            std.posix.madvise(bytes.ptr, bytes.len, if (is_darwin) std.c.MADV.FREE_REUSABLE else std.c.MADV.DONTNEED) catch {};
        }
    }

    fn make(pool: *Pool) Error!Stack {
        // With it `give` cannot fail.
        try pool.free.ensureTotalCapacity(std.heap.page_allocator, pool.count + 1);
        const step = abi.stack_guard + pool.size;
        if (pool.next == pool.end) {
            const len = @max(1, area_size / step) * step;
            const area = std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0) catch |e| return switch (e) {
                // Linux says so for the number of mappings too.
                error.OutOfMemory => if (builtin.os.tag == .linux) error.TooManyMappings else error.OutOfMemory,
                else => error.OutOfMemory,
            };
            // A stack that uses one page must not get a large one. Linux can be built without them.
            if (builtin.os.tag == .linux) std.posix.madvise(area.ptr, len, std.os.linux.MADV.NOHUGEPAGE) catch {};
            pool.next = @intFromPtr(area.ptr);
            pool.end = pool.next + len;
        }
        try protect(@as([*]align(std.heap.page_size_min) u8, @ptrFromInt(pool.next))[0..abi.stack_guard]);
        const low = pool.next + abi.stack_guard;
        pool.next += step;
        pool.count += 1;
        return .{ .low = low, .high = low + pool.size };
    }
};

/// Whether Linux can make guards that are in the same mapping as the stacks, which it can
/// since 6.13. Each other guard divides a mapping, and a process can have 65530 of them if
/// the setting `vm.max_map_count` has not been changed.
var has_guards = builtin.os.tag == .linux;

fn protect(guard: []align(std.heap.page_size_min) u8) Error!void {
    const MADV_GUARD_INSTALL = 102;
    if (has_guards) {
        if (std.posix.madvise(guard.ptr, guard.len, MADV_GUARD_INSTALL)) return else |_| has_guards = false;
    }
    if (std.c.mprotect(guard.ptr, guard.len, .{}) != 0) return error.TooManyMappings;
}

const testing = std.testing;

test "stacks are separate and can be used again" {
    var pool: Pool = .init(abi.stack_size.min + 1);
    defer pool.free.deinit(std.heap.page_allocator);
    try testing.expectEqual(0, pool.size % std.heap.pageSize());

    var stacks: [3 * max_warm]Stack = undefined;
    for (&stacks) |*stack| {
        stack.* = try pool.take();
        @memset(stack.bytes(), 0xaa);
    }
    for (stacks, 0..) |a, i| {
        try testing.expect(a.contains(a.low) and a.contains(a.high - 1) and !a.contains(a.high));
        try testing.expect(a.guards(a.low - 1) and a.guards(a.low - abi.stack_guard) and !a.guards(a.low) and !a.guards(a.low - abi.stack_guard - 1));
        for (stacks[0..i]) |b| try testing.expect(a.high <= b.low - abi.stack_guard or b.high <= a.low - abi.stack_guard);
    }

    for (stacks) |stack| pool.give(stack);
    try testing.expectEqual(stacks.len - max_warm, pool.cold);
    for (0..stacks.len) |i| {
        const stack = try pool.take();
        // The last one that was free is the first one to be used.
        try testing.expectEqual(stacks[stacks.len - 1 - i], stack);
        try testing.expect(pool.cold <= pool.free.items.len);
        @memset(stack.bytes(), 0x55);
    }
    try testing.expectEqual(stacks.len, pool.count);
    try testing.expectEqual(0, pool.cold);
}
