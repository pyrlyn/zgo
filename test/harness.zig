//! Runs the programs in `test/run` with stock Go and with zgo, and compares
//! what they do. `test/README.md` describes the programs and their directives.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Term = std.process.Child.Term;
const posix = std.posix;

const usage = "usage: harness <zgo> <work directory> <programs directory> [filter]\n";

/// A program that prints without end must not fill the memory before its
/// timeout.
const max_output = 16 << 20;
const max_source = 1 << 20;
const max_jobs = 64;

/// The process group that each worker waits for, or 0.
var running: [max_jobs]std.atomic.Value(posix.pid_t) = @splat(.init(0));

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var err_buffer: [1024]u8 = undefined;
    var err: Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);
    defer err.interface.flush() catch {};
    if (args.len < 4 or args.len > 5) {
        try err.interface.writeAll(usage);
        return 2;
    }

    // The caller's settings must not change what the reference builds.
    try init.environ_map.put("GOFLAGS", "");
    try init.environ_map.put("GOWORK", "off");
    try init.environ_map.put("GOTOOLCHAIN", "local");

    const overlay = try Io.Dir.path.resolve(arena, &.{ try std.process.currentPathAlloc(io, arena), args[3], "overlay.json" });
    if (Io.Dir.cwd().access(io, overlay, .{})) |_| {
        try init.environ_map.put("GOFLAGS", try std.mem.concat(arena, u8, &.{ "-overlay=", overlay }));
    } else |err_access| if (err_access != error.FileNotFound) return err_access;

    var leak_check = try init.environ_map.clone(arena);
    try leak_check.put("ZGODEBUG", "leakcheck=1");

    const harness: Harness = .{
        .io = io,
        .arena = arena,
        .environ = init.environ_map,
        .leak_check = &leak_check,
        .go = &.{"go"},
        .zgo = args[1..2],
        .work = args[2],
        .programs = args[3],
    };
    try Io.Dir.cwd().createDirPath(io, harness.work);

    const filter: ?[]const u8 = if (args.len == 5) args[4] else null;
    const programs = try select(arena, try findPrograms(arena, io, harness.programs), filter);
    if (programs.len == 0) {
        if (filter) |f| {
            try err.interface.print("no program in {s} matches \"{s}\"\n", .{ harness.programs, f });
        } else {
            try err.interface.print("no programs in {s}\n", .{harness.programs});
        }
        return 1;
    }

    // Programs run in process groups of their own, which Ctrl-C in a terminal
    // does not reach.
    const interrupted: posix.Sigaction = .{
        .handler = .{ .handler = killRunning },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESETHAND,
    };
    posix.sigaction(.INT, &interrupted, null);
    posix.sigaction(.TERM, &interrupted, null);

    const results = try harness.checkAll(programs);

    var out_buffer: [4096]u8 = undefined;
    var out: Io.File.Writer = .initStreaming(.stdout(), io, &out_buffer);
    const ok = try report(&out.interface, harness.programs, programs, results, filter != null);
    try out.interface.flush();
    return if (ok) 0 else 1;
}

fn killRunning(signal: posix.SIG) callconv(.c) void {
    for (&running) |*slot| {
        const pid = slot.load(.acquire);
        if (pid != 0) killGroup(pid);
    }
    // RESETHAND restored the default action, which ends the harness.
    posix.raise(signal) catch {};
}

fn killGroup(pid: posix.pid_t) void {
    posix.kill(-pid, .KILL) catch {};
}

/// Returns the names of the Go files and directories in `path`, sorted.
fn findPrograms(arena: Allocator, io: Io, path: []const u8) ![]const []const u8 {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .directory or std.mem.endsWith(u8, entry.name, ".go")) {
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.items;
}

/// Returns the program that `filter` names. Without one, returns the programs
/// whose names contain it. The filter can also be a path.
fn select(arena: Allocator, names: []const []const u8, filter: ?[]const u8) ![]const []const u8 {
    const wanted = std.fs.path.basename(filter orelse return names);
    if (wanted.len == 0) return &.{};
    var exact: std.ArrayList([]const u8) = .empty;
    var partial: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (std.mem.eql(u8, name, wanted) or std.mem.eql(u8, std.fs.path.stem(name), wanted)) {
            try exact.append(arena, name);
        }
        if (std.mem.indexOf(u8, name, wanted) != null) try partial.append(arena, name);
    }
    return if (exact.items.len > 0) exact.items else partial.items;
}

