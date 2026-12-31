//! `zgo dump`: prints what the parts of the compiler pass on to each other.

const std = @import("std");
const ir = @import("gsir/gsir.zig");
const mir = @import("mir/mir.zig");
const Front = @import("front.zig").Front;
const Io = std.Io;

/// Runs the frontend on the packages and prints their GSIR. Returns the exit
/// code.
pub fn gsir(init: std.process.Init, packages: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const front = try Front.run(init, packages, .{}, err) orelse return 1;
    defer front.deinit();
    for (front.names) |name| {
        const file = try front.read(init.arena.allocator(), name) orelse return 1;
        try ir.writeText(init.gpa, &file, out);
    }
    return 0;
}

/// Reads a file with the text of MIR, checks it and prints it. Returns the
/// exit code.
pub fn mirFile(init: std.process.Init, path: []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const text = Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited) catch |e| {
        try err.print("zgo: cannot read {s}: {t}\n", .{ path, e });
        return 1;
    };
    var problem: mir.Problem = .{};
    const module = readMir(arena, init.gpa, text, &problem) catch |e| switch (e) {
        error.BadMir => {
            try err.print("zgo: {s}: {f}\n", .{ path, problem });
            return 1;
        },
        else => return e,
    };
    try mir.write(&module, out);
    return 0;
}

fn readMir(arena: std.mem.Allocator, gpa: std.mem.Allocator, text: []const u8, problem: *mir.Problem) !mir.Module {
    const module = try mir.parse(arena, text, problem);
    try mir.verify(gpa, &module, problem);
    return module;
}
