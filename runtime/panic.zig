//! Panics, `recover` and `runtime.Goexit`. docs/abi.md#Panics describes them. The texts are
//! those of Go's own runtime.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const goroutine = @import("sched/goroutine.zig");
const interfaces = @import("interface.zig");
const memory = @import("memory.zig");
const printing = @import("print.zig");
const scheduler = @import("sched/scheduler.zig");
const trace = @import("trace.zig");
const Goroutine = goroutine.Goroutine;
const String = abi.String;
const Type = abi.Type;
const Writer = std.Io.Writer;
const allocator = std.heap.smp_allocator;

/// Why the deferred calls of a goroutine run. They are in the order in which they began, as a
/// deferred call can panic too.
pub const Panic = struct {
    older: ?*Panic,
    /// What `recover` returns, with a reference. Nothing for `runtime.Goexit`.
    value: abi.Interface = .{ .table = null, .data = null },
    is_goexit: bool = false,
    /// A deferred call has recovered it, and has not returned yet.
    is_recovered: bool = false,
    /// A newer one has the same value.
    is_repanicked: bool = false,
    /// What its value returns as its text, for the end of the program.
    text: ?String = null,
    /// What unwinding has got to, by the frame pointer.
    frame: usize = 0,
    /// Where the calls return that it has ended.
    calls: std.ArrayList(usize) = .empty,

    /// Adds a panic to those of the goroutine, and ends its calls until a deferred one recovers
    /// the panic. The caller must not have any lock.
    fn start(g: *Goroutine, value: abi.Interface, is_goexit: bool) noreturn {
        const p = allocator.create(Panic) catch memory.outOfMemory();
        p.* = .{ .older = g.panics, .value = value, .is_goexit = is_goexit };
        g.panics = p;
        // A panic in a deferred call uses the same one again. That only matters for what goes on
        // with the older panic later, and it finds the same there.
        g.exception = .{};
        const reason = _Unwind_ForcedUnwind(&g.exception, &visit, g);
        fatal("unwinding has stopped with {d}", .{reason});
    }

    fn end(p: *Panic) void {
        memory.objects().release(@intFromPtr(p.value.data));
        p.calls.deinit(allocator);
        allocator.destroy(p);
    }
};

/// `_Unwind_Exception` of the C++ ABI, which has the largest alignment that C can need.
pub const Exception = extern struct {
    class: u64 align(16) = @bitCast(@as([8]u8, "ZGO\x00GO\x00\x00".*)),
    cleanup: ?*const anyopaque = null,
    /// For the unwinder.
    private: [2]usize = @splat(0),
};

const Context = opaque {};
const Visit = fn (version: c_int, actions: c_int, class: u64, exception: *Exception, context: *Context, argument: ?*anyopaque) callconv(.c) c_int;
extern fn _Unwind_ForcedUnwind(exception: *Exception, visit: *const Visit, argument: ?*anyopaque) callconv(.c) c_int;
extern fn _Unwind_GetIP(context: *Context) callconv(.c) usize;
extern fn _Unwind_GetGR(context: *Context, register: c_int) callconv(.c) usize;

/// The unwinder calls this for each frame before the code there runs that handles panics, and
/// once more when that is done.
fn visit(_: c_int, _: c_int, _: u64, _: *Exception, context: *Context, argument: ?*anyopaque) callconv(.c) c_int {
    const g: *Goroutine = @ptrCast(@alignCast(argument));
    const frame = _Unwind_GetGR(context, switch (builtin.cpu.arch) {
        .aarch64 => 29,
        .x86_64 => 6,
        else => comptime unreachable,
    });
    const newest = g.panics.?;
    // The stack grows down. Where an older one has been already, this goes on with its work.
    var p = newest;
    while (p.older) |older| : (p = older) if (older.frame > frame) break;
    if (p.frame != frame) p.calls.append(allocator, _Unwind_GetIP(context)) catch memory.outOfMemory();
    p.frame = frame;
    newest.frame = frame;
    return 0; // `_URC_NO_REASON`, to go on.
}

/// What the runtime needs of package runtime, which is not there in its own tests.
pub const Hooks = struct {
    makeError: *const fn (kind: ErrorKind, text: [*]const u8, len: i64, to: *abi.Interface) callconv(.c) void,
    textOf: *const fn (value: *abi.Interface, text: *String) callconv(.c) TextKind,
};
pub var hooks: ?Hooks = null;

