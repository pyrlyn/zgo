//! Compares the numbers of compiled programs with stock Go.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const io = testing.io;
const gsir = @import("../../gsir/gsir.zig");
const mir = @import("../../mir/mir.zig");
const lowering = @import("../../lower/lower.zig");
const Descriptors = @import("descriptor.zig").Descriptors;
const frontend = @import("../../gsir/test.zig");
const programs = @import("descriptor_test.zig");
const function = @import("function.zig");
const llvm = @import("llvm.zig");
const Target = programs.Target;

/// A package after lowering.
const Package = struct { file: gsir.File, lowered: lowering.Result };

fn lowered(arena: Allocator, file: *const gsir.File) !lowering.Result {
    var problem: gsir.Problem = .{};
    const result = lowering.lower(arena, testing.allocator, file, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
    try verifyMir(&result.module);
    return result;
}

fn verifyMir(module: *const mir.Module) !void {
    var problem: mir.Problem = .{};
    mir.verify(testing.allocator, module, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
}

/// Gives the exported functions of a package functions with C's calling
/// convention that call them.
fn addWrappers(m: *mir.Module, package: []const u8) !void {
    for (0..m.functions.items.len) |i| {
        const f = m.functions.items[i];
        const name = std.mem.cutPrefix(u8, f.name, try std.fmt.allocPrint(m.arena, "{s}.", .{package})) orelse continue;
        if (!std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, name, '[') != null) continue;
        var signature = f.signature;
        signature.c_abi = true;
        var b: mir.Builder = .{ .module = m, .function = try m.addFunction(try std.fmt.allocPrint(m.arena, "zgo_test_{s}", .{name}), signature) };
        _ = try b.startBlock(signature.params);
        const args = m.functionAt(b.function).blocks.items[0].params;
        const results = try b.add(.{ .call = .{ .function = @fromBackingInt(@intCast(i)), .args = args } }, signature.results);
        try b.end(.{ .ret = .{ .values = results } });
    }
}

const Options = struct {
    /// The host if null.
    triple: ?[:0]const u8 = null,
    passes: ?[:0]const u8 = null,
};

/// Makes an object, and returns it.
fn compile(arena: Allocator, m: *const mir.Module, package: ?*const Package, options: Options) ![]const u8 {
    const context: *llvm.Context = try .create(testing.allocator);
    defer context.destroy();
    var machine: llvm.TargetMachine = try .init(context, .{ .triple = options.triple, .level = if (options.passes == null) .none else .default });
    defer machine.deinit();
    var module: llvm.Module = .init(&machine, "functions");
    defer module.deinit();
    var gsir_problem: gsir.Problem = .{};
    var descriptors: ?Descriptors = null;
    if (package) |p| {
        descriptors = try .init(arena, module, &p.file, .{ .reflection = false }, &gsir_problem);
        for (p.lowered.descriptors) |t| _ = try descriptors.?.get(t);
    }
    var problem: mir.Problem = .{};
    function.generate(module, testing.allocator, m, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
    if (descriptors) |*d| try d.finish();
    errdefer std.debug.print("{s}\n", .{context.message});
    try module.verify();
    if (options.passes) |p| try module.runPasses(p);
    var object: std.Io.Writer.Allocating = .init(arena);
    try module.writeObject(&object.writer);
    return object.written();
}

/// A program in test/ that calls the functions of packages. main.go does it
/// with stock Go, and main.zig with the packages as zgo compiles them.
const Program = struct {
    arena: Allocator,
    dir: std.Io.Dir,
    name: []const u8,
    names: []const []const u8,
    /// For the host.
    packages: []const Package,
    stock: []const u8,

    /// Compiles the packages for every target, for the verifiers. The first
    /// one has the functions that main.zig calls.
    fn init(arena: Allocator, dir: std.Io.Dir, name: []const u8, names: []const []const u8) !Program {
        const repository = std.Io.Dir.cwd();
        const module_path = try std.fmt.allocPrint(arena, "example.com/{s}", .{name});
        try programs.writeFile(dir, "go.mod", try std.fmt.allocPrint(arena, "module {s}\n\ngo 1.27\n", .{module_path}));
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.append(arena, "main.go");
        for (names) |package| try paths.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}.go", .{ package, package }));
        for (paths.items) |path| {
            const source = try std.fs.path.join(arena, &.{ "test", name, path });
            try programs.writeFile(dir, path, try repository.readFileAlloc(io, source, arena, .unlimited));
        }

        const triples: []const [:0]const u8 = &.{ "arm64-apple-macosx13.0.0", "x86_64-apple-macosx13.0.0", "aarch64-unknown-linux-gnu", "x86_64-unknown-linux-gnu" };
        const packages = try arena.alloc(Package, names.len);
        for (programs.targets, triples) |target, triple| {
            const first = try std.fmt.allocPrint(arena, "./{s}", .{names[0]});
            _ = try frontend.encode(arena, dir, first, target.goos, target.goarch);
            const is_host = std.mem.eql(u8, target.goos, programs.host.goos) and std.mem.eql(u8, target.goarch, programs.host.goarch);
            for (names, packages, 0..) |package_name, *for_host, i| {
                const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ module_path, package_name });
                const package = try arena.create(Package);
                package.file = try programs.load(arena, dir, path);
                package.lowered = try lowered(arena, &package.file);
                if (i == 0) try addWrappers(&package.lowered.module, path);
                try verifyMir(&package.lowered.module);
                _ = try compile(arena, &package.lowered.module, package, .{ .triple = triple });
                if (is_host) for_host.* = package.*;
            }
        }
        try testing.expectEqualStrings("", try programs.run(arena, dir, &.{ "go", "build", "-o", "stock", "." }, null));
        return .{
            .arena = arena,
            .dir = dir,
            .name = name,
            .names = names,
            .packages = packages,
            .stock = try dir.realPathFileAlloc(io, "stock", arena),
        };
    }

    /// Makes the program with main.zig, and returns its path. `more` is another
    /// object that belongs to it.
    fn build(p: Program, passes: ?[:0]const u8, more: ?*const mir.Module) ![]const u8 {
        const arena = p.arena;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ @import("test_options").zig_exe, "build-exe", "-lc" });
        for (p.names, p.packages) |name, *package| {
            const object = try std.fmt.allocPrint(arena, "{s}.o", .{name});
            try programs.writeFile(p.dir, object, try compile(arena, &package.lowered.module, package, .{ .passes = passes }));
            try args.append(arena, object);
        }
        if (more) |m| {
            try programs.writeFile(p.dir, "more.o", try compile(arena, m, null, .{ .passes = passes }));
            try args.append(arena, "more.o");
        }
        const root = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
        try args.appendSlice(arena, &.{
            "--dep",
            "runtime",
            "--dep",
            "attempt",
            try std.fmt.allocPrint(arena, "-Mroot={s}/test/{s}/main.zig", .{ root, p.name }),
            try std.fmt.allocPrint(arena, "-Mruntime={s}/runtime/runtime.zig", .{root}),
            try std.fmt.allocPrint(arena, "-Mattempt={s}/test/attempt.zig", .{root}),
            "-femit-bin=compiled",
        });
        _ = try programs.run(arena, p.dir, args.items, null);
        return p.dir.realPathFileAlloc(io, "compiled", arena);
    }

    /// Runs both programs with this argument, which makes them panic.
    fn expectSamePanic(p: Program, exe: []const u8, arg: []const u8) !void {
        const wanted = try std.process.run(p.arena, io, .{ .argv = &.{ p.stock, arg } });
        const actual = try std.process.run(p.arena, io, .{ .argv = &.{ exe, arg } });
        const first = wanted.stderr[0 .. std.mem.findScalar(u8, wanted.stderr, '\n').? + 1];
        try testing.expectEqualStrings(first, actual.stderr);
        try testing.expectEqualStrings("", actual.stdout);
        try testing.expectEqual(wanted.term, actual.term);
    }
};

