//! `zgo dump`: prints what the parts of the compiler pass on to each other.

const std = @import("std");
const ir = @import("gsir/gsir.zig");
const mir = @import("mir/mir.zig");
const Io = std.Io;

/// Runs the frontend on the packages and prints their GSIR. Returns the exit
/// code.
pub fn gsir(init: std.process.Init, packages: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();

    // Only for this user: the frontend's output is read back.
    const parent = init.environ_map.get("TMPDIR") orelse "/tmp";
    const work = try std.fmt.allocPrint(arena, "{s}/zgo-{x}", .{ parent, randomNumber(io) });
    Io.Dir.cwd().createDir(io, work, .fromMode(0o700)) catch |e| {
        try err.print("zgo: cannot create {s}: {t}\n", .{ work, e });
        return 1;
    };
    defer Io.Dir.cwd().deleteTree(io, work) catch {};

    const bin = try std.process.executableDirPathAlloc(io, arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ try std.fs.path.join(arena, &.{ bin, "zgo-front" }), "encode", "-o", work, "--" });
    try argv.appendSlice(arena, packages);
    const front = std.process.run(arena, io, .{ .argv = argv.items }) catch |e| {
        try err.print("zgo: cannot run {s}: {t}\n", .{ argv.items[0], e });
        return 1;
    };
    try err.writeAll(front.stderr);
    if (front.term != .exited or front.term.exited != 0) return 1;

    var names = std.mem.tokenizeScalar(u8, front.stdout, '\n');
    while (names.next()) |name| {
        const bytes = try Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ work, name }), arena, .unlimited);
        var problem: ir.Problem = .{};
        const file = read(arena, init.gpa, bytes, &problem) catch |e| switch (e) {
            error.BadGsir => {
                try err.print("zgo: {s}: {f}\n", .{ name, problem });
                return 1;
            },
            else => return e,
        };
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

fn read(arena: std.mem.Allocator, gpa: std.mem.Allocator, bytes: []const u8, problem: *ir.Problem) !ir.File {
    const file = try ir.decode(arena, bytes, problem);
    try ir.verify(arena, gpa, &file, problem);
    return file;
}

fn randomNumber(io: Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return @bitCast(bytes);
}
