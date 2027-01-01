//! Sends signals to programs that stock Go and zgo have built, and compares what the programs
//! do with them.
//! main ZGO DIRECTORY

const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const SIG = posix.SIG;

var io: Io = undefined;
var arena: std.mem.Allocator = undefined;
var environ: *std.process.Environ.Map = undefined;
var arguments: []const [:0]const u8 = undefined;

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    arena = init.arena.allocator();
    environ = init.environ_map;
    arguments = try init.minimal.args.toSlice(arena);
    // The settings of the caller must not change what stock Go builds.
    try environ.put("GOFLAGS", "");
    try environ.put("GOWORK", "off");
    try environ.put("GOTOOLCHAIN", "local");
    // Stock Go sends itself SIGURG, and the program would receive it.
    try environ.put("GODEBUG", "asyncpreemptoff=1");
    try Io.Dir.cwd().createDirPath(io, arguments[2]);

    posix.sigaction(.ALRM, &.{ .handler = .{ .handler = killRunning }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART }, null);

    var ok = true;
    const default = try buildBoth("default");
    // The others stop a program, or nothing can change what they do.
    for ([_]SIG{
        .HUP,  .INT,   .QUIT, .ILL, .TRAP, .ABRT, .BUS,  .FPE,  .SEGV,   .SYS,  .PIPE,
        .ALRM, .TERM,  .URG,  .IO,  .XCPU, .CHLD, .XFSZ, .PROF, .VTALRM, .USR1, .USR2,
        .CONT, .WINCH,
    }) |signal| {
        ok = try compare(default, &.{signal}, false) and ok;
    }
    for ([_]SIG{ .HUP, .INT, .TERM }) |signal| ok = try compare(default, &.{signal}, true) and ok;

    const receive = try buildBoth("receive");
    const many: []const SIG = &.{ .USR1, .CHLD, .TSTP, .TTIN, .CONT, .WINCH, .INT, .ABRT, .TRAP, .HUP, .ALRM, .PROF, .TERM, .HUP, .USR2 };
    // macOS reports a SIGSEGV from a program like one of the system, so its effect depends on what
    // runs. That is why it is only for the program that sleeps.
    for ([_]SIG{ .INT, .FPE, .KILL }) |last| {
        ok = try compare(receive, try std.mem.concat(arena, SIG, &.{ many, &.{ .QUIT, last } }), false) and ok;
    }

    ok = try compare(try buildBoth("fault"), &.{}, false) and ok;
    return if (try checkFaultInC() and ok) 0 else 1;
}

const Built = struct { name: []const u8, go: []const u8, zgo: []const u8 };

fn buildBoth(name: []const u8) !Built {
    return .{ .name = name, .go = try build("go", name), .zgo = try build(arguments[1], name) };
}

fn build(compiler: []const u8, name: []const u8) ![]const u8 {
    const program = try std.fmt.allocPrint(arena, "{s}/{s}-{s}", .{ arguments[2], name, std.fs.path.basename(compiler) });
    const source = try std.fmt.allocPrint(arena, "test/signals/{s}.go", .{name});
    var child = try std.process.spawn(io, .{ .argv = &.{ compiler, "build", "-o", program, source }, .environ_map = environ });
    if (!std.meta.eql(try child.wait(io), .{ .exited = 0 })) return error.BuildFailed;
    return program;
}

fn compare(built: Built, signals: []const SIG, is_ignored: bool) !bool {
    const go = try run(built.go, signals, is_ignored);
    const zgo = try run(built.zgo, signals, is_ignored);
    if (std.mem.eql(u8, go, zgo)) return true;
    std.debug.print("{s} with {any}{s}\nstock Go:\n{s}\nzgo:\n{s}\n\n", .{ built.name, signals, if (is_ignored) ", ignored at the start" else "", go, zgo });
    return false;
}

/// Sends each signal when the program is ready, and returns what the program has printed and
/// how it has ended.
fn run(program: []const u8, signals: []const SIG, is_ignored: bool) ![]const u8 {
    const argv: []const []const u8 = if (is_ignored) &.{ "/bin/sh", "-c", "trap '' HUP INT; exec \"$0\"", program } else &.{program};
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = environ, .stderr = .pipe });
    // It does not end by itself if it has missed a signal.
    running = child.id.?;
    _ = std.c.alarm(20);
    defer _ = std.c.alarm(0);
    var buffer: [4096]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(io, &buffer);
    var lines: Lines = .{ .reader = &reader.interface };
    for (signals, 1..) |signal, i| {
        // The program ignores SIGHUP after SIGTERM.
        const is_silent = i > 2 and signals[i - 2] == .HUP and signals[i - 3] == .TERM;
        try lines.readUntilReady(if (i == 1) 1 else if (is_silent) 0 else answersTo(signals[i - 2]));
        try posix.kill(child.id.?, signal);
    }
    // One that goes on is ready again, and again.
    if (signals.len > 0) try lines.readUntilReady(20);
    if (!lines.has_ended and signals.len > 0) {
        try lines.text.appendSlice(arena, "it goes on\n");
        try posix.kill(child.id.?, .KILL);
    }
    try lines.readUntilReady(std.math.maxInt(usize));
    try lines.text.print(arena, "{any}", .{try child.wait(io)});
    return lines.text.items;
}

var running: posix.pid_t = undefined;

fn killRunning(_: SIG) callconv(.c) void {
    posix.kill(running, .KILL) catch {};
}

/// How often `receive` is ready again after a signal.
fn answersTo(signal: SIG) usize {
    return switch (signal) {
        .PROF => 0,
        // It makes another one.
        .ALRM => 2,
        else => 1,
    };
}

const Lines = struct {
    reader: *Io.Reader,
    text: std.ArrayList(u8) = .empty,
    has_ended: bool = false,
    /// The rest depends on the compiler.
    has_trace: bool = false,

    fn readUntilReady(lines: *Lines, times: usize) !void {
        var left = times;
        while (left > 0 and !lines.has_ended) {
            const line = try lines.reader.takeDelimiter('\n') orelse {
                lines.has_ended = true;
                return;
            };
            if (std.mem.eql(u8, line, "alive")) {
                left -= 1;
                continue;
            }
            if (std.mem.startsWith(u8, line, "PC=") or std.mem.startsWith(u8, line, "[signal ")) lines.has_trace = true;
            if (!lines.has_trace) try lines.text.print(arena, "{s}\n", .{line});
            if (std.mem.eql(u8, line, "ready")) left -= 1;
        }
    }
};

fn checkFaultInC() !bool {
    const result = try std.process.run(arena, io, .{ .argv = &.{try build(arguments[1], "fault_in_c")} });
    const text = result.stderr;
    const is_right = std.meta.eql(result.term, .{ .exited = 2 }) and
        std.mem.startsWith(u8, text, "SIGSEGV: segmentation violation\n") and
        std.mem.find(u8, text, "main.main(") != null and
        std.mem.find(u8, text, "recovered") == null;
    if (!is_right) std.debug.print("fault_in_c: {any}\n{s}\n", .{ result.term, text });
    return is_right;
}