const levels = [_]?[:0]const u8{ null, "default<O2>" };

/// The operations in all functions of the modules.
fn operationsOf(modules: []const *const mir.Module, tested: *std.EnumSet(std.meta.Tag(mir.Op))) void {
    for (modules) |m| for (m.functions.items) |f| for (f.blocks.items) |block| {
        for (block.instructions.items) |in| tested.insert(in.op);
    };
}

test "compiled programs do the same as those of stock Go" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tested: std.EnumSet(std.meta.Tag(mir.Op)) = .empty;

    var scalars_dir = testing.tmpDir(.{});
    defer scalars_dir.cleanup();
    const scalars: Program = try .init(arena, scalars_dir.dir, "scalars", &.{ "cases", "ops" });
    var problem: mir.Problem = .{};
    const operations = try mir.parse(arena, try std.Io.Dir.cwd().readFileAlloc(io, "test/scalars/operations.mir", arena, .unlimited), &problem);
    try verifyMir(&operations);
    operationsOf(&.{ &scalars.packages[0].lowered.module, &scalars.packages[1].lowered.module, &operations }, &tested);
    const numbers = try programs.run(arena, scalars.dir, &.{scalars.stock}, null);

    var checks_dir = testing.tmpDir(.{});
    defer checks_dir.cleanup();
    const checks: Program = try .init(arena, checks_dir.dir, "checks", &.{"cases"});
    operationsOf(&.{&checks.packages[0].lowered.module}, &tested);
    const results = try programs.run(arena, checks.dir, &.{checks.stock}, null);

    var data_dir = testing.tmpDir(.{});
    defer data_dir.cleanup();
    const data: Program = try .init(arena, data_dir.dir, "data", &.{"cases"});
    operationsOf(&.{&data.packages[0].lowered.module}, &tested);
    const texts = try programs.run(arena, data.dir, &.{data.stock}, null);

    for (levels) |passes| {
        errdefer std.debug.print("with the passes {?s}\n", .{passes});
        const scalars_exe = try scalars.build(passes, &operations);
        try expectSameLines(numbers, try programs.run(arena, scalars.dir, &.{scalars_exe}, null));
        for ([_][]const u8{ "Divide", "Remainder", "Left", "Right" }) |name| try scalars.expectSamePanic(scalars_exe, name);

        const checks_exe = try checks.build(passes, null);
        try expectSameLines(results, try programs.run(arena, checks.dir, &.{checks_exe}, null));
        for ([_][]const u8{ "Index", "Slice", "Pointer", "Assert" }) |name| try checks.expectSamePanic(checks_exe, name);

        const data_exe = try data.build(passes, null);
        try expectSameLines(texts, try programs.run(arena, data.dir, &.{data_exe}, null));
        try data.expectSamePanic(data_exe, "Make");
    }

    for (std.enums.values(std.meta.Tag(mir.Op))) |op| {
        errdefer std.debug.print("{t}\n", .{op});
        try testing.expectEqual(function.isSupported(op), tested.contains(op));
    }
}

