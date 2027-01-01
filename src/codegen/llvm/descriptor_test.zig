//! Compares layouts and descriptors of generated types with stock Go.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;
const io = testing.io;
const gsir = @import("../../gsir/gsir.zig");
const frontend = @import("../../gsir/test.zig");
const Layouts = @import("../../lower/layout.zig").Layouts;
const Descriptors = @import("descriptor.zig").Descriptors;
const c = @import("c.zig");
const llvm = @import("llvm.zig");
const TypeIndex = gsir.TypeIndex;

/// Of each target.
const type_count = 1200;

pub const Target = struct { goos: []const u8, goarch: []const u8 };
pub const targets: []const Target = &.{
    .{ .goos = "darwin", .goarch = "arm64" },
    .{ .goos = "darwin", .goarch = "amd64" },
    .{ .goos = "linux", .goarch = "arm64" },
    .{ .goos = "linux", .goarch = "amd64" },
};

/// The variables with which the generated package starts: rules that random
/// types might not hit, and the types that test/layout/main.zig needs.
const fixed: []const []const u8 = &.{
    "string",
    "error",
    "any",
    "int",
    "uint",
    "*int",
    "[]int",
    "complex64",
    "float64",
    "struct { a uint8; b int32; _ int32; c string; d [2]string }",
    // Something at the end that has no size.
    "struct { a int32; b struct{} }",
    "struct { a int32; b [0]int64 }",
    "struct { a struct{}; b int32 }",
    "struct { _ struct{} }",
    // In an interface without an allocation.
    "struct { p *int }",
    "struct { _ [0]func(); p *int }",
    "[1]struct { f func() }",
    "struct { _ struct{}; p unsafe.Pointer }",
    // Arrays that are long, or would be.
    "[1 << 14]struct { a int32; p *int }",
    "struct { a string; b [5000]struct { f float32; m map[string]int } }",
    "[0][1 << 45]string",
    "[1 << 62]struct{}",
    "[3][0]string",
    "[4][3][2]any",
    "[2][3]func()",
    "*[1 << 40]byte",
    "atomic.Int64",
    "struct { a int32; b atomic.Uint64; c atomic.Pointer[int] }",
    "[2]other.Fields",
    "other.Interface",
    "struct { other.Fields; other.Interface }",
    "struct { *other.Fields }",
    "other.Pair[*T0, other.Pair[int, struct { a int; other.Int }]]",
    "other.Pair[any, chan (<-chan int)]",
    "other.Pair[func(int, ...string) (error, bool), interface { M(); m() }]",
    "interface { M(int, ...string) (int, error); m(func(func()) func() int); other.Interface }",
    "struct { a int \"tag \\\"quoted\\\" \\\\ \\t\"; B []byte `json:\"b\"` }",
    "chan<- chan int",
    "<-chan (chan<- int)",
};

const other_package =
    \\package other
    \\
    \\type Int int
    \\
    \\func (Int) String() string { return "" }
    \\func (*Int) Set(int, ...string) (a, b error) { return nil, nil }
    \\func (Int) hidden() {}
    \\
    \\type Fields struct {
    \\    hidden int16
    \\    Int
    \\    _ bool
    \\    Any any
    \\}
    \\
    \\type Interface interface {
    \\    hidden()
    \\    String() string
    \\}
    \\
    \\type Pair[A, B any] struct {
    \\    a A
    \\    B B
    \\}
    \\
    \\func (Pair[A, B]) First() (a A) { return }
    \\
;

