//! `zgo build`: makes an executable from a package `main` and everything that
//! it imports.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi");
const gsir = @import("gsir/gsir.zig");
const mir = @import("mir/mir.zig");
const lowering = @import("lower/lower.zig");
const object = @import("codegen/llvm/object.zig");
const table = @import("codegen/llvm/table.zig");
const Types = @import("lower/symbol.zig").Types;
const front_end = @import("front.zig");
const Symbols = @import("missing.zig").Symbols;
const Front = front_end.Front;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Options = struct {
    /// Null selects the name of the package or file, like stock Go.
    output: ?[]const u8 = null,
    level: u2 = 2,
    /// Keep what a debugger needs.
    debug: bool = false,
    /// Find wrong counts of references.
    checks: bool = false,
    /// Of goroutines, in bytes.
    stack_size: u64 = abi.stack_size.default,
    /// Print where objects are.
    places: bool = false,
    packages: []const []const u8 = &.{},

    /// Null after it has written what is wrong.
    fn parse(arena: Allocator, args: []const []const u8, err: *Io.Writer) !?Options {
        var options: Options = .{};
        var i: usize = 0;
        while (i < args.len and std.mem.startsWith(u8, args[i], "-")) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "-o")) {
                i += 1;
                if (i == args.len) {
                    try err.writeAll("zgo build: -o needs the name of a file\n");
                    return null;
                }
                options.output = args[i];
            } else if (std.mem.eql(u8, arg, "-g")) {
                options.debug = true;
            } else if (std.mem.eql(u8, arg, "-m")) {
                options.places = true;
            } else if (std.mem.eql(u8, arg, "-rcdebug")) {
                options.checks = true;
            } else if (std.mem.cutPrefix(u8, arg, "-stack=")) |size| {
                options.stack_size = abi.stack_size.parse(size) orelse {
                    try err.writeAll("zgo build: -stack= needs " ++ abi.stack_size.allowed ++ "\n");
                    return null;
                };
            } else if (arg.len == 3 and arg[1] == 'O' and arg[2] >= '0' and arg[2] <= '3') {
                options.level = @intCast(arg[2] - '0');
            } else {
                try err.print("zgo build: unknown option \"{s}\"\n", .{arg});
                return null;
            }
        }
        options.packages = args[i..];
        // The go command has this rule too.
        for (options.packages) |package| if (options.packages.len > 1 and !std.mem.endsWith(u8, package, ".go")) {
            try err.writeAll("zgo build: name one package, or the files of one\n");
            return null;
        };
        if (options.output == null and options.packages.len > 0 and std.mem.endsWith(u8, options.packages[0], ".go")) {
            options.output = try arena.dupe(u8, std.fs.path.stem(options.packages[0]));
        }
        return options;
    }
};

/// Returns the exit code.
pub fn run(init: std.process.Init, args: []const []const u8, err: *Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const options = try Options.parse(arena, args, err) orelse return 2;
    const front = try Front.run(init, options.packages, .{ .variables = options.debug }, err) orelse return 1;
    defer front.deinit();
    if (front.names.len != 1) {
        try err.writeAll("zgo build: name one package, or the files of one\n");
        return 2;
    }
    const directories = try front.directories(arena);
    var build: Build = .{
        .arena = arena,
        .gpa = init.gpa,
        .program = .{ .arena = arena },
        .flows = .{ .arena = arena },
        .unwinds = .{ .arena = arena },
        .symbols = .{ .arena = arena },
        .front = &front,
        .prints_places = options.places,
        .options = .{ .level = options.level, .directories = &directories, .debug = options.debug, .checks = options.checks },
    };
    if (!try build.compile(front.names[0])) return 1;
    try build.addEntry(options.stack_size);
    const main = build.packages.keys()[0];
    return if (try build.link(options.output orelse outputName(main))) 0 else 1;
}

/// Prints the MIR of a package with its counts. Returns the exit code.
pub fn dumpMir(init: std.process.Init, packages: []const []const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const front = try Front.run(init, packages, .{}, err) orelse return 1;
    defer front.deinit();
    for (front.names) |name| {
        var build: Build = .{ .arena = arena, .gpa = init.gpa, .program = .{ .arena = arena }, .flows = .{ .arena = arena }, .unwinds = .{ .arena = arena }, .symbols = .{ .arena = arena }, .front = &front, .options = .{}, .dump = out };
        if (!try build.compile(name)) return 1;
    }
    return 0;
}

