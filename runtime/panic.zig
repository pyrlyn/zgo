//! Run-time panics. Until T34 they end the program, with the text of Go's own
//! runtime.

const std = @import("std");
const abi = @import("abi.zig");
const trace = @import("trace.zig");
const interfaces = @import("interface.zig");
const Type = abi.Type;

/// Ends the program like a panic that nobody recovers.
pub fn fail(comptime format: []const u8, args: anytype) noreturn {
    end("panic: " ++ format, args);
}

fn end(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    print(stderr.terminal().writer, format, args) catch {};
    std.process.exit(2);
}

fn print(w: *std.Io.Writer, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
    try w.print(format ++ "\n", args);
    try trace.print(w, @frameAddress());
    try w.flush();
}

// Generated code calls the following functions.

/// A program cannot recover from this one.
export fn zgo_go_of_nil() callconv(.c) noreturn {
    end("fatal error: go of nil func value", .{});
}

export fn zgo_panic_divide() callconv(.c) noreturn {
    fail("runtime error: integer divide by zero", .{});
}

export fn zgo_panic_shift() callconv(.c) noreturn {
    fail("runtime error: negative shift amount", .{});
}

export fn zgo_panic_nil() callconv(.c) noreturn {
    fail("runtime error: invalid memory address or nil pointer dereference", .{});
}

/// `text` has `len` bytes.
export fn zgo_panic_text(text: [*]const u8, len: u64) callconv(.c) noreturn {
    fail("{s}", .{text[0..@intCast(len)]});
}

/// `state` is that of a loop over a function when its body was called, or 0
/// after the loop: docs/gsir.md, `panicrange`.
export fn zgo_panic_range(state: i64) callconv(.c) noreturn {
    fail("runtime error: range function {s}", .{switch (state) {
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
        .index => fail("runtime error: index out of range [{d}]", .{signed}),
        .high_length, .high_capacity => fail("runtime error: slice bounds out of range [:{d}]", .{signed}),
        .low => fail("runtime error: slice bounds out of range [{d}:]", .{signed}),
        .max_length, .max_capacity => fail("runtime error: slice bounds out of range [::{d}]", .{signed}),
        .high_max => fail("runtime error: slice bounds out of range [:{d}:]", .{signed}),
        .low_high => fail("runtime error: slice bounds out of range [{d}::]", .{signed}),
        .array_length => unreachable,
    };
    switch (check.of) {
        .index => fail("runtime error: index out of range [{d}] with length {d}", .{ index, limit }),
        .high_length => fail("runtime error: slice bounds out of range [:{d}] with length {d}", .{ index, limit }),
        .high_capacity => fail("runtime error: slice bounds out of range [:{d}] with capacity {d}", .{ index, limit }),
        .low => fail("runtime error: slice bounds out of range [{d}:{d}]", .{ index, limit }),
        .max_length => fail("runtime error: slice bounds out of range [::{d}] with length {d}", .{ index, limit }),
        .max_capacity => fail("runtime error: slice bounds out of range [::{d}] with capacity {d}", .{ index, limit }),
        .high_max => fail("runtime error: slice bounds out of range [:{d}:{d}]", .{ index, limit }),
        .low_high => fail("runtime error: slice bounds out of range [{d}:{d}:]", .{ index, limit }),
        .array_length => fail("runtime error: cannot convert slice with length {d} to array or pointer to array with length {d}", .{ limit, index }),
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
        fail(prefix ++ "{s} is nil, not {s}", .{ from, wanted });
    };
    const name = found.name.get();
    if (asserted.kind == .interface) fail(prefix ++ "{s} is not {s}: missing method {s}", .{ name, wanted, interfaces.missingMethod(found, asserted) });
    fail(prefix ++ "{s} is {s}, not {s}{s}", .{ interface.name.get(), name, wanted, if (!std.mem.eql(u8, name, wanted))
        ""
    else if (std.mem.eql(u8, found.package.get(), asserted.package.get()))
        " (types from different scopes)"
    else
        " (types from different packages)" });
}