/// Writes random Go types.
const Generator = struct {
    arena: Allocator,
    random: std.Random,
    w: *Writer,
    /// The types T0, T1, ... so far.
    named: std.ArrayList(Info) = .empty,

    const Info = struct {
        comparable: bool = true,
        size: u64 = 8,
        can_embed: bool = false,
        can_embed_pointer: bool = false,
    };

    const names: []const []const u8 = &.{
        "bool",    "int",    "int8",    "int16",     "int32",      "int64",          "uint",  "uint8", "uint16",    "uint32", "uint64", "uintptr",
        "float32", "string", "float64", "complex64", "complex128", "unsafe.Pointer", "error", "any",   "other.Int",
    };

    /// `depth` limits the text. The size is an estimate, never too small.
    fn write(g: *Generator, depth: u32, needs_comparable: bool) (Allocator.Error || Writer.Error)!Info {
        const w = g.w;
        const r = g.random;
        if (depth == 0 or r.uintLessThan(u32, 4) == 0) {
            if (g.named.items.len > 0 and r.boolean()) {
                const i = r.uintLessThan(usize, g.named.items.len);
                const info = g.named.items[i];
                if ((info.comparable or !needs_comparable) and info.size <= 1024) {
                    try w.print("T{d}", .{i});
                    return .{ .comparable = info.comparable, .size = info.size };
                }
            }
            try w.writeAll(names[r.uintLessThan(usize, names.len)]);
            return .{ .size = 16 };
        }
        switch (r.uintLessThan(u32, if (needs_comparable) 9 else 12)) {
            0, 1 => {
                try w.writeByte('*');
                // Any type, also itself and later ones.
                if (r.boolean()) try w.print("T{d}", .{r.uintLessThan(usize, type_count / 2)}) else _ = try g.write(depth - 1, false);
                return .{};
            },
            2 => {
                const elem, const info = try g.part(depth, false);
                try w.print("{s} ({s})", .{
                    ([_][]const u8{ "chan", "chan<-", "<-chan" })[r.uintLessThan(usize, 3)],
                    // Go has a limit for the elements of channels.
                    if (info.size < 1 << 16) elem else "int",
                });
                return .{};
            },
            3, 4 => {
                const elem, const info = try g.part(depth, needs_comparable);
                const some = r.uintLessThan(u64, if (r.uintLessThan(u32, 10) == 0) 400 else 5);
                const len = @min(some, (1 << 14) / @max(info.size, 1));
                try w.print("[{d}]{s}", .{ len, elem });
                return .{ .comparable = info.comparable, .size = len * info.size };
            },
            5, 6, 7 => return g.writeStruct(depth, needs_comparable),
            8 => {
                try w.writeAll("interface { ");
                for (0..r.uintLessThan(usize, 4)) |i| {
                    try w.print("{c}{d}", .{ g.letter('M'), i });
                    try g.signature(depth);
                    try w.writeAll("; ");
                }
                try w.writeByte('}');
                return .{ .size = 16 };
            },
            9 => {
                try w.writeAll("[]");
                _ = try g.write(depth - 1, false);
                return .{ .comparable = false, .size = 24 };
            },
            10 => {
                try w.writeAll("map[");
                _ = try g.write(depth - 1, true);
                try w.writeByte(']');
                _ = try g.write(depth - 1, false);
                return .{ .comparable = false };
            },
            else => {
                try w.writeAll("func");
                try g.signature(depth);
                return .{ .comparable = false };
            },
        }
    }

    fn part(g: *Generator, depth: u32, needs_comparable: bool) !struct { []const u8, Info } {
        const w = g.w;
        defer g.w = w;
        var text: Writer.Allocating = .init(g.arena);
        g.w = &text.writer;
        const info = try g.write(depth - 1, needs_comparable);
        return .{ text.written(), info };
    }

    fn writeStruct(g: *Generator, depth: u32, needs_comparable: bool) (Allocator.Error || Writer.Error)!Info {
        const w = g.w;
        const r = g.random;
        var info: Info = .{ .size = 8, .can_embed = true, .can_embed_pointer = true };
        var embedded: ?usize = null;
        try w.writeAll("struct { ");
        for (0..r.uintLessThan(usize, 6)) |i| {
            if (g.named.items.len > 0 and embedded == null and r.uintLessThan(u32, 5) == 0) {
                const e = r.uintLessThan(usize, g.named.items.len);
                const inner = g.named.items[e];
                const pointer = inner.can_embed_pointer and r.boolean();
                if (pointer or (inner.can_embed and inner.size <= 1024 and (inner.comparable or !needs_comparable))) {
                    try w.print("{s}T{d}; ", .{ if (pointer) "*" else "", e });
                    embedded = e;
                    if (!pointer) {
                        info.size += inner.size + 8;
                        info.comparable = info.comparable and inner.comparable;
                    }
                    continue;
                }
            }
            if (r.uintLessThan(u32, 8) == 0) try w.writeAll("_ ") else try w.print("{c}{d} ", .{ g.letter('F'), i });
            const field = try g.write(depth - 1, needs_comparable);
            info.size += field.size + 8;
            info.comparable = info.comparable and field.comparable;
            if (r.uintLessThan(u32, 8) == 0) try w.print(" `json:\"{d}\"`", .{i});
            try w.writeAll("; ");
        }
        try w.writeByte('}');
        return info;
    }

    /// Sometimes the lower case one.
    fn letter(g: *Generator, upper: u8) u8 {
        return if (g.random.uintLessThan(u32, 3) == 0) std.ascii.toLower(upper) else upper;
    }

    fn signature(g: *Generator, depth: u32) (Allocator.Error || Writer.Error)!void {
        const w = g.w;
        const r = g.random;
        try w.writeByte('(');
        for (0..r.uintLessThan(usize, 3)) |_| {
            _ = try g.write(depth - 1, false);
            try w.writeAll(", ");
        }
        if (r.uintLessThan(u32, 4) == 0) {
            try w.writeAll("...");
            _ = try g.write(depth - 1, false);
        }
        try w.writeAll(") (");
        for (0..r.uintLessThan(usize, 3)) |_| {
            _ = try g.write(depth - 1, false);
            try w.writeAll(", ");
        }
        try w.writeByte(')');
    }

    fn writePackage(g: *Generator) (Allocator.Error || Writer.Error)!void {
        const w = g.w;
        try w.writeAll(
            \\package types
            \\
            \\import (
            \\    "sync/atomic"
            \\    "unsafe"
            \\
            \\    "example.com/layout/other"
            \\)
            \\
            \\
        );
        for (0..type_count / 2) |i| {
            try w.print("type T{d} ", .{i});
            const text, const info = try g.part(4, false);
            try w.print("{s}\n", .{text});
            // Methods and embedding need a type that is no pointer or interface.
            const starts: []const []const u8 = &.{ "*", "interface", "unsafe", "error", "any", "T" };
            const plain = for (starts) |start| {
                if (std.mem.startsWith(u8, text, start)) break false;
            } else true;
            var named = info;
            named.can_embed = plain;
            named.can_embed_pointer = plain;
            try g.named.append(g.arena, named);
            if (!plain or i % 3 != 0) continue;
            try w.print("func (T{d}) V{d}", .{ i, i });
            try g.signature(2);
            try w.print(" {{ panic(0) }}\nfunc (*T{d}) P{d}", .{ i, i });
            try g.signature(1);
            try w.print(" {{ panic(0) }}\nfunc (T{d}) v{d}() {{}}\n", .{ i, i });
        }
        for (0..type_count) |i| {
            try w.print("var V{d} ", .{i});
            if (i < fixed.len) {
                try w.writeAll(fixed[i]);
            } else if (i % 2 == 0) {
                try w.print("T{d}", .{i / 2});
            } else {
                _ = try g.write(3, false);
            }
            try w.writeByte('\n');
        }
        try writeAll(w);
    }
};