/// overlay/go1.27/runtime/panic.go has the same numbers.
pub const ErrorKind = enum(i64) { runtime, plain, bounds, assertion, nil };
/// What the value of a panic has as its text: nothing, what its own method has returned, or
/// the value with which that method has panicked.
pub const TextKind = enum(i64) { none, own, panicked };

/// Panics with an error of package runtime.
pub fn fail(comptime format: []const u8, args: anytype) noreturn {
    failWith(.runtime, format, args);
}

/// The same for an error whose text does not start with `runtime error: `.
pub fn failPlain(comptime format: []const u8, args: anytype) noreturn {
    failWith(.plain, format, args);
}

fn failWith(kind: ErrorKind, comptime format: []const u8, args: anytype) noreturn {
    const text = std.fmt.allocPrint(allocator, format, args) catch memory.outOfMemory();
    const g = goroutine.current() orelse {
        const prefix = if (kind == .runtime or kind == .bounds) "runtime error: " else "";
        exit("panic: {s}{s}\n", .{ prefix, text });
    };
    var value: abi.Interface = .{ .table = null, .data = null };
    hooks.?.makeError(kind, text.ptr, @intCast(text.len), &value);
    allocator.free(text);
    Panic.start(g, value, false);
}

/// A program cannot recover from this.
pub fn fatal(comptime format: []const u8, args: anytype) noreturn {
    exit("fatal error: " ++ format ++ "\n{f}", args ++ .{trace.Running{ .frame = @frameAddress() }});
}

fn exit(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    const w = std.debug.lockStderr(&buffer).terminal().writer;
    // Without stderr there is nobody to tell.
    w.print(format, args) catch {};
    w.flush() catch {};
    std.process.exit(2);
}

/// Ends the program because of a panic that nothing has recovered.
fn endProgram(newest: *Panic) noreturn {
    const has = hooks.?;
    var calls: std.ArrayList(usize) = .empty;
    // A panic in these methods starts another one, which is gone again when this goes on.
    var next: ?*Panic = newest;
    while (next) |p| : (next = p.older) {
        calls.appendSlice(allocator, p.calls.items) catch memory.outOfMemory();
        if (p.older) |older| {
            if (!older.is_goexit) calls.append(allocator, trace.of_panic) catch memory.outOfMemory();
            // Like stock Go, this does not look at the values themselves.
            older.is_repanicked = std.meta.eql(older.value, p.value);
            if (older.is_repanicked) continue;
        }
        var text: String = .{};
        switch (has.textOf(&p.value, &text)) {
            .none => {},
            .own => p.text = text,
            .panicked => {
                const t: *const Type = @ptrCast(@alignCast(p.value.table.?));
                const what, const why: String = if (isPlain(t) and t.kind == .string) .{ "", @as(*const String, @ptrCast(@alignCast(p.value.data.?))).* } else .{ "type ", t.name };
                exit("fatal error: panic while printing panic value: {s}{s}\n{f}", .{ what, why.get(), trace.Running{ .calls = calls.items } });
            },
        }
    }
    exit("{f}{f}", .{ All{ .newest = newest }, trace.Running{ .calls = calls.items } });
}

const All = struct {
    newest: *Panic,

    pub fn format(all: All, w: *Writer) Writer.Error!void {
        // The oldest one is the first.
        var last: ?*Panic = null;
        while (last != all.newest) {
            var p = all.newest;
            while (p.older != last) p = p.older.?;
            defer last = p;
            if (p.older) |older| {
                if (older.is_repanicked) continue;
                if (!older.is_goexit) try w.writeByte('\t');
            }
            if (p.is_goexit) continue;
            try w.writeAll("panic: ");
            try if (p.text) |text| writeIndented(w, text) else writeValue(w, p.value);
            if (p.is_recovered) try w.writeAll(if (p.is_repanicked) " [recovered, repanicked]" else " [recovered]");
            try w.writeByte('\n');
        }
    }
};

/// A panic with the value of a basic type shows only the value.
fn isPlain(t: *const Type) bool {
    return t.package.len == 0;
}

