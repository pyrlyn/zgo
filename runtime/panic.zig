//! Run-time panics. Until T34 they end the program, with the text of Go's own
//! runtime.

const std = @import("std");
const abi = @import("abi.zig");
const Type = abi.Type;

/// Ends the program like a panic that nobody recovers.
pub fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print("panic: " ++ format ++ "\n", args);
    std.process.exit(2);
}

// Generated code calls the following functions.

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
    if (asserted.kind == .interface) fail(prefix ++ "{s} is not {s}: missing method {s}", .{ name, wanted, missingMethod(found, asserted) });
    fail(prefix ++ "{s} is {s}, not {s}{s}", .{ interface.name.get(), name, wanted, if (!std.mem.eql(u8, name, wanted))
        ""
    else if (std.mem.eql(u8, found.package.get(), asserted.package.get()))
        " (types from different scopes)"
    else
        " (types from different packages)" });
}

/// The first method of the interface that the type does not have.
fn missingMethod(t: *const Type, interface: *const Type) []const u8 {
    const methods = t.methods.get();
    // Both are in the same order.
    var i: usize = 0;
    return for (interface.methods.get()) |wanted| {
        while (i < methods.len and !sameMethod(methods[i], wanted)) i += 1;
        if (i == methods.len) break wanted.name.text.get();
    } else unreachable;
}

fn sameMethod(a: abi.Method, b: abi.Method) bool {
    return a.type == b.type and std.mem.eql(u8, a.name.text.get(), b.name.text.get()) and
        std.mem.eql(u8, a.name.package.get(), b.name.package.get());
}

test "the method that a type does not have" {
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
