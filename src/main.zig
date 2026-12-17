const std = @import("std");
const builtin = @import("builtin");
const versions = @import("versions");
const llvm = @import("codegen/llvm/llvm.zig");
const Writer = std.Io.Writer;

const usage =
    \\zgo is an ahead-of-time Go compiler that uses reference counting.
    \\
    \\Usage: zgo <command>
    \\
    \\Commands:
    \\  help     print this help
    \\  version  print the versions of zgo and of the toolchain that built it
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buffer: [1024]u8 = undefined;
    var out: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buffer);
    var err_buffer: [1024]u8 = undefined;
    var err: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buffer);

    const exit_code = try run(args[@min(1, args.len)..], &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return exit_code;
}

/// Runs one command line, without the program name, and returns the exit code.
fn run(args: []const []const u8, out: *Writer, err: *Writer) Writer.Error!u8 {
    if (args.len == 0) {
        try err.writeAll(usage);
        return 2;
    }
    const command = std.meta.stringToEnum(enum { help, version }, args[0]) orelse {
        try err.print("zgo: unknown command \"{s}\"; run \"zgo help\" for the list\n", .{args[0]});
        return 2;
    };
    if (args.len > 1) {
        try err.print("zgo {t}: unexpected argument \"{s}\"\n", .{ command, args[1] });
        return 2;
    }
    switch (command) {
        .help => try out.writeAll(usage),
        .version => try out.print("zgo {s}\nzig {s}\nllvm {f}\ngo {s}\n", .{
            versions.zgo, builtin.zig_version_string, llvm.version(), versions.go,
        }),
    }
    return 0;
}

fn expectRun(args: []const []const u8, exit_code: u8, out: []const u8, err: []const u8) !void {
    var out_buffer: [1024]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_writer: Writer = .fixed(&out_buffer);
    var err_writer: Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(exit_code, try run(args, &out_writer, &err_writer));
    try std.testing.expectEqualStrings(out, out_writer.buffered());
    try std.testing.expectEqualStrings(err, err_writer.buffered());
}

test "help goes to stdout, missing command is a usage error" {
    try expectRun(&.{"help"}, 0, usage, "");
    try expectRun(&.{}, 2, "", usage);
}

test "unknown commands and extra arguments are errors" {
    try expectRun(&.{"frob"}, 2, "", "zgo: unknown command \"frob\"; run \"zgo help\" for the list\n");
    try expectRun(&.{ "version", "-x" }, 2, "", "zgo version: unexpected argument \"-x\"\n");
}

test {
    _ = llvm;
}
