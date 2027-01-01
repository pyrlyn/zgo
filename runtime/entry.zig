//! The root of libzgort.a, with the entry point of a compiled program.

const std = @import("std");
const memory = @import("memory.zig");
const abi = @import("runtime.zig").abi;
const rc = @import("runtime.zig").rc;
const trace = @import("runtime.zig").trace;
const panics = @import("panic.zig");
const signals = @import("signal.zig");
const scheduler = @import("sched/scheduler.zig");
const timer = @import("timer/timer.zig");
const String = abi.String;

/// Initializes the packages and calls `main.main`. The driver of the compiler
/// makes it.
extern fn zgo_main() callconv(.c) void;
/// It makes these too.
extern const zgo_functions: abi.FunctionLists;
/// Package runtime has these.
extern fn zgo_make_error(kind: panics.ErrorKind, text: [*]const u8, len: i64, to: *abi.Interface) callconv(.c) void;
extern fn zgo_text_of(value: *abi.Interface, text: *String) callconv(.c) panics.TextKind;
extern fn zgo_call_timer(function: *const anyopaque, argument: *const abi.Interface, late: i64) callconv(.c) void;
/// From `zgo build -stack`.
extern const zgo_stack_size: u64;

/// Threads have their own signal stacks (see signal.zig). Those of std are
/// thread-local, and glibc takes such memory from the small stack of the thread.
pub const std_options: std.Options = .{ .signal_stack_size = null };

var arguments: []const [*:0]const u8 = &.{};

export fn main(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    arguments = argv[0..@intCast(argc)];
    trace.functions = zgo_functions;
    panics.hooks = .{ .makeError = &zgo_make_error, .textOf = &zgo_text_of };
    timer.callFunction = &zgo_call_timer;
    if (std.c.getenv("ZGODEBUG")) |settings| memory.configure(std.mem.span(settings));
    signals.start();
    const stack_size = stackSize();
    scheduler.start(.{
        .processors = processorCount(),
        .stack_size = stack_size,
        .first_stack_size = @max(stack_size, 8 << 20),
    }, &runMain, null);
}

fn runMain(_: ?*anyopaque) void {
    zgo_main();
    // The other goroutines end with the program.
    std.process.exit(if (memory.finds_leaks or rc.has_checks) findLeaks() else 0);
}

/// Releases what the variables of all packages refer to. The driver makes it too.
extern fn zgo_clear_variables() callconv(.c) void;

/// For tests of programs that do not leave cycles or goroutines. Returns the exit code.
fn findLeaks() u8 {
    if (rc.has_checks and memory.prints_counts) {
        const counted = rc.debug.counted;
        std.debug.print("rcdebug: {d} objects, {d} retains, {d} releases\n", .{ counted.objects, counted.retains, counted.releases });
    }
    zgo_clear_variables();
    const left = scheduler.finishObjects() orelse return 0;
    if (rc.has_checks) return if (rc.debug.reportLeaks()) 2 else 0;
    if (left == 0) return 0;
    std.debug.print("fatal error: {d} objects are not freed\n", .{left});
    return 2;
}

/// A value that stock Go would not use has no effect.
fn processorCount() usize {
    const count = count: {
        const text = std.c.getenv("GOMAXPROCS") orelse break :count 0;
        break :count std.fmt.parseInt(u31, std.mem.span(text), 10) catch 0;
    };
    return if (count > 0) count else @intCast(zgo_cpu_count());
}

/// For package runtime.
export fn zgo_cpu_count() callconv(.c) i64 {
    return @intCast(std.Thread.getCpuCount() catch 1);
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

/// Stores the value of a variable of the environment, or nothing. Nobody changes it in the
/// memory of C.
export fn zgo_getenv(name: *const String, to: *String) callconv(.c) void {
    for (std.mem.span(std.c.environ)) |variable| {
        const rest = std.mem.cutPrefix(u8, std.mem.span(variable.?), name.get()) orelse continue;
        const value = std.mem.cutPrefix(u8, rest, "=") orelse continue;
        to.* = .{ .ptr = value.ptr, .len = value.len };
        return;
    }
}

export fn zgo_write(file: i32, bytes: [*]const u8, len: i64) callconv(.c) i32 {
    return @intCast(std.c.write(file, bytes, @intCast(len)));
}