const Directives = struct {
    /// The exit code that both compilers must produce; with `differs`, zgo's.
    exit: u8 = 0,
    /// The optimization levels to build with, as digits.
    opt: []const u8 = "02",
    /// Compare stderr too.
    stderr: bool = false,
    /// The value of GOMAXPROCS. By default both compilers take what the machine has.
    processors: ?[]const u8 = null,
    /// The program leaks reference cycles, so it may end with live objects.
    cyclic: bool = false,
    /// Why zgo must refuse to build the program.
    unsupported: ?[]const u8 = null,
    /// Why zgo's behaviour is not that of Go. The expected output is then in
    /// `<program>.stdout` and, with `stderr`, in `<program>.stderr`.
    differs: ?[]const u8 = null,

    /// Reads the comments above the package clause. On error.BadDirective,
    /// `problem` says what is wrong: a directive that is misspelt and then
    /// ignored would weaken its test.
    fn parse(arena: Allocator, source: []const u8, problem: *[]const u8) !Directives {
        var directives: Directives = .{};
        var seen: std.EnumSet(std.meta.FieldEnum(Directives)) = .empty;
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const comment = std.mem.cutPrefix(u8, line, "//") orelse break;
            // `//go:build` and the like belong to the Go toolchain.
            const text = std.mem.cutPrefix(u8, comment, " ") orelse continue;

            var end: usize = 0;
            while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
            const word = text[0..end];
            const has_colon = std.mem.startsWith(u8, text[end..], ":");
            const key = std.meta.stringToEnum(std.meta.FieldEnum(Directives), word) orelse {
                if (!has_colon) continue;
                problem.* = try std.fmt.allocPrint(arena, "unknown directive \"{s}\"", .{word});
                return error.BadDirective;
            };
            const value = if (has_colon) std.mem.trim(u8, text[end + 1 ..], " \t") else "";
            const valid = !seen.contains(key) and switch (key) {
                .stderr, .cyclic => end == text.len,
                .exit, .opt, .processors, .unsupported, .differs => value.len > 0,
            };
            if (!valid or !try directives.set(arena, key, value)) {
                problem.* = try std.fmt.allocPrint(arena, "bad directive \"{s}\"", .{text});
                return error.BadDirective;
            }
            seen.insert(key);
        }
        return directives;
    }

    fn set(
        directives: *Directives,
        arena: Allocator,
        key: std.meta.FieldEnum(Directives),
        value: []const u8,
    ) !bool {
        switch (key) {
            .exit => directives.exit = std.fmt.parseInt(u8, value, 10) catch return false,
            .opt => {
                var levels: std.ArrayList(u8) = .empty;
                var items = std.mem.tokenizeScalar(u8, value, ' ');
                while (items.next()) |item| {
                    if (item.len != 1 or item[0] < '0' or item[0] > '3') return false;
                    try levels.append(arena, item[0]);
                }
                directives.opt = levels.items;
            },
            .stderr => directives.stderr = true,
            .processors => {
                if ((std.fmt.parseInt(u8, value, 10) catch 0) == 0) return false;
                directives.processors = value;
            },
            .cyclic => directives.cyclic = true,
            .unsupported => directives.unsupported = value,
            .differs => directives.differs = value,
        }
        return true;
    }
};

const Kind = enum {
    @"build failed",
    @"wrong output",
    @"wrong stderr",
    @"wrong exit code",
    hang,
    crash,
    leak,
    @"stale marker",
    /// The program or its directives are wrong, or stock Go disagrees with
    /// them, so nothing can be said about zgo.
    @"bad test",
};

/// How zgo builds a program.
const Setting = struct {
    /// From '0' to '3'.
    level: u8,
    /// With `-rcdebug`.
    checks: bool = false,

    pub fn format(setting: Setting, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("-O{c}{s}", .{ setting.level, if (setting.checks) " -rcdebug" else "" });
    }
};

const Failure = struct {
    kind: Kind,
    /// Null when the failure does not depend on zgo.
    setting: ?Setting = null,
    detail: []const u8,
    /// A shell command that repeats the failure.
    command: []const u8 = "",
};

const Result = struct {
    unsupported: ?[]const u8 = null,
    failures: []const Failure = &.{},
};

const Outcome = struct {
    end: union(enum) {
        term: Term,
        hang,
        /// Printed more than `max_output` and was stopped.
        flood,
    },
    stdout: []const u8,
    stderr: []const u8,

    fn exited(outcome: Outcome, code: u8) bool {
        return switch (outcome.end) {
            .term => |term| term == .exited and term.exited == code,
            .hang, .flood => false,
        };
    }
};

const Expected = struct {
    exit: u8,
    stdout: []const u8,
    /// Null when stderr is not compared.
    stderr: ?[]const u8,

    fn matches(expected: Expected, outcome: Outcome) bool {
        return outcome.exited(expected.exit) and
            std.mem.eql(u8, expected.stdout, outcome.stdout) and
            (expected.stderr == null or std.mem.eql(u8, expected.stderr.?, outcome.stderr));
    }
};