/// Puts every type into an interface. So the file has all method sets.
fn writeAll(w: *Writer) Writer.Error!void {
    try w.writeAll("var All = [...]any{\n");
    for (0..type_count) |i| try w.print("\t&V{d},\n", .{i});
    try w.writeAll("}\n");
}

/// The types of V0, V1, ...
fn variables(arena: Allocator, file: *const gsir.File, path: []const u8) ![]const TypeIndex {
    const types = try arena.alloc(TypeIndex, type_count);
    @memset(types, .none);
    const prefix = try std.fmt.allocPrint(arena, "{s}.V", .{path});
    for (file.globals) |global| {
        const number = std.mem.cutPrefix(u8, file.string(global.symbol), prefix) orelse continue;
        types[try std.fmt.parseInt(usize, number, 10)] = file.typ(global.type).pointer;
    }
    try testing.expectEqual(null, std.mem.findScalar(TypeIndex, types, .none));
    return types;
}

/// Returns what the command prints.
pub fn run(arena: Allocator, dir: std.Io.Dir, argv: []const []const u8, target: ?Target) ![]const u8 {
    var environ = try testing.environ.createMap(arena);
    for ([_][2][]const u8{ .{ "GOWORK", "off" }, .{ "GOFLAGS", "" }, .{ "GOTOOLCHAIN", "local" }, .{ "CGO_ENABLED", "0" } }) |setting| {
        try environ.put(setting[0], setting[1]);
    }
    if (target) |t| {
        try environ.put("GOOS", t.goos);
        try environ.put("GOARCH", t.goarch);
    }
    const result = try std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &environ });
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    return result.stdout;
}

/// Writes the start of the lines of test/layout/main.go.
fn writeLayout(arena: Allocator, w: *Writer, layouts: Layouts, i: usize, t: TypeIndex) !void {
    const layout = layouts.of(t);
    try w.print("{d} size {d} align {d} pointers ", .{ i, layout.size, layout.alignment });
    var problem: gsir.Problem = .{};
    const pointers = try layouts.pointers(arena, t, &problem);
    for (0..layout.pointer_bytes / 8) |bit| try w.writeByte('0' + (pointers[bit / 8] >> @intCast(bit % 8) & 1));
    if (layout.equality != .never) try w.writeAll(" comparable");
    if (layout.equality == .bytes) try w.writeAll(" bytes");
    if (layout.isDirect()) try w.writeAll(" direct");
    if (layouts.file.typ(layouts.file.underlying(t)).* == .@"struct") {
        try w.writeAll(" offsets");
        for (layout.offsets) |offset| try w.print(" {d}", .{offset});
    }
    try w.writeAll(" name ");
}

