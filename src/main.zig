const std = @import("std");
const builtin = @import("builtin");
const versions = @import("versions");
const llvm = @import("codegen/llvm/llvm.zig");
const build = @import("build.zig");
const dump = @import("dump.zig");
const missing = @import("missing.zig");
const Writer = std.Io.Writer;

const usage =
    \\zgo is an ahead-of-time Go compiler that uses reference counting.
    \\
    \\Usage: zgo <command>
    \\
    \\Commands:
    \\  build [-o file] [-O0|-O1|-O2|-O3] [-g] [-m] [-rcdebug] [-stack=size] [package or files]
    \\           make an executable from a main package and what it imports;
    \\           the default is -O2 and the package in the current directory
    \\           -g keeps what a debugger needs
    \\           -m prints which objects of the package are on the stack, and
    \\              why the others are on the heap
    \\           -rcdebug finds wrong counts of references while the program runs
    \\           -stack sets the size of the stacks of goroutines
    \\  dump gsir [packages]
    \\           print what the frontend makes of the packages, as text;
    \\           GOOS and GOARCH select the target, as for the go command
    \\  dump missing [packages]
    \\           print the functions and variables without code that the packages
    \\           and what they import have, and that nothing provides
    \\  dump mir [packages or file]
    \\           print the MIR of the packages with the counts of references;
    \\           a file with the text of MIR, which ends in .mir, is checked
    \\  help     print this help
    \\  version  print the versions of zgo and of the toolchain that built it
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buffer: [usage.len + 256]u8 = undefined;
    var out: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buffer);
    var err_buffer: [usage.len + 256]u8 = undefined;
    var err: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buffer);

    const exit_code = try run(init, args[@min(1, args.len)..], &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return exit_code;
}

/// Runs one command line, without the program name, and returns the exit code.
fn run(init: std.process.Init, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    if (args.len == 0) {
        try err.writeAll(usage);
        return 2;
    }
    const command = std.meta.stringToEnum(enum { build, dump, help, version }, args[0]) orelse {
        try err.print("zgo: unknown command \"{s}\"; run \"zgo help\" for the list\n", .{args[0]});
        return 2;
    };
    if (command == .build) return build.run(init, args[1..], err);
    if (command == .dump) {
        const what = std.meta.stringToEnum(enum { gsir, missing, mir }, if (args.len > 1) args[1] else "") orelse {
            try err.writeAll("zgo dump: say what to print: gsir, missing or mir\n");
            return 2;
        };
        if (what == .gsir) return dump.gsir(init, args[2..], out, err);
        if (what == .missing) return missing.dump(init, args[2..], out, err);
        if (args.len == 3 and std.mem.endsWith(u8, args[2], ".mir")) return dump.mirFile(init, args[2], out, err);
        return build.dumpMir(init, args[2..], out, err);
    }
    if (args.len > 1) {
        try err.print("zgo {t}: unexpected argument \"{s}\"\n", .{ command, args[1] });
        return 2;
    }
    switch (command) {
        .build, .dump => unreachable,
        .help => try out.writeAll(usage),
        .version => try out.print("zgo {s}\nzig {s}\nllvm {f}\ngo {s}\n", .{
            versions.zgo, builtin.zig_version_string, llvm.version(), versions.go,
        }),
    }
    return 0;
}

fn expectRun(args: []const []const u8, exit_code: u8, out: []const u8, err: []const u8) !void {
    var out_buffer: [usage.len + 256]u8 = undefined;
    var err_buffer: [usage.len + 256]u8 = undefined;
    var out_writer: Writer = .fixed(&out_buffer);
    var err_writer: Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(exit_code, try run(undefined, args, &out_writer, &err_writer));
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
    try expectRun(&.{"dump"}, 2, "", "zgo dump: say what to print: gsir, missing or mir\n");
    try expectRun(&.{ "dump", "x" }, 2, "", "zgo dump: say what to print: gsir, missing or mir\n");
}

test {
    _ = llvm;
    _ = build;
    _ = @import("graph.zig");
    _ = @import("mir/test.zig");
    _ = @import("gsir/test.zig");
    _ = @import("lower/layout.zig");
    _ = @import("lower/lower.zig");
    _ = @import("lower/title.zig");
    _ = @import("codegen/llvm/function_test.zig");
    _ = @import("codegen/llvm/lines.zig");
    _ = @import("codegen/llvm/descriptor_test.zig");
}
