//! The root of libzgort.a, with the entry point of a compiled program.

const std = @import("std");
const String = @import("runtime.zig").abi.String;

/// Initializes the packages and calls `main.main`. The driver of the compiler
/// makes it.
extern fn zgo_main() callconv(.c) void;

var arguments: []const [*:0]const u8 = &.{};

export fn main(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    arguments = argv[0..@intCast(argc)];
    zgo_main();
    return 0;
}

/// The number of arguments, with the name of the program.
export fn zgo_argument_count() callconv(.c) i64 {
    return @intCast(arguments.len);
}

/// Stores an argument. The system keeps its bytes until the program ends.
export fn zgo_argument(i: i64, to: *String) callconv(.c) void {
    const text = std.mem.span(arguments[@intCast(i)]);
    to.* = .{ .ptr = text.ptr, .len = text.len };
}