/// The last part of an import path that is not a version, such as `v2`.
fn outputName(path: []const u8) []const u8 {
    const last = std.fs.path.basenamePosix(path);
    const digits = std.mem.cutPrefix(u8, last, "v") orelse return last;
    const version = std.fmt.parseInt(u32, digits, 10) catch return last;
    if (version < 2 or digits[0] == '0') return last;
    const parent = std.fs.path.dirnamePosix(path) orelse return last;
    return std.fs.path.basenamePosix(parent);
}

const Package = struct {
    imports: []const []const u8,
    /// Until its objects are made.
    arena: *std.heap.ArenaAllocator,
    lowered: lowering.Result,
    is_done: bool = false,
};

const Build = struct {
    arena: Allocator,
    gpa: Allocator,
    front: *const Front,
    options: object.Options,
    /// Gets the text of the first package instead of objects.
    dump: ?*Io.Writer = null,
    /// By import path. The first one is `main`.
    packages: std.StringArrayHashMapUnmanaged(Package) = .empty,
    /// What the packages so far have for others.
    program: mir.borrow.Program,
    flows: mir.escape.Program,
    unwinds: mir.unwind.Program,
    /// To say what is missing if the linker fails.
    symbols: Symbols,
    /// Whether to print where the objects of the first package are.
    prints_places: bool = false,
    objects: std.ArrayList([]const u8) = .empty,
    /// The symbols of the lists of functions, in the order of the objects.
    lists: std.ArrayList([]const u8) = .empty,

    /// Makes an object from each package, after those that it imports. False after it
    /// has written what is wrong.
    fn compile(build: *Build, main: []const u8) !bool {
        defer for (build.packages.values()) |package| if (!package.is_done) package.arena.deinit();
        if (!try build.lower(main)) return false;
        // Package reflect needs it, too.
        build.options.reflection = build.packages.contains("internal/reflectlite");
        for (build.packages.values()) |*package| {
            try build.program.addAddresses(&package.lowered.module);
            // Descriptors have the addresses of methods, which interfaces call.
            const file = package.lowered.types.file;
            for (file.method_sets) |set| for (set.methods) |method| {
                try build.program.fix(file.string(file.functions[@backingInt(method.function)].symbol));
            };
        }
        return build.finish(0);
    }

    /// Reads and lowers the package and everything that it imports.
    fn lower(build: *Build, main: []const u8) !bool {
        var names: std.ArrayList([]const u8) = .empty;
        try names.append(build.arena, main);
        var next: usize = 0;
        while (next < names.items.len) : (next += 1) {
            const arena = try build.arena.create(std.heap.ArenaAllocator);
            arena.* = .init(build.gpa);
            var is_kept = false;
            defer if (!is_kept) arena.deinit();
            const file = try arena.allocator().create(gsir.File);
            file.* = try build.front.read(arena.allocator(), names.items[next]) orelse return false;
            try build.symbols.add(file);
            const path = file.string(file.packages[0].path);
            if (next == 0 and build.dump == null and !try build.checkMain(file)) return false;

            var imports: std.ArrayList([]const u8) = .empty;
            for (file.packages) |package| if (package.direct) {
                try imports.append(build.arena, try build.arena.dupe(u8, file.string(package.path)));
            };
            // The runtime calls it, also if the program does not.
            if (next == 0 and build.dump == null) for (imports.items) |import| {
                if (std.mem.eql(u8, import, "runtime")) break;
            } else try imports.append(build.arena, "runtime");
            for (imports.items) |import| {
                const name = try front_end.fileName(build.arena, import);
                for (names.items) |known| {
                    if (std.mem.eql(u8, known, name)) break;
                } else try names.append(build.arena, name);
            }
            var problem: gsir.Problem = .{};
            const lowered = lowering.lower(arena.allocator(), build.gpa, file, &problem) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.BadGsir, error.Unsupported => {
                    try build.front.err.print("{f}\n", .{problem});
                    return false;
                },
            };
            try build.packages.put(build.arena, try build.arena.dupe(u8, path), .{ .imports = imports.items, .arena = arena, .lowered = lowered });
            is_kept = true;
        }
        return true;
    }

    fn checkMain(build: *Build, file: *const gsir.File) !bool {
        const package = file.packages[0];
        const err = build.front.err;
        if (!std.mem.eql(u8, file.string(package.name), "main")) {
            try err.print("zgo build: {s} is not a main package\n", .{file.string(package.path)});
            return false;
        }
        const goos = if (builtin.os.tag == .macos) "darwin" else "linux";
        const goarch = if (builtin.cpu.arch == .aarch64) "arm64" else "amd64";
        if (!std.mem.eql(u8, file.goos, goos) or !std.mem.eql(u8, file.goarch, goarch)) {
            try err.print("zgo build: building for {s}/{s} on {s}/{s} is not supported yet\n", .{ file.goos, file.goarch, goos, goarch });
            return false;
        }
        return true;
    }

    /// False after it has written what is wrong.
    fn finish(build: *Build, i: usize) !bool {
        const package = &build.packages.values()[i];
        if (package.is_done) return true;
        package.is_done = true;
        defer package.arena.deinit();
        for (package.imports) |import| if (!try build.finish(build.packages.getIndex(import).?)) return false;
        const scratch = package.arena.allocator();
        const lowered = &package.lowered;
        if (build.dump) |out| {
            try build.count(&lowered.module, false);
            if (i == 0) try mir.write(&lowered.module, out);
            return true;
        }
        try build.count(&lowered.module, build.prints_places and i == 0);
        var options = build.options;
        options.name = build.packages.keys()[i];
        const made = try build.addObject(scratch, &lowered.module, lowered.types, options) orelse return false;
        const list = try std.fmt.allocPrint(build.arena, "{s}$functions", .{options.name});
        var functions = table.make(scratch, &lowered.module, &made, list) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.BadObject => std.debug.panic("cannot read the object of {s}", .{list}),
        };
        std.debug.assert(try build.addObject(scratch, &functions, null, .{}) != null);
        try build.lists.append(build.arena, list);
        return true;
    }

    /// Places the objects and the counts of the module.
    fn count(build: *Build, m: *mir.Module, prints: bool) !void {
        try mir.unwind.run(build.gpa, &build.unwinds, m);
        try build.program.infer(build.gpa, m);
        var decisions: std.ArrayList(mir.escape.Decision) = .empty;
        try mir.escape.run(build.gpa, &build.flows, m, if (prints) &decisions else null);
        try build.printPlaces(m, decisions.items);
        try mir.ownership.insert(build.gpa, m);
        // A mistake of the compiler must not end in a wrong program.
        var bad: mir.Problem = .{};
        mir.verify(build.gpa, m, &bad) catch |e| switch (e) {
            error.OutOfMemory => |oom| return oom,
            error.BadMir => std.debug.panic("wrong MIR: {f}", .{bad}),
        };
    }

    fn printPlaces(build: *Build, m: *const mir.Module, decisions: []mir.escape.Decision) !void {
        std.mem.sort(mir.escape.Decision, decisions, {}, struct {
            fn isBefore(_: void, a: mir.escape.Decision, b: mir.escape.Decision) bool {
                const x = a.pos;
                const y = b.pos;
                return std.mem.order(u32, &.{ x.file, x.line, x.column }, &.{ y.file, y.line, y.column }) == .lt;
            }
        }.isBefore);
        const err = build.front.err;
        for (decisions) |decision| {
            // What the compiler adds has no place in the source.
            if (decision.pos.line == 0) continue;
            try printPosition(m, decision.pos, err);
            const what = std.mem.cutPrefix(u8, decision.what, "type:") orelse decision.what;
            // What a closure captures is in `X0` and so on.
            try err.print(": {s} ", .{if (std.mem.startsWith(u8, what, "struct{F uintptr; X0 ")) "func literal" else what});
            if (decision.leak) |leak| {
                try err.print("is on the heap: {f}", .{leak.reason});
                if (leak.pos.line != 0 and !std.meta.eql(leak.pos, decision.pos)) {
                    try err.writeAll(" at ");
                    try printPosition(m, leak.pos, err);
                }
                try err.writeByte('\n');
            } else try err.writeAll("is on the stack\n");
        }
    }

    fn printPosition(m: *const mir.Module, pos: mir.Position, w: *Io.Writer) !void {
        try w.print("{s}:{d}:{d}", .{ m.files.items[pos.file], pos.line, pos.column });
    }

    /// Compiles the module. Null after it has written
    /// what is wrong.
    fn addObject(build: *Build, scratch: Allocator, m: *mir.Module, types: ?Types, options: object.Options) !?object.Object {
        if (!m.counted) try build.count(m, false);
        try mir.polls.insert(build.gpa, m);
        var problem: []const u8 = "";
        const made = object.make(scratch, build.gpa, m, types, options, &problem) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Failed => {
                try build.front.err.print("zgo: {s}\n", .{problem});
                return null;
            },
        };
        const path = try std.fmt.allocPrint(build.arena, "{s}/{d}.o", .{ build.front.work, build.objects.items.len });
        try Io.Dir.cwd().writeFile(build.front.io, .{ .sub_path = path, .data = made.bytes });
        try build.objects.append(build.arena, path);
        return made;
    }

    /// Adds what runtime/entry.zig needs.
    fn addEntry(build: *Build, stack_size: u64) !void {
        var m: mir.Module = .{ .arena = build.arena };
        var b: mir.Builder = .{ .module = &m, .function = try m.addFunction("zgo_main", .{ .nounwind = true, .c_abi = true }) };
        _ = try b.startBlock(&.{});
        for (try initOrder(build.arena, &build.packages)) |path| try build.addCall(&b, path, "init");
        const end_init = try m.addFunction("zgo_end_init", .{ .nounwind = true, .c_abi = true });
        _ = try b.add(.{ .call = .{ .function = end_init, .args = &.{} } }, &.{});
        try build.addCall(&b, build.packages.keys()[0], "main");
        try b.end(.{ .ret = .{ .values = &.{} } });
        if (b.handler) |handler| {
            b.block = handler;
            const end_panic = try m.addFunction("zgo_end_panic", .{ .nounwind = true, .c_abi = true });
            _ = try b.add(.{ .call = .{ .function = end_panic, .args = &.{} } }, &.{});
            try b.end(.{ .ret = .{ .values = &.{} } });
        }
        b.function = try m.addFunction("zgo_clear_variables", .{ .nounwind = true, .c_abi = true });
        _ = try b.startBlock(&.{});
        for (build.packages.keys(), build.packages.values()) |path, package| if (package.lowered.has_clear) {
            const function = try m.addFunction(try lowering.clearFunction(build.arena, path), .{ .nounwind = true });
            _ = try b.add(.{ .call = .{ .function = function, .args = &.{} } }, &.{});
        };
        try b.end(.{ .ret = .{ .values = &.{} } });
        try table.addLists(&m, build.lists.items);
        try table.add(&m, "zgo_stack_size", &.{.{ .int = .{ .type = .i64, .value = @intCast(stack_size) } }});
        std.debug.assert(try build.addObject(build.arena, &m, null, build.options) != null);
    }

    fn addCall(build: *Build, b: *mir.Builder, path: []const u8, name: []const u8) !void {
        const symbol = try std.fmt.allocPrint(build.arena, "{s}.{s}", .{ path, name });
        const function = try b.module.addFunction(symbol, .{});
        _ = try b.call(.{ .call = .{ .function = function, .args = &.{} } }, &.{});
    }

    fn link(build: *Build, output: []const u8) !bool {
        const err = build.front.err;
        const bin = try std.process.executableDirPathAlloc(build.front.io, build.arena);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(build.arena, &.{ "zig", "cc", "-o", output });
        try argv.appendSlice(build.arena, build.objects.items);
        const runtime = if (build.options.checks) "../lib/libzgort-rcdebug.a" else "../lib/libzgort.a";
        try argv.append(build.arena, try std.fs.path.resolve(build.arena, &.{ bin, runtime }));
        // Panics need it, which is not in the C library of Linux.
        try argv.append(build.arena, "-lunwind");
        // On macOS the program would only refer to the objects, which are gone then. On
        // Linux it can keep the lines, as `zig cc` would remove all symbols with them.
        if (builtin.os.tag == .macos and !build.options.debug) try argv.append(build.arena, "-Wl,-S");
        const result = std.process.run(build.arena, build.front.io, .{ .argv = argv.items }) catch |e| {
            try err.print("zgo: cannot run zig cc, which links the program: {t}\n", .{e});
            return false;
        };
        const ok = result.term == .exited and result.term.exited == 0;
        if (!ok) {
            if (try build.symbols.write(result.stderr, err) == 0) try err.print("zgo: zig cc cannot link the program\n{s}", .{result.stderr});
            // The linker leaves an empty one.
            std.Io.Dir.cwd().deleteFile(build.front.io, output) catch {};
        }
        return ok and (builtin.os.tag != .macos or !build.options.debug or try build.collectDebug(output));
    }

    /// Linkers for macOS leave the debug information in the object files.
    fn collectDebug(build: *Build, output: []const u8) !bool {
        const err = build.front.err;
        const bundle = try std.fmt.allocPrint(build.arena, "{s}.dSYM", .{output});
        const result = std.process.run(build.arena, build.front.io, .{ .argv = &.{ "dsymutil", "-o", bundle, output } }) catch |e| {
            try err.print("zgo: cannot run dsymutil, which -g needs on macOS: {t}\n", .{e});
            return false;
        };
        const ok = result.term == .exited and result.term.exited == 0;
        if (!ok) try err.print("zgo: dsymutil cannot collect the debug information\n{s}", .{result.stderr});
        return ok;
    }
};