const Harness = struct {
    io: Io,
    /// Holds everything until the process exits. Must be thread-safe.
    arena: Allocator,
    environ: ?*const std.process.Environ.Map,
    /// With the setting that makes programs of zgo fail if they leak objects.
    leak_check: ?*const std.process.Environ.Map,
    /// The command lines to which `build` and its arguments are added.
    go: []const []const u8,
    zgo: []const []const u8,
    /// Receives the built programs. Absolute, because the programs that are
    /// directories are built from inside.
    work: []const u8,
    programs: []const u8,
    /// A cold build cache makes Go compile its standard library first.
    build_timeout: Io.Duration = .fromSeconds(180),
    run_timeout: Io.Duration = .fromSeconds(10),

    fn resolvePath(arena: Allocator, io: Io, path: []const u8) ![]const u8 {
        if (std.fs.path.isAbsolute(path)) return path;
        return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
            error.FileNotFound => blk: {
                const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
                break :blk try std.fs.path.resolve(arena, &.{ cwd, path });
            },
            else => |e| return e,
        };
    }

    fn resolveCommand(arena: Allocator, io: Io, cmd: []const []const u8) ![]const []const u8 {
        if (cmd.len == 0 or std.mem.indexOfScalar(u8, cmd[0], std.fs.path.sep) == null) return cmd;
        const resolved = try arena.dupe([]const u8, cmd);
        resolved[0] = try resolvePath(arena, io, cmd[0]);
        return resolved;
    }

    fn checkAll(h: Harness, programs: []const []const u8) ![]const Result {
        var resolved = h;
        resolved.work = try resolvePath(h.arena, h.io, h.work);
        resolved.go = try resolveCommand(h.arena, h.io, h.go);
        resolved.zgo = try resolveCommand(h.arena, h.io, h.zgo);

        const results = try h.arena.alloc(Result, programs.len);
        const cpus = std.Thread.getCpuCount() catch 1;
        var next: std.atomic.Value(usize) = .init(0);
        var workers: Io.Group = .init;
        errdefer workers.cancel(h.io);
        for (running[0..@min(cpus, max_jobs, programs.len)]) |*slot| {
            try workers.concurrent(h.io, work_, .{ resolved, slot, programs, results, &next });
        }
        try workers.await(h.io);
        return results;
    }

    fn work_(
        h: Harness,
        slot: *std.atomic.Value(posix.pid_t),
        programs: []const []const u8,
        results: []Result,
        next: *std.atomic.Value(usize),
    ) void {
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= programs.len) return;
            results[i] = h.check(slot, programs[i]);
        }
    }

    fn check(h: Harness, slot: *std.atomic.Value(posix.pid_t), name: []const u8) Result {
        var checker: Checker = .{ .h = h, .slot = slot, .name = name };
        checker.check() catch |err| checker.fail(.{
            .kind = .@"bad test",
            .detail = h.print("harness error: {t}", .{err}),
        });
        return .{ .unsupported = checker.directives.unsupported, .failures = checker.failures.items };
    }

    fn print(h: Harness, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(h.arena, format, args) catch @panic("OOM");
    }

    /// Runs a command to its end and collects what it prints. Kills it and
    /// its children at the timeout.
    fn execute(
        h: Harness,
        slot: *std.atomic.Value(posix.pid_t),
        argv: []const []const u8,
        cwd: []const u8,
        timeout: Io.Duration,
        environ: ?*const std.process.Environ.Map,
    ) !Outcome {
        const io = h.io;
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = environ,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        defer child.kill(io);
        const pid = child.id.?;
        errdefer killGroup(pid);
        slot.store(pid, .release);
        defer slot.store(0, .release);

        // A watchdog instead of a timeout on the reads: a program can close
        // its output and still not exit.
        var expired: std.atomic.Value(bool) = .init(false);
        var watchdog = try io.concurrent(killAfter, .{ io, timeout, pid, &expired });
        defer watchdog.cancel(io);

        var buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(h.arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer reader.deinit();
        var flooded = false;
        while (reader.fill(4096, .none)) |_| {
            const longest = @max(reader.reader(0).bufferedLen(), reader.reader(1).bufferedLen());
            if (!flooded and longest > max_output) {
                flooded = true;
                killGroup(pid);
            }
        } else |err| switch (err) {
            error.EndOfStream => {},
            error.Timeout => unreachable,
            else => |e| return e,
        }
        try reader.checkAnyError();
        const term = try child.wait(io);
        watchdog.cancel(io);

        return .{
            .end = if (flooded) .flood else if (expired.load(.acquire)) .hang else .{ .term = term },
            .stdout = try reader.toOwnedSlice(0),
            .stderr = try withoutValues(h.arena, try reader.toOwnedSlice(1)),
        };
    }

    fn killAfter(io: Io, timeout: Io.Duration, pid: posix.pid_t, expired: *std.atomic.Value(bool)) void {
        io.sleep(timeout, .awake) catch return;
        expired.store(true, .release);
        killGroup(pid);
    }
};

/// Divides stderr into what a program has written, and the report of `-rcdebug` about
/// the objects that are left when it ends.
fn cutReport(stderr: []const u8) struct { []const u8, []const u8 } {
    const start = "rcdebug: ";
    const at = if (std.mem.startsWith(u8, stderr, start)) 0 else 1 + (std.mem.find(u8, stderr, "\n" ++ start) orelse return .{ stderr, "" });
    return .{ stderr[0..at], stderr[at..] };
}

/// Removes the arguments and code offsets from the stack trace in `stderr`, if
/// there is one, because they depend on the compiler. So do the numbers of goroutines
/// other than the first, where the functions of the runtime are that programs see, and
/// whether a signal has found a nil pointer.
fn withoutValues(arena: Allocator, stderr: []const u8) Allocator.Error![]const u8 {
    const start = 1 + (std.mem.find(u8, stderr, "\ngoroutine ") orelse return stderr);
    var result: std.ArrayList(u8) = .empty;
    const before = stderr[0..start];
    if (std.mem.find(u8, before, "\n[signal ")) |at| {
        try result.appendSlice(arena, before[0..at]);
        try result.appendSlice(arena, before[std.mem.findScalarPos(u8, before, at + 1, '\n').?..]);
    } else try result.appendSlice(arena, before);
    const trace = result.items.len;
    var in_runtime = false;
    var lines = std.mem.splitScalar(u8, stderr[start..], '\n');
    while (lines.next()) |line| {
        if (in_runtime and std.mem.startsWith(u8, line, "\t")) continue;
        in_runtime = for ([_][]const u8{
            "panic(",                 "runtime.Goexit(",
            "sync.runtime_",          "sync.fatal(",
            "internal/sync.runtime_", "internal/sync.fatal(",
        }) |name| {
            if (std.mem.startsWith(u8, line, name)) break true;
        } else false;
        if (result.items.len > trace) try result.append(arena, '\n');
        if (std.mem.find(u8, line, "goroutine ")) |at| if (at == 0 or std.mem.startsWith(u8, line, "created by ")) {
            const number = at + "goroutine ".len;
            const end = std.mem.findNonePos(u8, line, number, "0123456789") orelse line.len;
            const is_first = std.mem.eql(u8, line[number..end], "1");
            try result.appendSlice(arena, if (is_first) line[0..end] else line[0..number]);
            try result.appendSlice(arena, line[end..]);
            continue;
        };
        const end = if (std.mem.startsWith(u8, line, "\t")) std.mem.find(u8, line, " +0x") else std.mem.findScalarLast(u8, line, '(');
        try result.appendSlice(arena, line[0 .. end orelse line.len]);
    }
    return result.items;
}

