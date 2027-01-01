//! Finds the method tables of interfaces that the compiler does not know,
//! because only the run of the program shows the type of a value.

const std = @import("std");
const abi = @import("abi.zig");
const outOfMemory = @import("memory.zig").outOfMemory;
const Itab = abi.Itab;
const Type = abi.Type;
const memory = std.heap.smp_allocator;

/// The table of a type for an interface with methods. Null if the type does
/// not have all methods, or is null.
pub export fn zgo_itab(interface: *const Type, dynamic: ?*const Type) callconv(.c) ?*const Itab {
    const t = dynamic orelse return null;
    const itab = known.load(.acquire).find(interface, t) orelse add(interface, t);
    return if (itab.functions()[0] == null) null else itab;
}

/// All that `zgo_itab` has made. An `Itab` whose first function is null says
/// that the type does not have the methods. Nothing is ever removed, so other
/// threads can read a table during a change.
const Table = struct {
    slots: []Slot,

    const Slot = std.atomic.Value(?*const Itab);

    fn slot(table: *const Table, interface: *const Type, t: *const Type) *Slot {
        // The length is a power of two. A quarter of the slots is free.
        var i = interface.hash ^ std.math.rotl(u64, t.hash, 32);
        while (true) : (i += 1) {
            const place = &table.slots[@intCast(i & (table.slots.len - 1))];
            const itab = place.load(.acquire) orelse return place;
            if (itab.interface == interface and itab.type == t) return place;
        }
    }

    fn find(table: *const Table, interface: *const Type, t: *const Type) ?*const Itab {
        return table.slot(interface, t).load(.acquire);
    }
};

var first_slots: [64]Table.Slot = @splat(.init(null));
const first: Table = .{ .slots = &first_slots };
var known: std.atomic.Value(*const Table) = .init(&first);

/// Only one thread at a time changes the table.
var mutex: std.atomic.Mutex = .unlocked;
var count: usize = 0;

fn add(interface: *const Type, t: *const Type) *const Itab {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
    defer mutex.unlock();
    var table = known.load(.monotonic);
    if (table.find(interface, t)) |itab| return itab;
    if (count == table.slots.len / 4 * 3) {
        table = larger(table) catch outOfMemory();
        known.store(table, .release);
    }
    const itab = make(interface, t) catch outOfMemory();
    table.slot(interface, t).store(itab, .release);
    count += 1;
    return itab;
}

fn larger(table: *const Table) std.mem.Allocator.Error!*const Table {
    const result = try memory.create(Table);
    result.slots = try memory.alloc(Table.Slot, 2 * table.slots.len);
    @memset(result.slots, .init(null));
    for (table.slots) |*slot| {
        const itab = slot.load(.monotonic) orelse continue;
        result.slot(itab.interface, itab.type).store(itab, .monotonic);
    }
    return result;
}

fn make(interface: *const Type, t: *const Type) std.mem.Allocator.Error!*const Itab {
    const wanted = interface.methods.get();
    const bytes = try memory.alignedAlloc(u8, .of(Itab), @sizeOf(Itab) + wanted.len * abi.word);
    const itab: *Itab = @ptrCast(bytes);
    itab.* = .{ .interface = interface, .type = t };
    const functions: []?*const anyopaque = @constCast(itab.functions()[0..wanted.len]);
    var found: Methods = .{ .rest = t.methods.get() };
    for (functions, wanted) |*function, method| {
        const with_function = found.next(method) orelse {
            functions[0] = null;
            break;
        };
        function.* = with_function.function.?;
    }
    return itab;
}

/// The first method of the interface that the type does not have.
pub fn missingMethod(t: *const Type, interface: *const Type) []const u8 {
    var found: Methods = .{ .rest = t.methods.get() };
    return for (interface.methods.get()) |wanted| {
        if (found.next(wanted) == null) break wanted.name.text.get();
    } else unreachable;
}