/// A Go file that stock Go only compiles if it computes the same numbers.
fn writeAssertions(w: *Writer, layouts: Layouts, types: []const TypeIndex) !void {
    const file = layouts.file;
    try w.writeAll("package types\n\nimport \"unsafe\"\n\nvar (\n");
    for (types, 0..) |t, i| {
        const layout = layouts.of(t);
        try w.print("\t_ = [1]int{{}}[unsafe.Sizeof(V{d})-{d}]\n", .{ i, layout.size });
        try w.print("\t_ = [1]int{{}}[unsafe.Alignof(V{d})-{d}]\n", .{ i, layout.alignment });
        switch (file.typ(file.underlying(t)).*) {
            .@"struct" => |fields| for (fields, layout.offsets) |field, offset| {
                const name = file.string(field.name);
                if (std.mem.eql(u8, name, "_")) continue;
                if (field.package != .none and
                    !std.mem.eql(u8, file.string(file.packages[@backingInt(field.package) - 1].name), "types")) continue;
                try w.print("\t_ = [1]int{{}}[unsafe.Offsetof(V{d}.{s})-{d}]\n", .{ i, name, offset });
            },
            else => {},
        }
    }
    try w.writeAll(")\n");
}

pub fn writeFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
}

pub const host: Target = .{
    .goos = if (@import("builtin").os.tag == .macos) "darwin" else "linux",
    .goarch = if (@import("builtin").cpu.arch == .aarch64) "arm64" else "amd64",
};

/// Reads a file that `encode` has left in `dir`.
pub fn load(arena: Allocator, dir: std.Io.Dir, path: []const u8) !gsir.File {
    const bytes = try dir.readFileAlloc(io, try std.fmt.allocPrint(arena, "out/{s}.gsir", .{path}), arena, .unlimited);
    var problem: gsir.Problem = .{};
    return frontend.read(arena, bytes, &problem);
}

/// Gives the methods in the descriptors a body.
fn defineMethods(arena: Allocator, module: llvm.Module, file: *const gsir.File) !void {
    var builder: llvm.Builder = .init(module.context);
    defer builder.deinit();
    for (file.method_sets) |set| for (set.methods) |method| {
        const symbol = file.string(file.functions[@backingInt(method.function)].symbol);
        for ([_][]const u8{ "", "$word" }) |suffix| {
            const name = try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ symbol, suffix }, 0);
            const function = c.LLVMGetNamedFunction(module.handle, name) orelse continue;
            if (c.LLVMIsDeclaration(function) == 0) continue;
            c.LLVMSetLinkage(function, .link_once_odr);
            _ = builder.startBlock(function, "");
            builder.retVoid();
        }
    };
}

/// Writes an object with the descriptors of `types` and a table of them.
fn writeObject(arena: Allocator, dir: std.Io.Dir, path: []const u8, table: [:0]const u8, file: *const gsir.File, types: []const TypeIndex) !void {
    const context: *llvm.Context = try .create(testing.allocator);
    defer context.destroy();
    var machine: llvm.TargetMachine = try .init(context, .{});
    defer machine.deinit();
    var module: llvm.Module = .init(&machine, "descriptors");
    defer module.deinit();

    var problem: gsir.Problem = .{};
    var descriptors: Descriptors = try .init(arena, module, file, .{ .reflection = true }, &problem);
    const values = try arena.alloc(*llvm.Value, 1 + types.len);
    const value_types = try arena.alloc(*llvm.Type, values.len);
    @memset(value_types, context.pointerType());
    value_types[0] = context.intType(64);
    values[0] = llvm.constInt(value_types[0], types.len);
    for (types, values[1..]) |t, *value| value.* = try descriptors.get(.{ .type = t, .use = .identity });
    try descriptors.finish();
    llvm.setInitializer(module.addShared(table, context.packedType(value_types), 8), context.constPacked(values));

    for (file.method_sets) |set| for (set.methods) |method| {
        const symbol = file.string(file.functions[@backingInt(method.function)].symbol);
        try testing.expectEqualStrings(symbol, try descriptors.methodSymbol(set.type, method.name, method.package));
    };
    // This file has only descriptors.
    try defineMethods(arena, module, file);

    var object: Writer.Allocating = .init(arena);
    module.writeObject(&object.writer) catch |err| {
        std.debug.print("{s}\n", .{context.message});
        return err;
    };
    try writeFile(dir, path, object.written());
}