test withoutValues {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("f(1) +0x1\n", try withoutValues(arena.allocator(), "f(1) +0x1\n"));
    try std.testing.expectEqualStrings(
        "panic: f(1)\n\ngoroutine 1 [running]:\nmain.(*T).f\n\t/a b/main.go:7\nmain.main\n\t/a b/main.go:9\n",
        try withoutValues(arena.allocator(), "panic: f(1)\n\ngoroutine 1 [running]:\nmain.(*T).f(0x1, {0x2?, 0x3})\n\t/a b/main.go:7 +0x14\nmain.main(...)\n\t/a b/main.go:9\n"),
    );
    try std.testing.expectEqualStrings(
        "x\n\ngoroutine 1 [select (no cases)]:\nmain.f\ngoroutine  [running]:\nmain.g\ncreated by main.f in goroutine \n",
        try withoutValues(arena.allocator(), "x\n\ngoroutine 1 [select (no cases)]:\nmain.f(...)\ngoroutine 18 [running]:\nmain.g(0x1)\ncreated by main.f in goroutine 7\n"),
    );
    try std.testing.expectEqualStrings(
        "panic: x\n\ngoroutine 1 [running]:\nmain.f\n\t/a/main.go:3\npanic\nmain.g\n\t/a/main.go:5\n",
        try withoutValues(arena.allocator(), "panic: x\n[signal SIGSEGV: code=0x2]\n\ngoroutine 1 [running]:\nmain.f()\n\t/a/main.go:3 +0x1\npanic({0x1, 0x2})\n\t/go/panic.go:7 +0x1\nmain.g(...)\n\t/a/main.go:5\n"),
    );
}

