//! Stack traces of the functions of Go, from the tables that the compiler makes
//! of them and the frame pointers, which all of them keep.

const std = @import("std");
const abi = @import("abi.zig");
const goroutine = @import("sched/goroutine.zig");
const Goroutine = goroutine.Goroutine;
const Stack = @import("sched/stack.zig").Stack;
const Writer = std.Io.Writer;

/// The functions of the program, which entry.zig sets.
pub var functions: abi.FunctionLists = .{};

/// So many calls are printed at each end of a long trace, as in stock Go.
const max_calls = 50;

/// What the frame pointer points to.
pub const Frame = extern struct {
    caller: usize,
    /// In the caller.
    return_address: usize,

    pub fn at(address: usize) *const Frame {
        return @ptrFromInt(address);
    }

    pub fn before(frame: *const Frame) *const Frame {
        return at(frame.caller);
    }
};

/// Instead of an address, for a place where deferred calls ran because of a panic.
pub const of_panic = 1;

/// Prints the current goroutine with its calls, from the last one on. Only goroutines have
/// traces.
pub const Running = struct {
    /// What comes before those that led to the frame: the addresses after them, or `of_panic`.
    calls: []const usize = &.{},
    frame: usize = 0,

    pub fn format(running: Running, w: *Writer) Writer.Error!void {
        const g = goroutine.current() orelse return;
        return printCalls(w, g, "running", .{ .stack = g.stack, .list = running.calls, .frame = running.frame });
    }
};

/// Prints the current goroutine in code that a signal has stopped. `address` is behind its instruction. If
/// its frame is not in the chain yet, `return_address` is the place after its call.
pub fn printFrom(w: *Writer, address: usize, return_address: ?usize, frame: usize) Writer.Error!void {
    return w.print("{f}", .{Running{ .calls = &.{ address, return_address orelse 0 }, .frame = frame }});
}

/// Prints the calls of a goroutine that no thread runs.
pub fn printParked(w: *Writer, g: *const Goroutine) Writer.Error!void {
    return printCalls(w, g, g.reason.text(), .{ .stack = g.stack, .frame = g.frame() });
}

/// Prints a goroutine that another thread runs.
pub fn printElsewhere(w: *Writer, g: *const Goroutine) Writer.Error!void {
    try printHead(w, g, "running");
    try w.writeAll("\tgoroutine running on other thread; stack unavailable\n");
    try printCreation(w, g);
}

fn printHead(w: *Writer, g: *const Goroutine, state: []const u8) Writer.Error!void {
    return w.print("\ngoroutine {d} [{s}{s}]:\n", .{ g.id, state, if (g.locks > 0) ", locked to thread" else "" });
}

fn printCalls(w: *Writer, g: *const Goroutine, state: []const u8, calls: Calls) Writer.Error!void {
    try printHead(w, g, state);
    var all = calls;
    var count: usize = 0;
    while (all.next()) |_| count += 1;
    all = calls;
    for (0..count) |i| {
        const call = all.next().?;
        if (count > 2 * max_calls and i >= max_calls and i < count - max_calls) {
            if (i == max_calls) try w.print("...{d} frames elided...\n", .{count - 2 * max_calls});
            continue;
        }
        try call.print(w);
    }
    return printCreation(w, g);
}

fn printCreation(w: *Writer, g: *const Goroutine) Writer.Error!void {
    var creation: Calls = .{ .stack = g.stack, .frame = 0, .list = &.{g.created_at} };
    const call = creation.next() orelse return;
    try w.print("created by {s} in goroutine {d}\n", .{ call.name(), g.parent });
    // It does not matter which calls are inlined here.
    try call.printPlace(w);
}

/// The first calls of a stack trace, for `printStack`. The rest is 0.
pub fn collect(comptime len: usize, first: usize) [len]usize {
    var stack: [len]usize = @splat(0);
    // Tests have no goroutine.
    const g = goroutine.current() orelse return stack;
    var calls: Calls = .{ .stack = g.stack, .frame = first };
    for (&stack) |*address| address.* = calls.take() orelse break;
    return stack;
}

/// Prints the calls of the program in a stack.
pub fn printStack(w: *Writer, stack: []const usize) Writer.Error!void {
    // There are no frames, so it does not matter which stack it was.
    var calls: Calls = .{ .stack = undefined, .list = stack, .frame = 0 };
    while (calls.next()) |call| try call.print(w);
}