/// Finds the methods of an interface, which have the same order, in those of a
/// type.
const Methods = struct {
    rest: []const abi.Method,

    fn next(methods: *Methods, wanted: abi.Method) ?abi.Method {
        for (methods.rest, 1..) |method, used| {
            if (!isSame(method, wanted)) continue;
            methods.rest = methods.rest[used..];
            return method;
        }
        return null;
    }

    fn isSame(a: abi.Method, b: abi.Method) bool {
        return a.type == b.type and std.mem.eql(u8, a.name.text.get(), b.name.text.get()) and
            std.mem.eql(u8, a.name.package.get(), b.name.package.get());
    }
};

const Test = struct {
    fn string(comptime s: []const u8) abi.String {
        return .{ .ptr = s.ptr, .len = s.len };
    }

    fn with(methods: []const abi.Method) Type {
        var t: Type = undefined;
        t.methods = .{ .ptr = methods.ptr, .len = methods.len };
        return t;
    }
};

test "the method that a type does not have" {
    // Constants with the same value can have the same address.
    const types: [2]Type = undefined;
    var methods: [4]abi.Method = undefined;
    for (&methods, [_]abi.Name{
        .{ .text = Test.string("A"), .package = Test.string("") },
        .{ .text = Test.string("C"), .package = Test.string("") },
        .{ .text = Test.string("c"), .package = Test.string("p") },
        .{ .text = Test.string("c"), .package = Test.string("q") },
    }) |*method, name| method.* = .{ .name = name, .type = &types[0], .function = null };
    var other = methods[1];
    other.type = &types[1];
    const Case = struct { []const abi.Method, []const abi.Method, []const u8 };
    for ([_]Case{
        .{ &.{}, methods[0..1], "A" },
        .{ methods[0..1], methods[0..2], "C" },
        .{ methods[1..2], methods[0..2], "A" },
        .{ methods[0..3], methods[3..4], "c" },
        .{ methods[2..4], methods[1..4], "C" },
        .{ &.{ methods[0], other }, methods[0..2], "C" },
    }) |case| {
        try std.testing.expectEqualStrings(case[2], missingMethod(&Test.with(case[0]), &Test.with(case[1])));
    }
}

test "threads that look for the same tables" {
    const word: Type = undefined;
    const functions: [2]u8 = undefined;
    const methods: [2]abi.Method = .{
        .{ .name = .{ .text = Test.string("A"), .package = .{} }, .type = &word, .function = &functions[0] },
        .{ .name = .{ .text = Test.string("B"), .package = .{} }, .type = &word, .function = &functions[1] },
    };
    const State = struct {
        interfaces: [2]Type,
        types: [200]Type,
        found: [4][2][200]?*const Itab,

        fn look(state: *@This(), thread: usize) void {
            for (&state.interfaces, &state.found[thread]) |*interface, *found| {
                for (&state.types, found) |*t, *itab| itab.* = zgo_itab(interface, t);
            }
        }
    };
    var state: State = undefined;
    state.interfaces = .{ Test.with(methods[1..]), Test.with(&methods) };
    for (&state.interfaces, 0..) |*interface, i| interface.hash = i;
    for (&state.types, 0..) |*t, i| {
        // Many have to share a slot, and every third has only one method.
        t.* = Test.with(methods[@intFromBool(i % 3 == 0)..]);
        t.hash = i / 8;
    }
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try .spawn(.{}, State.look, .{ &state, i });
    for (threads) |thread| thread.join();

    for (state.found) |found| try std.testing.expect(std.meta.eql(state.found[0], found));
    for (&state.interfaces, state.found[0]) |*interface, found| {
        const wanted = interface.methods.get();
        for (&state.types, found) |*t, itab| {
            if (t.methods.len < wanted.len) {
                try std.testing.expectEqual(null, itab);
                continue;
            }
            try std.testing.expectEqual(interface, itab.?.interface);
            try std.testing.expectEqual(t, itab.?.type);
            for (wanted, itab.?.functions()) |method, f| try std.testing.expectEqual(method.function, f);
        }
    }
    try std.testing.expectEqual(null, zgo_itab(&state.interfaces[0], null));
}