/// Checks one program.
const Checker = struct {
    h: Harness,
    slot: *std.atomic.Value(posix.pid_t),
    name: []const u8,
    directives: Directives = .{},
    failures: std.ArrayList(Failure) = .empty,

    fn fail(c: *Checker, failure: Failure) void {
        c.failures.append(c.h.arena, failure) catch @panic("OOM");
    }

    fn check(c: *Checker) !void {
        const h = c.h;
        const path = h.print("{s}/{s}", .{ h.programs, c.name });
        const is_file = std.mem.endsWith(u8, c.name, ".go");
        const main_file = if (is_file) path else h.print("{s}/main.go", .{path});
        const source = Io.Dir.cwd().readFileAlloc(h.io, main_file, h.arena, .limited(max_source)) catch |err| {
            return c.fail(.{ .kind = .@"bad test", .detail = h.print("cannot read {s}: {t}", .{ main_file, err }) });
        };
        var problem: []const u8 = "";
        c.directives = Directives.parse(h.arena, source, &problem) catch |err| switch (err) {
            error.BadDirective => return c.fail(.{
                .kind = .@"bad test",
                .detail = h.print("{s}: {s}", .{ main_file, problem }),
            }),
            else => |e| return e,
        };

        // A directory is a module, so it has to be built from inside.
        const cwd = if (is_file) "." else path;
        const operand = if (is_file) path else ".";

        const go_exe = h.print("{s}/{s}-go", .{ h.work, c.name });
        const go = try c.runGo(
            try std.mem.concat(h.arena, []const u8, &.{ h.go, &.{ "build", "-o", go_exe, operand } }),
            cwd,
            go_exe,
        ) orelse return;
        const expected: Expected = if (c.directives.differs == null) go else .{
            .exit = c.directives.exit,
            .stdout = try c.golden("stdout") orelse return,
            .stderr = if (c.directives.stderr) try c.golden("stderr") orelse return else null,
        };

        for (c.directives.opt) |level| {
            const exe = h.print("{s}/{s}-O{c}", .{ h.work, c.name, level });
            const build = try std.mem.concat(h.arena, []const u8, &.{
                h.zgo, &.{ "build", h.print("-O{c}", .{level}), "-o", exe, operand },
            });
            try c.checkZgo(build, cwd, exe, .{ .level = level }, go, expected);
        }
        if (c.directives.unsupported != null or c.failures.items.len > 0) return;
        const level = c.directives.opt[c.directives.opt.len - 1];
        const exe = h.print("{s}/{s}-rcdebug", .{ h.work, c.name });
        const build = try std.mem.concat(h.arena, []const u8, &.{
            h.zgo, &.{ "build", h.print("-O{c}", .{level}), "-o", exe, "-rcdebug", operand },
        });
        try c.checkZgo(build, cwd, exe, .{ .level = level, .checks = true }, go, expected);
    }

    /// Returns what stock Go does, or null after reporting a bad test.
    fn runGo(c: *Checker, build: []const []const u8, cwd: []const u8, exe: []const u8) !?Expected {
        const h = c.h;
        const command = c.commandLine(build, cwd, exe);
        const built = try h.execute(c.slot, build, cwd, h.build_timeout, h.environ);
        if (!built.exited(0)) {
            c.fail(.{ .kind = .@"bad test", .detail = c.describe("go build", built), .command = command });
            return null;
        }
        const ran = try h.execute(c.slot, &.{exe}, ".", h.run_timeout, try c.environment(h.environ));
        const differs = c.directives.differs != null;
        const ok = switch (ran.end) {
            .term => |term| term == .exited and (differs or term.exited == c.directives.exit),
            .hang, .flood => false,
        };
        if (!ok) {
            c.fail(.{
                .kind = .@"bad test",
                .detail = h.print("with stock Go, {s}\n    the test expects exit code {d}", .{
                    c.describe("the program", ran), c.directives.exit,
                }),
                .command = command,
            });
            return null;
        }
        // `println` writes to stderr, and nobody would notice that it is wrong.
        if (!c.directives.stderr and !differs and ran.stderr.len > 0 and c.directives.exit == 0) {
            c.fail(.{
                .kind = .@"bad test",
                .detail = h.print("the program prints to stderr, which only `// stderr` compares", .{}),
                .command = command,
            });
            return null;
        }
        return .{
            .exit = ran.end.term.exited,
            .stdout = ran.stdout,
            .stderr = if (c.directives.stderr) ran.stderr else null,
        };
    }

    /// Returns the expected output of a program whose behaviour differs from
    /// Go's, or null after reporting a bad test.
    fn golden(c: *Checker, stream: []const u8) !?[]const u8 {
        const h = c.h;
        // zgo refuses the program, so there is no output yet.
        if (c.directives.unsupported != null) return "";
        const path = h.print("{s}/{s}.{s}", .{ h.programs, c.name, stream });
        return Io.Dir.cwd().readFileAlloc(h.io, path, h.arena, .limited(max_output)) catch |err| {
            c.fail(.{
                .kind = .@"bad test",
                .detail = h.print("a `differs` test needs the output of zgo in {s}: {t}", .{ path, err }),
            });
            return null;
        };
    }

    fn checkZgo(
        c: *Checker,
        build: []const []const u8,
        cwd: []const u8,
        exe: []const u8,
        setting: Setting,
        go: Expected,
        expected: Expected,
    ) !void {
        const h = c.h;
        // A build that writes nothing must not run the program of the last one.
        Io.Dir.cwd().deleteFile(h.io, exe) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        const build_command = c.commandLine(build, cwd, null);
        const built = try h.execute(c.slot, build, cwd, h.build_timeout, h.environ);
        if (!built.exited(0)) {
            const kind: Kind = switch (built.end) {
                .hang => .hang,
                .flood => .@"build failed",
                .term => |term| if (term != .exited)
                    .crash
                else if (c.directives.unsupported == null)
                    .@"build failed"
                else if (built.stderr.len > 0)
                    return
                else
                    // An unsupported construct needs a message that names it.
                    .@"build failed",
            };
            return c.fail(.{
                .kind = kind,
                .setting = setting,
                .detail = c.describe("zgo build", built),
                .command = build_command,
            });
        }
        if (c.directives.unsupported != null) return c.fail(.{
            .kind = .@"stale marker",
            .setting = setting,
            .detail = "zgo builds this program now; remove `unsupported`",
            .command = build_command,
        });

        const finds_leaks = !c.directives.cyclic and !setting.checks;
        const environ = try c.environment(if (finds_leaks) h.leak_check else h.environ);
        const processors = if (c.directives.processors) |n| h.print("GOMAXPROCS={s} ", .{n}) else "";
        const variable = if (finds_leaks) "ZGODEBUG=leakcheck=1 " else "";
        const command = h.print("{s} && {s}{s}{s}", .{ build_command, processors, variable, c.commandLine(&.{exe}, ".", null) });
        var ran = h.execute(c.slot, &.{exe}, ".", h.run_timeout, environ) catch |err| return c.fail(.{
            .kind = .@"build failed",
            .setting = setting,
            .detail = h.print("zgo build succeeded, but its output does not start: {t}", .{err}),
            .command = command,
        });
        if (c.directives.differs != null and go.matches(ran)) return c.fail(.{
            .kind = .@"stale marker",
            .setting = setting,
            .detail = "zgo behaves like Go now; remove `differs`",
            .command = command,
        });
        const with_report = ran;
        var report_of_leaks: []const u8 = "";
        if (setting.checks) ran.stderr, report_of_leaks = cutReport(ran.stderr);
        if (expected.matches(ran)) {
            // A program without cycles has no report at all.
            const has_cycles = std.mem.find(u8, report_of_leaks, "kept alive by cycles") != null;
            if (!c.directives.cyclic and report_of_leaks.len > 0) c.fail(.{
                .kind = .leak,
                .setting = setting,
                .detail = c.describe("the program", with_report),
                .command = command,
            });
            if (setting.checks and c.directives.cyclic and !has_cycles) c.fail(.{
                .kind = .@"stale marker",
                .setting = setting,
                .detail = "the program leaves no cycles now; remove `cyclic`",
                .command = command,
            });
            return;
        }

        const kind: Kind, const detail = switch (ran.end) {
            .hang => .{ .hang, c.describe("the program", ran) },
            .flood => .{ .@"wrong output", c.describe("the program", ran) },
            .term => |term| if (term != .exited)
                .{ .crash, c.describe("the program", ran) }
            else if (term.exited != expected.exit)
                .{ .@"wrong exit code", h.print("{s}\n    want exit code {d}", .{
                    c.describe("the program", ran), expected.exit,
                }) }
            else if (!std.mem.eql(u8, expected.stdout, ran.stdout))
                .{ .@"wrong output", c.firstDifference("stdout", expected.stdout, ran.stdout) }
            else
                .{ .@"wrong stderr", c.firstDifference("stderr", expected.stderr.?, ran.stderr) },
        };
        c.fail(.{ .kind = kind, .setting = setting, .detail = detail, .command = command });
    }

    /// What a program gets in addition to `all`.
    fn environment(c: *const Checker, all: ?*const std.process.Environ.Map) Allocator.Error!?*const std.process.Environ.Map {
        const n = c.directives.processors orelse return all;
        const result = try c.h.arena.create(std.process.Environ.Map);
        result.* = if (all) |some| try some.clone(c.h.arena) else .init(c.h.arena);
        try result.put("GOMAXPROCS", n);
        return result;
    }

    /// Says how a process ended, with the start of its stderr.
    fn describe(c: *Checker, what: []const u8, outcome: Outcome) []const u8 {
        const h = c.h;
        const end = switch (outcome.end) {
            .term => |term| h.print("{s} {f}", .{ what, term }),
            .hang => h.print("{s} did not end before the timeout", .{what}),
            .flood => h.print("{s} printed more than {d} bytes", .{ what, max_output }),
        };
        const stderr = std.mem.trimEnd(u8, outcome.stderr, "\n");
        if (stderr.len == 0) return h.print("{s}, with nothing on stderr", .{end});
        return h.print("{s}\n{s}", .{ end, stderr[0..@min(stderr.len, 2000)] });
    }

    fn firstDifference(c: *Checker, stream: []const u8, want: []const u8, got: []const u8) []const u8 {
        var want_lines = std.mem.splitScalar(u8, want, '\n');
        var got_lines = std.mem.splitScalar(u8, got, '\n');
        var number: usize = 1;
        while (true) : (number += 1) {
            const want_line = want_lines.next();
            const got_line = got_lines.next();
            if (want_line != null and got_line != null and std.mem.eql(u8, want_line.?, got_line.?)) continue;
            return c.h.print("{s}, line {d}:\n    want {s}\n    got  {s}", .{
                stream, number, c.quoteLine(want_line), c.quoteLine(got_line),
            });
        }
    }

    fn quoteLine(c: *Checker, line: ?[]const u8) []const u8 {
        const text = line orelse return "the end of the output";
        return c.h.print("\"{f}\"", .{std.zig.fmtString(text[0..@min(text.len, 200)])});
    }

    /// The shell command that builds a program and, with `exe`, runs it.
    fn commandLine(c: *Checker, build: []const []const u8, cwd: []const u8, exe: ?[]const u8) []const u8 {
        const h = c.h;
        var line: Io.Writer.Allocating = .init(h.arena);
        writeCommand(&line.writer, build, cwd, exe) catch @panic("OOM");
        return line.written();
    }
};

