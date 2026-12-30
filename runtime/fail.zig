const std = @import("std");

/// Ends the program like a run-time panic that nobody recovers.
pub fn fail(comptime text: []const u8, detail: []const u8) noreturn {
    std.debug.print("panic: runtime error: {s}{s}\n", .{ text, detail });
    std.process.exit(2);
}
