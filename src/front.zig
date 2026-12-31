//! Runs `zgo-front`, and reads the GSIR that it writes.

const std = @import("std");
const gsir = @import("gsir/gsir.zig");
const Directories = @import("codegen/llvm/debug.zig").Directories;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Front = struct {
    io: Io,
    gpa: Allocator,
    err: *Io.Writer,
    /// A directory with the files, and for what the backend makes from them.
    work: []const u8,
    /// The files of the packages on the command line.
    names: []const []const u8,

    pub const Options = struct {
        /// Also the names of local variables.
        variables: bool = false,
    };

    /// Null after it has written what is wrong.
    pub fn run(init: std.process.Init, packages: []const []const u8, options: Options, err: *Io.Writer) !?Front {
        const io = init.io;
        const arena = init.arena.allocator();

        // Only for this user: the frontend's output is read back.
        const parent = init.environ_map.get("TMPDIR") orelse "/tmp";
        const work = try std.fmt.allocPrint(arena, "{s}/zgo-{x}", .{ parent, randomNumber(io) });
        Io.Dir.cwd().createDir(io, work, .fromMode(0o700)) catch |e| {
            try err.print("zgo: cannot create {s}: {t}\n", .{ work, e });
            return null;
        };
        var front: Front = .{ .io = io, .gpa = init.gpa, .err = err, .work = work, .names = &.{} };
        var done = false;
        defer if (!done) front.deinit();

        const bin = try std.process.executableDirPathAlloc(io, arena);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ try std.fs.path.join(arena, &.{ bin, "zgo-front" }), "encode", "-o", work });
        if (options.variables) try argv.append(arena, "-g");
        try argv.append(arena, "--");
        try argv.appendSlice(arena, packages);
        const result = std.process.run(arena, io, .{ .argv = argv.items }) catch |e| {
            try err.print("zgo: cannot run {s}: {t}\n", .{ argv.items[0], e });
            return null;
        };
        try err.writeAll(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return null;

        var names: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (lines.next()) |name| try names.append(arena, name);
        front.names = names.items;
        done = true;
        return front;
    }

    pub fn deinit(front: *const Front) void {
        Io.Dir.cwd().deleteTree(front.io, front.work) catch {};
    }

    /// The real directories of the source files, by the directory in their
    /// names.
    pub fn directories(front: *const Front, arena: Allocator) !Directories {
        // As in frontend/main.go.
        const path = try std.fs.path.join(arena, &.{ front.work, ":directories" });
        const text = try Io.Dir.cwd().readFileAlloc(front.io, path, arena, .unlimited);
        var result: Directories = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const name, const directory = std.mem.cutScalar(u8, line, '\t') orelse continue;
            try result.put(arena, name, directory);
        }
        return result;
    }

    /// Reads and checks a file. Null after it has written what is wrong.
    pub fn read(front: *const Front, arena: Allocator, name: []const u8) !?gsir.File {
        const path = try std.fs.path.join(arena, &.{ front.work, name });
        const bytes = try Io.Dir.cwd().readFileAlloc(front.io, path, arena, .unlimited);
        var problem: gsir.Problem = .{};
        return check(arena, front.gpa, bytes, &problem) catch |e| switch (e) {
            error.BadGsir => {
                try front.err.print("zgo: {s}: {f}\n", .{ name, problem });
                return null;
            },
            else => return e,
        };
    }

    fn check(arena: Allocator, gpa: Allocator, bytes: []const u8, problem: *gsir.Problem) !gsir.File {
        const file = try gsir.decode(arena, bytes, problem);
        try gsir.verify(arena, gpa, &file, problem);
        return file;
    }
};

/// The name of the file of a package. An upper-case letter becomes `!` and the
/// lower-case one, for file systems that ignore the case.
pub fn fileName(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    for (path) |c| {
        if (std.ascii.isUpper(c)) try name.append(arena, '!');
        try name.append(arena, std.ascii.toLower(c));
    }
    try name.appendSlice(arena, ".gsir");
    return name.items;
}

fn randomNumber(io: Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return @bitCast(bytes);
}