fn writeCommand(w: *Io.Writer, build: []const []const u8, cwd: []const u8, exe: ?[]const u8) !void {
    const in_directory = !std.mem.eql(u8, cwd, ".");
    if (in_directory) {
        try w.writeAll("(cd ");
        try writeArgument(w, cwd);
        try w.writeAll(" && ");
    }
    for (build, 0..) |arg, i| {
        if (i > 0) try w.writeByte(' ');
        try writeArgument(w, arg);
    }
    if (in_directory) try w.writeByte(')');
    if (exe) |path| {
        try w.writeAll(" && ");
        try writeArgument(w, path);
    }
}

fn writeArgument(w: *Io.Writer, arg: []const u8) !void {
    for (arg) |char| {
        if (!std.ascii.isAlphanumeric(char) and std.mem.indexOfScalar(u8, "-_./", char) == null) break;
    } else if (arg.len > 0) return w.writeAll(arg);
    try w.writeByte('\'');
    for (arg) |char| {
        if (char == '\'') try w.writeAll("'\\''") else try w.writeByte(char);
    }
    try w.writeByte('\'');
}

/// Prints the failures and a summary. Returns whether nothing failed.
fn report(
    w: *Io.Writer,
    directory: []const u8,
    programs: []const []const u8,
    results: []const Result,
    list_all: bool,
) !bool {
    var failed: usize = 0;
    var unsupported: usize = 0;
    for (programs, results) |name, result| {
        if (result.failures.len > 0) {
            failed += 1;
        } else if (result.unsupported) |reason| {
            unsupported += 1;
            if (list_all) try w.print("unsupported {s}: {s}\n", .{ name, reason });
        } else if (list_all) {
            try w.print("ok {s}\n", .{name});
        }
        for (result.failures) |failure| {
            try w.print("FAIL {s}", .{name});
            if (failure.setting) |setting| try w.print(" {f}", .{setting});
            try w.print(": {t}\n    {s}\n", .{ failure.kind, failure.detail });
            if (failure.command.len > 0) try w.print("    $ {s}\n", .{failure.command});
        }
    }
    try w.print("{s}: {d} programs, {d} passed, {d} unsupported, {d} failed\n", .{
        directory, programs.len, programs.len - unsupported - failed, unsupported, failed,
    });
    return failed == 0;
}

/// Checks one program with shell scripts in place of the compilers. Each gets
/// the arguments of a real one, so `$out` is where it writes the program.
const Case = struct {
    source: []const u8 = "package main\n",
    /// The program that `go` builds, as a shell script.
    go: []const u8 = "echo hello",
    /// What `zgo` runs.
    zgo: []const u8,
    run_timeout: Io.Duration = .fromSeconds(60),
    build_timeout: Io.Duration = .fromSeconds(60),
    /// `differs` tests read it.
    stdout: ?[]const u8 = null,

    /// A `zgo` that builds the shell script `program`.
    fn builds(comptime program: []const u8) []const u8 {
        return "cat > \"$out\" <<'EOF'\n#!/bin/sh\n" ++ program ++ "\nEOF\nchmod +x \"$out\"";
    }

    fn expect(case: Case, comptime expected: []const u8) !void {
        const io = std.testing.io;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
        try tmp.dir.writeFile(io, .{ .sub_path = "p.go", .data = case.source });
        if (case.stdout) |data| try tmp.dir.writeFile(io, .{ .sub_path = "p.go.stdout", .data = data });

        const go = try std.fmt.allocPrint(
            arena,
            "out=$3\ncat > \"$out\" <<'EOF'\n#!/bin/sh\n{s}\nEOF\nchmod +x \"$out\"",
            .{case.go},
        );
        const zgo = try std.fmt.allocPrint(arena, "level=$2 out=$4\n{s}", .{case.zgo});
        var leak_check: std.process.Environ.Map = .init(arena);
        try leak_check.put("PATH", "/bin:/usr/bin");
        try leak_check.put("ZGODEBUG", "leakcheck=1");
        const harness: Harness = .{
            .io = io,
            .arena = arena,
            .environ = null,
            .leak_check = &leak_check,
            .go = &.{ "/bin/sh", "-c", go, "go" },
            .zgo = &.{ "/bin/sh", "-c", zgo, "zgo" },
            .work = root,
            .programs = root,
            .run_timeout = case.run_timeout,
            .build_timeout = case.build_timeout,
        };
        const results = try harness.checkAll(&.{"p.go"});

        // The failures without the details, and the first line of those.
        var got: Io.Writer.Allocating = .init(arena);
        for (results[0].failures) |failure| {
            if (failure.setting) |setting| try got.writer.print("{f} ", .{setting});
            const detail = failure.detail[0 .. std.mem.indexOfScalar(u8, failure.detail, '\n') orelse failure.detail.len];
            try got.writer.print("{t}: {s}\n", .{ failure.kind, detail });
        }
        try std.testing.expectEqualStrings(expected, got.written());
    }
};