fn writeValue(w: *Writer, value: abi.Interface) Writer.Error!void {
    const t: *const Type = @ptrCast(@alignCast(value.table.?));
    const name = t.name.get();
    const what: abi.PrintItem.What = switch (t.kind) {
        .bool => .bool,
        .int, .int8, .int16, .int32, .int64 => .int,
        .uint, .uint8, .uint16, .uint32, .uint64, .uintptr => .uint,
        .float32 => .float32,
        .float64 => .float64,
        .complex64 => .complex64,
        .complex128 => .complex128,
        .string => .string,
        else => return w.print("({s}) 0x{x}", .{ name, @intFromPtr(value.data) }),
    };
    const quote = if (what == .string) "\"" else "";
    // Complex numbers have their own.
    const has_parentheses = what != .complex64 and what != .complex128;
    if (!isPlain(t)) try w.print("{s}{s}{s}", .{ name, if (has_parentheses) "(" else "", quote });
    if (what == .string) {
        try writeIndented(w, @as(*const String, @ptrCast(@alignCast(value.data.?))).*);
    } else {
        var item: abi.PrintItem = .{ .what = what, .words = @splat(0) };
        const bytes = @as([*]const u8, @ptrCast(value.data.?))[0..@intCast(t.size)];
        if (what == .complex64) {
            @memcpy(std.mem.asBytes(&item.words[0])[0..4], bytes[0..4]);
            @memcpy(std.mem.asBytes(&item.words[1])[0..4], bytes[4..8]);
        } else @memcpy(std.mem.asBytes(&item.words)[0..bytes.len], bytes);
        // The value is that of all bits.
        if (what == .int) {
            const unused: u6 = @intCast(64 - 8 * t.size);
            item.words[0] = @bitCast(@as(i64, @bitCast(item.words[0] << unused)) >> unused);
        }
        try printing.write(w, &.{item}, false);
    }
    if (!isPlain(t)) try w.print("{s}{s}", .{ quote, if (has_parentheses) ")" else "" });
}

fn writeIndented(w: *Writer, text: String) Writer.Error!void {
    var lines = std.mem.splitScalar(u8, memory.textOf(text), '\n');
    try w.writeAll(lines.first());
    while (lines.next()) |line| try w.print("\n\t{s}", .{line});
}

// Generated code calls the following functions.

/// Panics with a value of the type, and takes over its reference.
export fn zgo_panic(t: ?*const Type, data: ?*anyopaque) callconv(.c) noreturn {
    if (t == null) failWith(.nil, "runtime error: panic called with nil argument", .{});
    const value: abi.Interface = .{ .table = t, .data = data };
    const g = goroutine.current() orelse {
        var p: Panic = .{ .older = null, .value = value };
        exit("{f}", .{All{ .newest = &p }});
    };
    Panic.start(g, value, false);
}

/// The value of the panic for which the caller was deferred.
export fn zgo_recover() callconv(.c) abi.Interface {
    const nothing: abi.Interface = .{ .table = null, .data = null };
    const g = goroutine.current() orelse return nothing;
    const p = g.panics orelse return nothing;
    if (p.is_recovered or p.is_goexit) return nothing;
    // That of the deferred function.
    var frame = trace.Frame.at(@frameAddress()).before();
    while (@intFromPtr(frame.before()) != p.frame) : (frame = frame.before()) {
        // Code without a name of its own can be between, as that for a method of an interface.
        if (@intFromPtr(frame.before()) > p.frame or trace.startOf(frame.return_address -% 1) != null) return nothing;
    }
    p.is_recovered = true;
    memory.retain(@intFromPtr(p.value.data));
    return p.value;
}

/// The function that handles a panic calls this after each deferred call. If that has
/// recovered the panic, this sets `state` to 1, and the function returns to its caller.
export fn zgo_recovered(state: *i64) callconv(.c) void {
    if (state.* != 0) return;
    const g = goroutine.current().?;
    const frame = g.panics.?.frame;
    if (!g.panics.?.is_recovered) return;
    // Those that the panic has replaced are gone too.
    while (g.panics) |p| {
        if (p.frame > frame) break;
        if (p.is_goexit) {
            // Nothing stops this one.
            p.frame = frame;
            return;
        }
        g.panics = p.older;
        p.end();
    }
    state.* = 1;
}

/// The first function of a goroutine calls this when its panic is not recovered. Returns if the
/// goroutine can end.
export fn zgo_end_panic() callconv(.c) void {
    const g = goroutine.current().?;
    if (!g.panics.?.is_goexit) endProgram(g.panics.?);
    while (g.panics) |p| {
        g.panics = p.older;
        p.end();
    }
    if (g.id == 1) scheduler.endMain();
}