/// The packages whose `init` does something, in the order of stock Go. The
/// linker of Go takes, again and again, the first name among the packages
/// whose imports are initialized. Packages without anything to initialize, in
/// themselves and in what they import, do not count.
fn initOrder(arena: Allocator, packages: *const std.StringArrayHashMapUnmanaged(Package)) Allocator.Error![]const []const u8 {
    const count = packages.count();
    // Imports in the order of `packages` can come before or after the
    // package, so this goes on until nothing changes.
    const has_task = try arena.alloc(bool, count);
    for (packages.values(), has_task) |package, *has| has.* = package.lowered.has_init;
    var changed = true;
    while (changed) {
        changed = false;
        for (packages.values(), has_task) |package, *has| {
            if (has.*) continue;
            for (package.imports) |import| if (has_task[packages.getIndex(import).?]) {
                has.* = true;
                changed = true;
            };
        }
    }

    // How many imports still have to be initialized, and who waits for each.
    const missing = try arena.alloc(u32, count);
    @memset(missing, 0);
    const waiting = try arena.alloc(std.ArrayList(u32), count);
    @memset(waiting, .empty);
    var ready: std.PriorityQueue(u32, []const []const u8, compareNames) = .initContext(packages.keys());
    for (packages.values(), has_task, 0..) |package, has, i| {
        if (!has) continue;
        for (package.imports) |import| {
            const on = packages.getIndex(import).?;
            if (!has_task[on]) continue;
            missing[i] += 1;
            try waiting[on].append(arena, @intCast(i));
        }
        if (missing[i] == 0) try ready.push(arena, @intCast(i));
    }
    var order: std.ArrayList([]const u8) = .empty;
    while (ready.pop()) |i| {
        if (packages.values()[i].lowered.has_init) try order.append(arena, packages.keys()[i]);
        for (waiting[i].items) |other| {
            missing[other] -= 1;
            if (missing[other] == 0) try ready.push(arena, other);
        }
    }
    return order.items;
}

fn compareNames(paths: []const []const u8, a: u32, b: u32) std.math.Order {
    return std.mem.order(u8, paths[a], paths[b]);
}

test "names of executables" {
    for ([_][2][]const u8{
        .{ "command", "command" },
        .{ "example.com/a/b", "b" },
        .{ "example.com/a/v2", "a" },
        .{ "example.com/a/v10", "a" },
        .{ "example.com/a/v1", "v1" },
        .{ "example.com/a/v02", "v02" },
        .{ "example.com/a/version", "version" },
        .{ "v2", "v2" },
    }) |case| try std.testing.expectEqualStrings(case[1], outputName(case[0]));
}