test "a program that behaves like Go passes" {
    try Case.expect(.{ .zgo = Case.builds("echo hello") }, "");
    try Case.expect(.{
        .source = "// exit: 3\n// stderr\n\npackage main\n",
        .go = "echo out; echo err >&2; exit 3",
        .zgo = Case.builds("echo out; echo err >&2; exit 3"),
    }, "");
    // Without `stderr`, a difference there is allowed if the program has failed.
    try Case.expect(.{ .source = "// exit: 3\n\npackage main\n", .go = "echo a >&2; exit 3", .zgo = Case.builds("echo b >&2; exit 3") }, "");
}

test "each kind of failure is distinct" {
    const one_level = "// opt: 0\n\npackage main\n";
    try Case.expect(.{ .source = one_level, .zgo = Case.builds("echo goodbye") }, "-O0 wrong output: stdout, line 1:\n");
    try Case.expect(.{ .source = one_level, .zgo = Case.builds("echo hello; exit 1") }, "-O0 wrong exit code: the program exited with code 1, with nothing on stderr\n");
    try Case.expect(.{ .source = one_level, .zgo = Case.builds("echo hello; kill -SEGV $$") }, "-O0 crash: the program terminated with signal SEGV, with nothing on stderr\n");
    try Case.expect(.{ .source = "// opt: 0\n// stderr\n\npackage main\n", .zgo = Case.builds("echo hello; echo x >&2") }, "-O0 wrong stderr: stderr, line 1:\n");
    try Case.expect(.{ .source = one_level, .zgo = Case.builds("yes") }, "-O0 wrong output: the program printed more than 16777216 bytes, with nothing on stderr\n");
}

test "a program that does not end is a hang" {
    const case: Case = .{
        .source = "// opt: 0\n\npackage main\n",
        .zgo = Case.builds("echo hello; sleep 60; :"),
        .run_timeout = .fromSeconds(2),
    };
    const expected = "-O0 hang: the program did not end before the timeout, with nothing on stderr\n";
    try case.expect(expected);
    var silent = case;
    silent.zgo = Case.builds("echo hello; exec >&- 2>&-; sleep 60; :");
    try silent.expect(expected);
}

test "failures of zgo itself" {
    const one_level = "// opt: 0\n\npackage main\n";
    try Case.expect(.{ .source = one_level, .zgo = "echo 'p.go:1:1: no' >&2; exit 1" }, "-O0 build failed: zgo build exited with code 1\n");
    try Case.expect(.{ .source = one_level, .zgo = "kill -ABRT $$" }, "-O0 crash: zgo build terminated with signal ABRT, with nothing on stderr\n");
    try Case.expect(.{ .source = one_level, .zgo = "sleep 60; :", .build_timeout = .fromSeconds(2) }, "-O0 hang: zgo build did not end before the timeout, with nothing on stderr\n");
    try Case.expect(.{ .source = one_level, .zgo = "exit 0" }, "-O0 build failed: zgo build succeeded, but its output does not start: FileNotFound\n");
}

test "every optimization level is checked" {
    const zgo = "if [ $level = -O2 ]; then w=goodbye; else w=hello; fi\n" ++
        "printf '#!/bin/sh\\necho %s\\n' $w > \"$out\"; chmod +x \"$out\"";
    try Case.expect(.{ .zgo = zgo }, "-O2 wrong output: stdout, line 1:\n");
    try Case.expect(.{ .source = "// opt: 0 1\n\npackage main\n", .zgo = zgo }, "");
}

test "a program must not leak unless it is cyclic" {
    const leak = Case.builds("echo hello; if [ \"$ZGODEBUG\" = leakcheck=1 ]; then exit 2; fi");
    try Case.expect(.{ .source = "// opt: 0\n\npackage main\n", .zgo = leak }, "-O0 wrong exit code: the program exited with code 2, with nothing on stderr\n");
    const cyclic = "// opt: 0\n// stderr\n// cyclic\n\npackage main\n";
    try Case.expect(.{ .source = cyclic, .zgo = leak }, "-O0 -rcdebug stale marker: the program leaves no cycles now; remove `cyclic`\n");

    // The report of `-rcdebug` is not what the program prints.
    const report_cycle = "if [ \"$5\" = -rcdebug ]; then report='echo \"rcdebug: 2 objects are kept alive by cycles\" >&2'; fi\n" ++
        "printf '#!/bin/sh\\necho hello; echo err >&2; %s\\n' \"$report\" > \"$out\"; chmod +x \"$out\"";
    const go = "echo hello; echo err >&2";
    try Case.expect(.{ .source = cyclic, .go = go, .zgo = report_cycle }, "");
    try Case.expect(.{ .source = "// opt: 1\n// stderr\n\npackage main\n", .go = go, .zgo = report_cycle }, "-O1 -rcdebug leak: the program exited with code 0\n");
}

test cutReport {
    inline for (.{
        .{ "", "", "" },
        .{ "a\nb rcdebug: c\n", "a\nb rcdebug: c\n", "" },
        .{ "rcdebug: a\n", "", "rcdebug: a\n" },
        .{ "a\nrcdebug: b\nrcdebug: c\n", "a\n", "rcdebug: b\nrcdebug: c\n" },
    }) |case| {
        const program, const written = cutReport(case[0]);
        try std.testing.expectEqualStrings(case[1], program);
        try std.testing.expectEqualStrings(case[2], written);
    }
}

test "an unsupported program must be refused with a message" {
    const source = "// opt: 0\n// unsupported: no maps yet\n\npackage main\n";
    try Case.expect(.{ .source = source, .zgo = "echo 'p.go:1:1: no maps' >&2; exit 1" }, "");
    try Case.expect(.{ .source = source, .zgo = Case.builds("echo hello") }, "-O0 stale marker: zgo builds this program now; remove `unsupported`\n");
    try Case.expect(.{ .source = source, .zgo = "exit 1" }, "-O0 build failed: zgo build exited with code 1, with nothing on stderr\n");
    try Case.expect(.{ .source = source, .zgo = "echo panic >&2; kill -ABRT $$" }, "-O0 crash: zgo build terminated with signal ABRT\n");
}

