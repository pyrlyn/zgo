//! For the programs that call functions which can panic.

const std = @import("std");

/// Prints the name of a function, the arguments, and what a function prints
/// with the arguments. It runs in a new process, since a panic ends it, and
/// nothing that it changes stays.
pub fn attempt(name: []const u8, args: anytype, function: anytype, function_args: anytype) !void {
    print("{s}", .{name});
    inline for (args) |arg| print(" {d}", .{arg});
    print("\n", .{});
    const child = std.c.fork();
    if (child < 0) return error.Fork;
    if (child == 0) {
        // Panics write to standard error.
        if (std.c.dup2(1, 2) < 0) std.process.exit(100);
        @call(.auto, function, function_args);
        std.process.exit(0);
    }
    var status: c_int = undefined;
    if (std.c.waitpid(child, &status, 0) != child) return error.Wait;
    const s: u32 = @bitCast(status);
    if (s & 0x7f != 0) print("signal {d}\n", .{s & 0x7f}) else print("exit {d}\n", .{s >> 8 & 0xff});
}

pub fn print(comptime format: []const u8, args: anytype) void {
    var buffer: [16384]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch unreachable;
    if (std.c.write(1, text.ptr, text.len) != text.len) std.process.exit(101);
}
