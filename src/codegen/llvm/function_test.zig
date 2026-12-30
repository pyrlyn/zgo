//! Compares the numbers of compiled programs with stock Go.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const io = testing.io;
const gsir = @import("../../gsir/gsir.zig");
const mir = @import("../../mir/mir.zig");
const lower = @import("../../lower/lower.zig").lower;
const frontend = @import("../../gsir/test.zig");
const programs = @import("descriptor_test.zig");
const function = @import("function.zig");
const llvm = @import("llvm.zig");
const Target = programs.Target;

fn lowered(arena: Allocator, file: *const gsir.File) !mir.Module {
    var problem: gsir.Problem = .{};
    const module = lower(arena, testing.allocator, file, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
    try verifyMir(&module);
    return module;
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

/// Makes an object, and returns it.
fn compile(arena: Allocator, m: *const mir.Module, triple: ?[:0]const u8, passes: ?[:0]const u8) ![]const u8 {
    const context: *llvm.Context = try .create(testing.allocator);
    defer context.destroy();
    var machine: llvm.TargetMachine = try .init(context, .{ .triple = triple, .level = if (passes == null) .none else .default });
    defer machine.deinit();
    var module: llvm.Module = .init(&machine, "functions");
    defer module.deinit();
    var problem: mir.Problem = .{};
    function.generate(module, testing.allocator, m, &problem) catch |err| {
        std.debug.print("{f}\n", .{problem});
        return err;
    };
    errdefer std.debug.print("{s}\n", .{context.message});
    try module.verify();
    if (passes) |p| try module.runPasses(p);
    var object: std.Io.Writer.Allocating = .init(arena);
    try module.writeObject(&object.writer);
    return object.written();
}

test "numbers and control flow are those of stock Go" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const repository = std.Io.Dir.cwd();
    try programs.writeFile(tmp.dir, "go.mod", "module example.com/scalars\n\ngo 1.27\n");
    for ([_][]const u8{ "main.go", "cases/cases.go", "ops/ops.go" }) |path| {
        const source = try std.fs.path.join(arena, &.{ "test/scalars", path });
        try programs.writeFile(tmp.dir, path, try repository.readFileAlloc(io, source, arena, .unlimited));
    }

    // The verifiers pass for every target.
    const triples: []const [:0]const u8 = &.{ "arm64-apple-macosx13.0.0", "x86_64-apple-macosx13.0.0", "aarch64-unknown-linux-gnu", "x86_64-unknown-linux-gnu" };
    var modules: [2]mir.Module = undefined;
    for (programs.targets, triples) |target, triple| {
        _ = try frontend.encode(arena, tmp.dir, "./cases", target.goos, target.goarch);
        const is_host = std.mem.eql(u8, target.goos, programs.host.goos) and std.mem.eql(u8, target.goarch, programs.host.goarch);
        inline for (.{ "cases", "ops" }, 0..) |package, i| {
            const path = "example.com/scalars/" ++ package;
            const file = try arena.create(gsir.File);
            file.* = try programs.load(arena, tmp.dir, path);
            var module = try lowered(arena, file);
            if (i == 0) try addWrappers(&module, path);
            try verifyMir(&module);
            _ = try compile(arena, &module, triple, null);
            if (is_host) modules[i] = module;
        }
    }

    var parse_problem: mir.Problem = .{};
    const operations = try mir.parse(arena, try repository.readFileAlloc(io, "test/scalars/operations.mir", arena, .unlimited), &parse_problem);
    try verifyMir(&operations);
    var tested: std.EnumSet(std.meta.Tag(mir.Op)) = .empty;
    for (modules ++ .{operations}) |m| for (m.functions.items) |f| for (f.blocks.items) |block| {
        for (block.instructions.items) |in| tested.insert(in.op);
    };
    for (std.enums.values(std.meta.Tag(mir.Op))) |op| {
        errdefer std.debug.print("{t}\n", .{op});
        try testing.expectEqual(function.isSupported(op), tested.contains(op));
    }

    const expected = try programs.run(arena, tmp.dir, &.{ "go", "build", "-o", "stock", "." }, null);
    try testing.expectEqualStrings("", expected);
    const stock = try tmp.dir.realPathFileAlloc(io, "stock", arena);
    const output = try programs.run(arena, tmp.dir, &.{stock}, null);
    const root = try repository.realPathFileAlloc(io, ".", arena);
    for ([_]?[:0]const u8{ null, "default<O2>" }) |passes| {
        errdefer std.debug.print("with the passes {?s}\n", .{passes});
        try programs.writeFile(tmp.dir, "cases.o", try compile(arena, &modules[0], null, passes));
        try programs.writeFile(tmp.dir, "ops.o", try compile(arena, &modules[1], null, passes));
        try programs.writeFile(tmp.dir, "operations.o", try compile(arena, &operations, null, passes));
        _ = try programs.run(arena, tmp.dir, &.{
            @import("test_options").zig_exe,
            "build-exe",
            "cases.o",
            "ops.o",
            "operations.o",
            "--dep",
            "runtime",
            try std.fmt.allocPrint(arena, "-Mroot={s}/test/scalars/main.zig", .{root}),
            try std.fmt.allocPrint(arena, "-Mruntime={s}/runtime/runtime.zig", .{root}),
            "-femit-bin=scalars",
        }, null);
        const exe = try tmp.dir.realPathFileAlloc(io, "scalars", arena);
        try expectSameLines(output, try programs.run(arena, tmp.dir, &.{exe}, null));

        for ([_][]const u8{ "Divide", "Remainder", "Left", "Right" }) |name| {
            const wanted = try std.process.run(arena, io, .{ .argv = &.{ stock, name } });
            const actual = try std.process.run(arena, io, .{ .argv = &.{ exe, name } });
            const first = wanted.stderr[0 .. std.mem.findScalar(u8, wanted.stderr, '\n').? + 1];
            try testing.expectEqualStrings(first, actual.stderr);
            try testing.expectEqualStrings("", actual.stdout);
            try testing.expectEqual(wanted.term, actual.term);
        }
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
    while (lines.next()) |line| try testing.expectEqualStrings(line, others.next() orelse "");
    try testing.expectEqual(null, others.next());
}