test "generated types have the layouts and descriptors of stock Go" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var prng: std.Random.DefaultPrng = .init(20261230);
    var source: Writer.Allocating = .init(arena);
    var generator: Generator = .{ .arena = arena, .random = prng.random(), .w = &source.writer };
    try generator.writePackage();
    const repository = std.Io.Dir.cwd();
    try writeFile(tmp.dir, "go.mod", "module example.com/layout\n\ngo 1.27\n");
    try writeFile(tmp.dir, "types/types.go", source.written());
    try writeFile(tmp.dir, "other/other.go", other_package);
    try writeFile(tmp.dir, "main.go", try repository.readFileAlloc(io, "test/layout/main.go", arena, .unlimited));
    // A second package with the same types.
    var again: Writer.Allocating = .init(arena);
    try again.writer.writeAll("package again\n\nimport \"example.com/layout/types\"\n\n");
    for (0..type_count) |i| try again.writer.print("var V{d} = types.V{d}\n", .{ i, i });
    try writeAll(&again.writer);
    try writeFile(tmp.dir, "again/again.go", again.written());

    const expected = try run(arena, tmp.dir, &.{ "go", "run", "." }, null);
    for (targets) |target| {
        errdefer std.debug.print("for {s}/{s}\n", .{ target.goos, target.goarch });
        _ = try frontend.encode(arena, tmp.dir, "./types", target.goos, target.goarch);
        const file = try load(arena, tmp.dir, "example.com/layout/types");
        const types = try variables(arena, &file, "example.com/layout/types");
        var problem: gsir.Problem = .{};
        const layouts: Layouts = try .init(arena, &file, &problem);

        var assertions: Writer.Allocating = .init(arena);
        try writeAssertions(&assertions.writer, layouts, types);
        try writeFile(tmp.dir, "types/assertions.go", assertions.written());
        _ = try run(arena, tmp.dir, &.{ "go", "build", "./types" }, target);
        try tmp.dir.deleteFile(io, "types/assertions.go");

        var lines = std.mem.splitScalar(u8, expected, '\n');
        for (types, 0..) |t, i| {
            var line: Writer.Allocating = .init(arena);
            try writeLayout(arena, &line.writer, layouts, i, t);
            const go = lines.next().?;
            const end = std.mem.find(u8, go, " name ").? + " name ".len;
            try testing.expectEqualStrings(go[0..end], line.written());
        }
    }

    // The host's, linked and read by a program.
    _ = try frontend.encode(arena, tmp.dir, "./again", host.goos, host.goarch);
    inline for (.{ "types", "again" }) |package| {
        const path = "example.com/layout/" ++ package;
        const file = try load(arena, tmp.dir, path);
        try writeObject(arena, tmp.dir, package ++ ".o", "zgo_test_" ++ package, &file, try variables(arena, &file, path));
    }
    // These have the descriptors of the types that they declare.
    inline for (.{ "example.com/layout/other", "sync/atomic" }, .{ "other", "atomic" }) |path, name| {
        const file = try load(arena, tmp.dir, path);
        try writeObject(arena, tmp.dir, name ++ ".o", "zgo_test_" ++ name, &file, &.{});
    }
    const root = try repository.realPathFileAlloc(io, ".", arena);
    _ = try run(arena, tmp.dir, &.{
        @import("test_options").zig_exe,
        "build-exe",
        "-lc",
        "-lunwind",
        "types.o",
        "again.o",
        "other.o",
        "atomic.o",
        "--dep",
        "runtime",
        try std.fmt.allocPrint(arena, "-Mroot={s}/test/layout/main.zig", .{root}),
        try std.fmt.allocPrint(arena, "-Mruntime={s}/runtime/runtime.zig", .{root}),
        "-femit-bin=descriptors",
    }, null);
    const exe = try tmp.dir.realPathFileAlloc(io, "descriptors", arena);
    const actual = try run(arena, tmp.dir, &.{exe}, null);
    try testing.expectEqualStrings(expected, actual);

    const failed = try std.process.run(arena, io, .{ .argv = &.{ exe, "fail" } });
    try testing.expectEqualStrings("panic: runtime error: comparing uncomparable type []int\n", failed.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, failed.term);
}
