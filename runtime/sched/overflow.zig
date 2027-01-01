//! Ends the program with the error of stock Go when a goroutine has used its whole stack.

const std = @import("std");
const builtin = @import("builtin");
const trace = @import("../trace.zig");
const goroutine = @import("goroutine.zig");
const posix = std.posix;

/// The handler needs one, as the other stack is full. Each thread has its own.
pub const SignalStack = [64 << 10]u8;

/// Gives the thread that calls this a stack for the handler.
pub fn useStack(memory: *align(16) SignalStack) void {
    const stack: std.c.stack_t = .{ .sp = memory, .flags = 0, .size = memory.len };
    // Without it the system ends the program when a stack is full.
    _ = std.c.sigaltstack(&stack, null);
}

/// Before the memory of the handler's stack is gone.
pub fn leaveStack() void {
    _ = std.c.sigaltstack(&.{ .sp = undefined, .flags = std.c.SS.DISABLE, .size = @sizeOf(SignalStack) }, null);
}

/// Finds when a goroutine uses the guard of its stack.
pub fn watch() void {
    const action: posix.Sigaction = .{
        .handler = .{ .sigaction = onFault },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO | posix.SA.ONSTACK,
    };
    // macOS has the second one for memory that is mapped.
    posix.sigaction(.SEGV, &action, null);
    posix.sigaction(.BUS, &action, null);
}

fn onFault(signal: posix.SIG, info: *const posix.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    const address = @intFromPtr(if (builtin.os.tag == .linux) info.fields.sigfault.addr else info.addr);
    if (goroutine.current()) |g| if (g.stack.guards(address)) {
        const registers = std.debug.cpu_context.fromPosixSignalContext(context).?;
        var buffer: [1024]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer);
        print(stderr.terminal().writer, g, &registers) catch {};
        // Nothing else may run in a handler.
        std.c._exit(2);
    };
    // The instruction runs again, and then the system ends the program.
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(signal, &default, null);
}

fn print(w: *std.Io.Writer, g: *const goroutine.Goroutine, registers: *const std.debug.cpu_context.Native) std.Io.Writer.Error!void {
    const is_arm = builtin.cpu.arch == .aarch64;
    const sp = if (is_arm) registers.sp else registers.gprs.get(.rsp);
    try w.print("runtime: goroutine stack exceeds {d}-byte limit\n", .{g.stack.high - g.stack.low});
    try w.print("runtime: sp=0x{x} stack=[0x{x}, 0x{x}]\nfatal error: stack overflow\n", .{ sp, g.stack.low, g.stack.high });
    // A function that has not stored the frame pointer yet is not in the chain of frames.
    const pc = registers.getPc();
    const return_address: ?usize = if (is_arm) address: {
        const start = trace.startOf(pc) orelse break :address null;
        const code = @as([*]const u32, @ptrFromInt(start))[0 .. (pc - start) / 4];
        // `add x29, sp, #n`
        for (code) |instruction| if (instruction & 0xffc003ff == 0x910003fd) break :address null;
        break :address registers.x[30];
    } else if (trace.startOf(pc) == pc and g.stack.contains(sp)) @as(*const usize, @ptrFromInt(sp)).* else null;
    try trace.printFrom(w, pc + 1, return_address, registers.getFp());
    try w.flush();
}