/// For package runtime.
export fn zgo_goexit() callconv(.c) noreturn {
    Panic.start(goroutine.current().?, .{ .table = null, .data = null }, true);
}

export fn zgo_go_of_nil() callconv(.c) noreturn {
    fatal("go of nil func value", .{});
}

export fn zgo_panic_divide() callconv(.c) noreturn {
    fail("integer divide by zero", .{});
}

export fn zgo_panic_shift() callconv(.c) noreturn {
    fail("negative shift amount", .{});
}

export fn zgo_panic_nil() callconv(.c) noreturn {
    fail("invalid memory address or nil pointer dereference", .{});
}

/// `text` has `len` bytes.
export fn zgo_panic_text(text: [*]const u8, len: u64) callconv(.c) noreturn {
    failPlain("{s}", .{text[0..@intCast(len)]});
}

/// `state` is that of a loop over a function when its body was called, or 0
/// after the loop: docs/gsir.md, `panicrange`.
export fn zgo_panic_range(state: i64) callconv(.c) noreturn {
    fail("range function {s}", .{switch (state) {
        0 => "recovered a loop body panic and did not resume panicking",
        -1 => "continued iteration after loop body panic",
        -2 => "continued iteration after whole loop exit",
        else => "continued iteration after function for loop body returned false",
    }});
}

/// `index` is not in range because of `limit`, which is a length, a capacity
/// or another index.
export fn zgo_panic_bounds(index: u64, limit: u64, check: abi.BoundsCheck) callconv(.c) noreturn {
    const signed: i64 = @bitCast(index);
    if (check.signed and signed < 0) switch (check.of) {
        .index => failWith(.bounds, "index out of range [{d}]", .{signed}),
        .high_length, .high_capacity => failWith(.bounds, "slice bounds out of range [:{d}]", .{signed}),
        .low => failWith(.bounds, "slice bounds out of range [{d}:]", .{signed}),
        .max_length, .max_capacity => failWith(.bounds, "slice bounds out of range [::{d}]", .{signed}),
        .high_max => failWith(.bounds, "slice bounds out of range [:{d}:]", .{signed}),
        .low_high => failWith(.bounds, "slice bounds out of range [{d}::]", .{signed}),
        .array_length => unreachable,
    };
    switch (check.of) {
        .index => failWith(.bounds, "index out of range [{d}] with length {d}", .{ index, limit }),
        .high_length => failWith(.bounds, "slice bounds out of range [:{d}] with length {d}", .{ index, limit }),
        .high_capacity => failWith(.bounds, "slice bounds out of range [:{d}] with capacity {d}", .{ index, limit }),
        .low => failWith(.bounds, "slice bounds out of range [{d}:{d}]", .{ index, limit }),
        .max_length => failWith(.bounds, "slice bounds out of range [::{d}] with length {d}", .{ index, limit }),
        .max_capacity => failWith(.bounds, "slice bounds out of range [::{d}] with capacity {d}", .{ index, limit }),
        .high_max => failWith(.bounds, "slice bounds out of range [:{d}:{d}]", .{ index, limit }),
        .low_high => failWith(.bounds, "slice bounds out of range [{d}:{d}:]", .{ index, limit }),
        .array_length => failWith(.bounds, "cannot convert slice with length {d} to array or pointer to array with length {d}", .{ limit, index }),
    }
}

/// An interface of the type `interface` holds a value of the type `dynamic`,
/// or is nil, and not the type that the program asserted.
export fn zgo_panic_assertion(interface: *const Type, dynamic: ?*const Type, asserted: *const Type) callconv(.c) noreturn {
    const prefix = "interface conversion: ";
    const wanted = asserted.name.get();
    const found = dynamic orelse {
        // Stock Go does not name the interface in this case.
        const from = if (asserted.kind == .interface) "interface" else interface.name.get();
        failWith(.assertion, prefix ++ "{s} is nil, not {s}", .{ from, wanted });
    };
    const name = found.name.get();
    if (asserted.kind == .interface) failWith(.assertion, prefix ++ "{s} is not {s}: missing method {s}", .{ name, wanted, interfaces.missingMethod(found, asserted) });
    failWith(.assertion, prefix ++ "{s} is {s}, not {s}{s}", .{ interface.name.get(), name, wanted, if (!std.mem.eql(u8, name, wanted))
        ""
    else if (std.mem.eql(u8, found.package.get(), asserted.package.get()))
        " (types from different scopes)"
    else
        " (types from different packages)" });
}