test "a program that differs is compared with its own output" {
    const case: Case = .{
        .source = "// opt: 0\n// differs: prints the name of the compiler\n\npackage main\n",
        .go = "echo gc",
        .zgo = Case.builds("echo zgo"),
        .stdout = "zgo\n",
    };
    try case.expect("");
    var wrong = case;
    wrong.zgo = Case.builds("echo other");
    try wrong.expect("-O0 wrong output: stdout, line 1:\n");
    var same = case;
    same.zgo = Case.builds("echo gc");
    try same.expect("-O0 stale marker: zgo behaves like Go now; remove `differs`\n");
}

test "a test that stock Go contradicts is bad" {
    try Case.expect(.{ .go = "echo hello >&2", .zgo = Case.builds("") }, "bad test: the program prints to stderr, which only `// stderr` compares\n");
    try Case.expect(.{ .go = "exit 2", .zgo = Case.builds("exit 2") }, "bad test: with stock Go, the program exited with code 2, with nothing on stderr\n");
    try Case.expect(.{ .go = "sleep 60; :", .zgo = Case.builds(""), .run_timeout = .fromSeconds(2) }, "bad test: with stock Go, the program did not end before the timeout, with nothing on stderr\n");
}

test "directives" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";

    const parsed = try Directives.parse(arena,
        \\//go:build !ignore
        \\
        \\// Prints something. The exit code matters.
        \\// exit: 2
        \\// opt: 0 1 3
        \\// stderr
        \\// cyclic
        \\// unsupported: needs maps: see T30
        \\// differs: prints an address
        \\
        \\package main
        \\
        \\// exit: 9
        \\
    , &problem);
    try std.testing.expectEqualDeep(Directives{
        .exit = 2,
        .opt = "013",
        .stderr = true,
        .cyclic = true,
        .unsupported = "needs maps: see T30",
        .differs = "prints an address",
    }, parsed);
    try std.testing.expectEqualDeep(Directives{}, try Directives.parse(arena, "package main\n", &problem));

    inline for (.{
        .{ "// unsuported: maps", "unknown directive \"unsuported\"" },
        .{ "// Exit: 2", "unknown directive \"Exit\"" },
        .{ "// exit: 256", "bad directive \"exit: 256\"" },
        .{ "// exit 2", "bad directive \"exit 2\"" },
        .{ "// opt: 4", "bad directive \"opt: 4\"" },
        .{ "// stderr: yes", "bad directive \"stderr: yes\"" },
        .{ "// unsupported:", "bad directive \"unsupported:\"" },
        .{ "// cyclic\n// cyclic", "bad directive \"cyclic\"" },
    }) |case| {
        try std.testing.expectError(error.BadDirective, Directives.parse(arena, case[0], &problem));
        try std.testing.expectEqualStrings(case[1], problem);
    }
}

test "a filter names one program or matches several" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names: []const []const u8 = &.{ "map.go", "map_range.go", "packages" };
    inline for (.{
        .{ null, names },
        .{ "map", names[0..1] },
        .{ "map.go", names[0..1] },
        .{ "test/run/packages/", names[2..] },
        .{ "ma", names[0..2] },
        .{ "chan", names[0..0] },
        .{ "", names[0..0] },
    }) |case| {
        try std.testing.expectEqualDeep(@as([]const []const u8, case[1]), try select(arena, names, case[0]));
    }
}

test "commands are quoted for a shell" {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeCommand(&w, &.{ "/a b/zgo", "build", "it's" }, "test/run/p", "/w/p");
    try std.testing.expectEqualStrings("(cd test/run/p && '/a b/zgo' build 'it'\\''s') && /w/p", w.buffered());
}

test "the report has the failing command and a summary" {
    var buffer: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    const programs: []const []const u8 = &.{ "a.go", "b.go", "c.go" };
    const ok = try report(&w, "test/run", programs, &.{
        .{},
        .{ .unsupported = "no maps" },
        .{ .failures = &.{.{ .kind = .crash, .setting = .{ .level = '2', .checks = true }, .detail = "boom", .command = "zgo build c.go" }} },
    }, true);
    try std.testing.expect(!ok);
    try std.testing.expectEqualStrings(
        \\ok a.go
        \\unsupported b.go: no maps
        \\FAIL c.go -O2 -rcdebug: crash
        \\    boom
        \\    $ zgo build c.go
        \\test/run: 3 programs, 1 passed, 1 unsupported, 1 failed
        \\
    , w.buffered());
}

test "relative work and zgo paths work for directory programs" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "programs/pkg");
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.writeFile(io, .{ .sub_path = "programs/pkg/go.mod", .data = "module example.com/pkg\n\ngo 1.27\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "programs/pkg/main.go", .data = "// opt: 0\n// stderr\n\npackage main\n\nfunc main() { println(\"hello\") }\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "fake-zgo",
        .data = "#!/bin/sh\nout=$4\ncat > \"$out\" <<'EOF'\n#!/bin/sh\necho hello >&2\nEOF\nchmod +x \"$out\"\n",
    });
    const fake_zgo_file = try tmp.dir.openFile(io, "fake-zgo", .{});
    defer fake_zgo_file.close(io);
    try fake_zgo_file.setPermissions(io, .fromMode(0o755));

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const rel_root = try std.fs.path.relative(arena, "/", null, cwd, root);
    const rel_work = try std.fs.path.join(arena, &.{ rel_root, "work" });
    const rel_zgo = try std.fs.path.join(arena, &.{ rel_root, "fake-zgo" });
    const rel_programs = try std.fs.path.join(arena, &.{ rel_root, "programs" });

    const harness: Harness = .{
        .io = io,
        .arena = arena,
        .environ = null,
        .leak_check = null,
        .go = &.{"go"},
        .zgo = &.{rel_zgo},
        .work = rel_work,
        .programs = rel_programs,
    };
    const results = try harness.checkAll(&.{"pkg"});
    try std.testing.expectEqual(@as(usize, 0), results[0].failures.len);
}
