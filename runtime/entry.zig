//! The root of libzgort.a, with the entry point of a compiled program.

const std = @import("std");
const memory = @import("memory.zig");
const abi = @import("runtime.zig").abi;
const trace = @import("runtime.zig").trace;
const String = abi.String;

/// Initializes the packages and calls `main.main`. The driver of the compiler
/// makes it.
extern fn zgo_main() callconv(.c) void;
/// It makes this too.
extern const zgo_functions: abi.FunctionLists;

var arguments: []const [*:0]const u8 = &.{};

export fn main(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    arguments = argv[0..@intCast(argc)];
    trace.functions = zgo_functions;
    trace.last_frame = @frameAddress();
    if (std.c.getenv("ZGODEBUG")) |settings| memory.configure(std.mem.span(settings));
    zgo_main();
    return if (memory.finds_leaks) findLeaks() else 0;
}

/// Releases what the variables of all packages refer to. The driver makes it too.
extern fn zgo_clear_variables() callconv(.c) void;

/// For tests of programs that do not leave cycles.
fn findLeaks() c_int {
    zgo_clear_variables();
    memory.objects.finish();
    if (memory.objects.live == 0) return 0;
    std.debug.print("fatal error: {d} objects are not freed\n", .{memory.objects.live});
    return 2;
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