/// The calls of Go in the stack of a goroutine, from the last one on.
const Calls = struct {
    stack: Stack,
    /// Addresses after calls that come before those in the frames, `of_panic`, or 0 for nothing.
    list: []const usize = &.{},
    frame: usize,
    /// The function at the last address, and the number of the next place in it, or 0.
    function: Found = undefined,
    place: u32 = 0,

    fn next(calls: *Calls) ?Call {
        while (calls.place == 0) {
            // The call is before the address to which it returns.
            const address = calls.take() orelse return null;
            if (address == of_panic) return .{ .is_panic = true };
            calls.function = find(address -% 1) orelse continue;
            calls.place = calls.function.placeNumber();
        }
        const place = calls.function.placeAt(calls.place);
        // A call that is inlined comes before the one of the function around it.
        calls.place = place.caller;
        return .{ .function = calls.function, .place = place };
    }

    fn take(calls: *Calls) ?usize {
        if (calls.list.len > 0) {
            defer calls.list = calls.list[1..];
            return calls.list[0];
        }
        const frame = calls.frame;
        // Code of C can use the register for something else.
        if (frame == 0 or !calls.stack.contains(frame) or frame % @alignOf(usize) != 0) return null;
        const saved: *const [2]usize = @ptrFromInt(frame);
        // The stack grows down.
        calls.frame = if (saved[0] > frame) saved[0] else 0;
        return saved[1];
    }
};

const Call = struct {
    /// It is `of_panic`, and has nothing else.
    is_panic: bool = false,
    function: Found = undefined,
    place: Place = undefined,

    fn print(call: Call, w: *Writer) Writer.Error!void {
        if (call.is_panic) return w.writeAll("panic(...)\n");
        try w.print("{s}(...)\n", .{call.name()});
        try call.printPlace(w);
    }

    fn name(call: Call) []const u8 {
        return call.function.string(call.place.function);
    }

    fn printPlace(call: Call, w: *Writer) Writer.Error!void {
        const f = call.function;
        try w.print("\t{s}:{d}", .{ f.string(call.place.file), call.place.line });
        if (call.place.caller == 0) try w.print(" +0x{x}", .{f.offset + 1});
        try w.writeByte('\n');
    }
};

/// Where the code of the function at an address begins.
pub fn startOf(address: usize) ?usize {
    const found = find(address) orelse return null;
    return address - found.offset;
}

const Found = struct {
    strings: [*:0]const u8,
    lines: [*]const u8,
    offset: u32,

    /// The number of the place at the offset, or 0.
    fn placeNumber(found: Found) u32 {
        var r: Decoder = .{ .next = found.lines };
        _ = r.int(); // The size of the code.
        for (0..r.int()) |_| _ = Place.read(&r);
        var number: u32 = 0;
        var start: u32 = 0;
        for (0..r.int()) |_| {
            start += r.int();
            const next = r.int();
            // A signal can stop a function before its first statement.
            if (start > found.offset and number != 0) break;
            number = next;
        }
        return number;
    }

    fn placeAt(found: Found, number: u32) Place {
        var r: Decoder = .{ .next = found.lines };
        _ = r.int();
        _ = r.int(); // How many there are.
        for (1..number) |_| _ = Place.read(&r);
        return .read(&r);
    }

    fn string(found: Found, offset: u32) []const u8 {
        return std.mem.span(found.strings[offset..]);
    }
};

/// The function with the code at `address`.
fn find(address: usize) ?Found {
    for (functions.get()) |list| for (list.functions.get()) |function| {
        const start = @intFromPtr(function.code);
        if (address < start) continue;
        var r: Decoder = .{ .next = function.lines };
        const offset = address - start;
        if (offset < r.int()) return .{ .strings = list.strings, .lines = function.lines, .offset = @intCast(offset) };
    };
    return null;
}

/// Where a call is.
const Place = struct {
    /// Offsets in the strings of the list.
    function: u32,
    file: u32,
    line: u32,
    /// The number of the place, from 1, of the call that is inlined, or 0.
    caller: u32,

    fn read(r: *Decoder) Place {
        return .{ .function = r.int(), .file = r.int(), .line = r.int(), .caller = r.int() };
    }
};

/// Reads numbers in the format ULEB128.
const Decoder = struct {
    next: [*]const u8,

    fn int(d: *Decoder) u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        while (true) : (shift += 7) {
            const byte = d.next[0];
            d.next += 1;
            result |= @as(u32, byte & 0x7f) << shift;
            if (byte < 0x80) return result;
        }
    }
};