test "an operation that is not supported yet gives an error that names it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context: *llvm.Context = try .create(testing.allocator);
    defer context.destroy();
    var machine: llvm.TargetMachine = try .init(context, .{});
    defer machine.deinit();
    inline for (@typeInfo(mir.Op).@"union".field_names) |name| {
        if (comptime function.isSupported(@field(std.meta.Tag(mir.Op), name))) continue;
        var m: mir.Module = .{ .arena = arena };
        var b: mir.Builder = .{ .module = &m, .function = try m.addFunction("p.f", .{}) };
        _ = try b.startBlock(&.{});
        // `generate` does not look at the operands.
        try b.end(@unionInit(mir.Op, name, undefined));
        try expectUnsupported(&machine, &m, "p.f: " ++ name ++ " is not supported yet");
    }

    // What LLVM leaves to the frontend in C's calling convention.
    var small: mir.Module = .{ .arena = arena };
    _ = try small.addFunction("f", .{ .params = &.{.{ .type = .i8 }}, .c_abi = true });
    try expectUnsupported(&machine, &small, "f: a C function with a small integer or an aggregate is not supported yet");
    var many: mir.Module = .{ .arena = arena };
    _ = try many.addFunction("f", .{ .results = &@as([3]mir.Typed, @splat(.{ .type = .i64 })), .c_abi = true });
    try expectUnsupported(&machine, &many, "f: a C function with 3 results is not supported yet");
}

fn expectUnsupported(machine: *const llvm.TargetMachine, m: *const mir.Module, expected: []const u8) !void {
    var module: llvm.Module = .init(machine, "test");
    defer module.deinit();
    var problem: mir.Problem = .{};
    try testing.expectError(error.Unsupported, function.generate(module, testing.allocator, m, &problem));
    try testing.expectEqualStrings(expected, problem.text);
}

/// The texts are too long to print.
fn expectSameLines(expected: []const u8, actual: []const u8) !void {
    var others = std.mem.splitScalar(u8, actual, '\n');
    var lines = std.mem.splitScalar(u8, expected, '\n');
    var last: []const u8 = "";
    while (lines.next()) |line| {
        errdefer std.debug.print("after {s}\n", .{last});
        try testing.expectEqualStrings(line, others.next() orelse "");
        last = line;
    }
    try testing.expectEqual(null, others.next());
}
