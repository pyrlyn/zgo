//! The root of libzgort.a, with the entry point of a compiled program.

const std = @import("std");
const memory = @import("memory.zig");
const abi = @import("runtime.zig").abi;
const rc = @import("runtime.zig").rc;
const trace = @import("runtime.zig").trace;
const Goroutine = @import("sched/goroutine.zig").Goroutine;
const Pool = @import("sched/stack.zig").Pool;
const overflow = @import("sched/overflow.zig");
const String = abi.String;

/// Initializes the packages and calls `main.main`. The driver of the compiler
/// makes it.
extern fn zgo_main() callconv(.c) void;
/// It makes these too.
extern const zgo_functions: abi.FunctionLists;
/// From `zgo build -stack`.
extern const zgo_stack_size: u64;

var arguments: []const [*:0]const u8 = &.{};

export fn main(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    arguments = argv[0..@intCast(argc)];
    trace.functions = zgo_functions;
    if (std.c.getenv("ZGODEBUG")) |settings| memory.configure(std.mem.span(settings));
    overflow.watch();
    var pool: Pool = .init(@max(stackSize(), 8 << 20));
    const stack = pool.take() catch memory.outOfMemory();
    Goroutine.init(stack, 1, &runMain, null).@"resume"();
    return if (memory.finds_leaks or rc.has_checks) findLeaks() else 0;
}

fn runMain(_: ?*anyopaque) void {
    zgo_main();
}

/// Releases what the variables of all packages refer to. The driver makes it too.
extern fn zgo_clear_variables() callconv(.c) void;

/// For tests of programs that do not leave cycles.
fn findLeaks() c_int {
    if (rc.has_checks and memory.prints_counts) {
        const counted = rc.debug.counted;
        std.debug.print("rcdebug: {d} objects, {d} retains, {d} releases\n", .{ counted.objects, counted.retains, counted.releases });
    }
    zgo_clear_variables();
    memory.objects.finish();
    if (rc.has_checks) return if (rc.debug.reportLeaks()) 2 else 0;
    if (memory.objects.live == 0) return 0;
    std.debug.print("fatal error: {d} objects are not freed\n", .{memory.objects.live});
    return 2;
}

fn stackSize() usize {
    const text = std.c.getenv("ZGOSTACK") orelse return zgo_stack_size;
    return abi.stack_size.parse(std.mem.span(text)) orelse {
        std.debug.print("fatal error: malformed ZGOSTACK; it has to be {s}\n", .{abi.stack_size.allowed});
        std.process.exit(2);
    };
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
