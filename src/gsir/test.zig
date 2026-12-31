//! Tests of the decoder, the verifier and the printer.

const std = @import("std");
const gsir = @import("gsir.zig");
const options = @import("test_options");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const io = testing.io;
const Function = gsir.Function;
const Instruction = gsir.Instruction;
const Op = gsir.Op;
const Operand = gsir.Operand;
const Type = gsir.Type;
const TypeIndex = gsir.TypeIndex;

test {
    _ = gsir;
}

// Files from the frontend

/// Runs `zgo-front encode -text`, and checks that each file is right and has
/// the text that the frontend printed. Returns the files, without those of
/// the standard library.
pub fn encode(arena: Allocator, dir: std.Io.Dir, package: []const u8, goos: []const u8, goarch: []const u8) ![]const []const u8 {
    var environ = try testing.environ.createMap(arena);
    const settings = [_][2][]const u8{
        .{ "GOOS", goos },    .{ "GOARCH", goarch }, .{ "CGO_ENABLED", "0" },
        .{ "GOWORK", "off" }, .{ "GOFLAGS", "" },    .{ "GOTOOLCHAIN", "local" },
    };
    for (settings) |setting| try environ.put(setting[0], setting[1]);
    const front = try std.Io.Dir.cwd().realPathFileAlloc(io, options.zgo_front, arena);
    const result = try std.process.run(arena, io, .{
        .argv = &.{ front, "encode", "-text", "-o", "out", package },
        .cwd = .{ .dir = dir },
        .environ_map = &environ,
    });
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);

    var out = try dir.openDir(io, "out", .{ .iterate = true });
    defer out.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var entries = try out.walk(arena);
    while (try entries.next(io)) |entry| {
        const name = std.mem.cutSuffix(u8, entry.path, ".gsir") orelse continue;
        const bytes = try out.readFileAlloc(io, entry.path, arena, .unlimited);
        const text = try out.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.txt", .{name}), arena, .unlimited);

        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        var problem: gsir.Problem = .{};
        const file = read(scratch.allocator(), bytes, &problem) catch |err| {
            std.debug.print("{s}: {f}\n", .{ entry.path, problem });
            return err;
        };
        var printed: std.Io.Writer.Allocating = .init(scratch.allocator());
        try gsir.writeText(testing.allocator, &file, &printed.writer);
        if (!std.mem.eql(u8, text, printed.written())) {
            std.debug.print("{s}\n", .{entry.path});
            try testing.expectEqualStrings(text, printed.written());
        }
        if (std.mem.startsWith(u8, name, "example.com/")) try files.append(arena, bytes);
    }
    return files.items;
}

pub fn read(arena: Allocator, bytes: []const u8, problem: *gsir.Problem) gsir.Error!gsir.File {
    const file = try gsir.decode(arena, bytes, problem);
    try gsir.verify(arena, testing.allocator, &file, problem);
    return file;
}

test "the graph of net/http has the text that the frontend prints" {
    for ([_][2][]const u8{ .{ "linux", "amd64" }, .{ "darwin", "arm64" } }) |target| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        _ = try encode(arena.allocator(), tmp.dir, "net/http", target[0], target[1]);
    }
}

/// Encodes the programs with which the frontend tests its encoder. They have
/// every type and instruction.
fn encodePrograms(arena: Allocator) ![]const []const u8 {
    var programs = try std.Io.Dir.cwd().openDir(io, "frontend/emit/testdata", .{ .iterate = true });
    defer programs.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var entries = programs.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".txtar")) continue;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        // The format of golang.org/x/tools/txtar.
        const archive = try programs.readFileAlloc(io, entry.name, arena, .unlimited);
        var parts = std.mem.splitSequence(u8, archive, "\n-- ");
        _ = parts.next();
        while (parts.next()) |part| {
            const end = std.mem.indexOf(u8, part, " --").?;
            const name = part[0..end];
            if (std.fs.path.dirname(name)) |parent| try tmp.dir.createDirPath(io, parent);
            // The separator has the last line break.
            const rest = part[end + " --".len ..];
            const data = if (rest.len == 0) rest else try std.mem.concat(arena, u8, &.{ rest[1..], "\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
        }
        try files.appendSlice(arena, try encode(arena, tmp.dir, ".", "linux", "amd64"));
    }
    return files.items;
}

test "damaged files are errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = try encodePrograms(arena.allocator());
    try testing.expect(files.len >= 6);

    var random_state: std.Random.DefaultPrng = .init(8);
    const random = random_state.random();
    for (files) |original| {
        const bytes = try arena.allocator().dupe(u8, original);
        for (0..bytes.len) |len| try testing.expect(!try survives(bytes[0..len]));
        for (0..500) |_| {
            const i = random.uintLessThan(usize, bytes.len);
            const flip = @as(u8, 1) << random.int(u3);
            bytes[i] ^= flip;
            defer bytes[i] ^= flip;
            try testing.expect(!try survives(bytes));
        }

        // With a checksum that is right, as from a frontend with a bug. The
        // result can be a file without an error.
        for (0..500) |_| {
            const len = random.uintLessThan(usize, bytes.len);
            const cut = try arena.allocator().dupe(u8, bytes[0..len]);
            seal(cut);
            _ = try survives(cut);
        }
        const damaged = try arena.allocator().alloc(u8, bytes.len);
        for (0..5000) |_| {
            @memcpy(damaged, bytes);
            for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
                const i = random.uintLessThan(usize, bytes.len - 4);
                switch (random.uintLessThan(u8, 3)) {
                    0 => damaged[i] ^= @as(u8, 1) << random.int(u3),
                    1 => damaged[i] = random.int(u8),
                    else => damaged[i] +%= if (random.boolean()) 1 else 0xff,
                }
            }
            seal(damaged);
            _ = try survives(damaged);
        }
    }
}

/// Writes the checksum.
fn seal(bytes: []u8) void {
    if (bytes.len < 4) return;
    const end = bytes.len - 4;
    std.mem.writeInt(u32, bytes[end..][0..4], std.hash.Crc32.hash(bytes[0..end]), .little);
}

/// Returns whether the file is right. Fails if reading it takes more memory
/// than its size permits.
fn survives(bytes: []const u8) !bool {
    var limited: LimitedAllocator = .{ .left = 64 * bytes.len + (64 << 10) };
    var arena: std.heap.ArenaAllocator = .init(limited.allocator());
    defer arena.deinit();
    var problem: gsir.Problem = .{};
    const file = gsir.decode(arena.allocator(), bytes, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.TooMuchMemory,
        error.BadGsir => {
            try testing.expect(problem.offset.? <= bytes.len and problem.text.len > 0);
            return false;
        },
    };
    gsir.verify(arena.allocator(), limited.allocator(), &file, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.TooMuchMemory,
        error.BadGsir => {
            try testing.expect(problem.text.len > 0);
            return false;
        },
    };
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try gsir.writeText(testing.allocator, &file, &discard.writer);
    return true;
}

const LimitedAllocator = struct {
    left: usize,

    fn allocator(l: *LimitedAllocator) Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const l: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (len > l.left) return null;
        const result = testing.allocator.rawAlloc(len, alignment, ret_addr) orelse return null;
        l.left -= len;
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const l: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        testing.allocator.rawFree(memory, alignment, ret_addr);
        l.left += memory.len;
    }
};

// The decoder

/// Expects that `sections` in a file with a good header and checksum give an
/// error at the byte.
fn expectMalformed(comptime sections: []const u8, offset: usize, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var bytes = ("GSIR\x01" ++ sections ++ "\x00\x00\x00\x00").*;
    seal(&bytes);
    try expectDecodeError(&bytes, offset, text);
}

fn expectDecodeError(bytes: []const u8, offset: usize, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var problem: gsir.Problem = .{};
    try testing.expectError(error.BadGsir, gsir.decode(arena.allocator(), bytes, &problem));
    try testing.expectEqualStrings(text, problem.text);
    try testing.expectEqual(offset, problem.offset.?);
}

test "malformed files are errors at a byte" {
    try expectDecodeError("", 0, "not a GSIR file");
    try expectDecodeError("GSIX\x01", 0, "not a GSIR file");
    try expectDecodeError("GSIR", 4, "the data ends too early");
    try expectDecodeError("GSIR\x02", 4, "GSIR version 2, but this zgo reads version 1");
    try expectDecodeError("GSIR\x01\x00\x00", 7, "the data ends too early");
    try expectDecodeError("GSIR\x01\x00\x00\x00\x00", 5, "wrong checksum, the file is damaged");

    try expectMalformed("", 5, "the data ends too early");
    try expectMalformed("\x02\x00", 5, "2 bytes, but only 1 follow");
    try expectMalformed("\x03\x00\x00\x00", 8, "1 bytes after the end of target");
    try expectMalformed("\x02\x05\x00", 8, "the data ends too early");
    try expectMalformed("\x82\x00\x00\x00", 5, "a number that is not in the shortest form");
    try expectMalformed("\xff\xff\xff\xff\xff\xff\xff\xff\xff\x02", 5, "a number of more than 64 bits");

    const target = "\x02\x00\x00"; // to byte 8
    try expectMalformed(target ++ "\x01\x00", 10, "there is no string 0");
    try expectMalformed(target ++ "\x03\x01\x01a", 10, "string 0 is not empty");
    try expectMalformed(target ++ "\x02\x05\x00", 9, "5 entries in 1 bytes");
    try expectMalformed(target ++ "\x04\x03\x00\x00\x00", 11, "the string is there twice");

    const strings = target ++ "\x04\x02\x00\x01a"; // to byte 13
    try expectMalformed(strings ++ "\x02\x01\x02", 15, "string 2 of 2");
    try expectMalformed(strings ++ "\x01\x00" ++ "\x01\x00", 17, "there is no package 0");
    try expectMalformed(strings ++ "\x01\x00" ++ "\x04\x01\x01\x01\x02", 19, "2 is neither 0 nor 1");

    const packages = strings ++ "\x01\x00" ++ "\x04\x01\x01\x01\x00"; // to byte 20
    try expectMalformed(packages ++ "\x02\x01\x00", 22, "unknown type 0");
    try expectMalformed(packages ++ "\x02\x01\x0d", 22, "unknown type 13");
    try expectMalformed(packages ++ "\x03\x01\x01\x14", 23, "type 20 of 20");
    try expectMalformed(packages ++ "\x05\x02\x01\x02\x01\x02", 24, "the type is there twice");
    try expectMalformed(packages ++ "\x04\x01\x05\x03\x02", 23, "unknown code 3");
    // Two types with one name: `a` as an int and as a string.
    const named = "\x09\x01\x01\x00\x00\x02\x00" ++ "\x09\x01\x01\x00\x00\x11\x00";
    try expectMalformed(packages ++ "\x0f\x02" ++ named, 29, "the type is there twice");
    // Its position is in line 0, and in a file that does not exist.
    try expectMalformed(packages ++ "\x08\x01\x09\x01\x01\x00\x00\x02\x01", 28, "file 1 of 1");
    try expectMalformed(target ++ "\x04\x02\x00\x01a" ++ "\x02\x01\x01" ++ "\x04\x01\x01\x01\x00" ++
        "\x0a\x01\x09\x01\x01\x00\x00\x02\x01\x00\x00", 30, "lines start at 1");

    // Type 19 is func() (int).
    const types = packages ++ "\x06\x01\x07\x00\x01\x02\x00"; // to byte 27
    try expectMalformed(types ++ "\x05\x02\x02\x01\x02\x01", 31, "the constant is there twice");
    try expectMalformed(types ++ "\x03\x01\x01\x02", 30, "2 is neither 0 nor 1");
    try expectMalformed(types ++ "\x04\x01\x02\x80\x00", 30, "a number that is not in the shortest form");
    try expectMalformed(types ++ "\x04\x01\x02\xff\x7f", 30, "a number that is not in the shortest form");
    try expectMalformed(types ++ "\x0c\x01\x02\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", 30, "a number of more than 64 bits");
    try expectMalformed(types ++ "\x04\x01\x0d\x00\x00", 32, "the data ends too early");

    const globals = types ++ "\x01\x00" ++ "\x01\x00"; // to byte 31
    try expectMalformed(globals ++ "\x06\x01\x01\x01\x04\x00\x13", 35, "unknown code 4");
    try expectMalformed(globals ++ "\x06\x01\x01\x01\x01\x10\x13", 36, "unknown flags");
    try expectMalformed(globals ++ "\x06\x01\x01\x01\x01\x00\x02", 37, "a function needs a function type");

    // A function whose body has the bytes.
    const function = "\x01\x01\x01\x01\x00\x13\x00\x00\x00\x00"; // to byte 42
    try expectMalformed(globals ++ "\x0e" ++ function ++ "\x03\x01\x01\x00", 43, "recover block 1 of 1");
    try expectMalformed(globals ++ "\x0f" ++ function ++ "\x04\x00\x01\x01\x08", 46, "unknown instruction 8");
    try expectMalformed(globals ++ "\x11" ++ function ++ "\x06\x00\x01\x01\x80\x00\x01", 48, "block 1 of 1");
    try expectMalformed(globals ++ "\x10" ++ function ++ "\x05\x00\x01\x01\x82\x00", 48, "the data ends too early");
    try expectMalformed(globals ++ "\x11" ++ function ++ "\x06\x00\x01\x01\x83\x00\x02", 48, "constant 0 of 0");
    try expectMalformed(globals ++ "\x11" ++ function ++ "\x06\x00\x01\x01\x83\x00\x08", 48, "function 1 of 1");
    try expectMalformed(globals ++ "\x12" ++ function ++ "\x07\x00\x01\x01\x40\x00\x13\x00", 49, "a closure needs a function");
    try expectMalformed(globals ++ "\x12" ++ function ++ "\x07\x00\x01\x01\x83\x00\x00\x00", 49, "1 bytes after the end of a function");

    const functions = globals ++ "\x01\x00"; // to byte 33
    try expectMalformed(functions ++ "\x03\x01\x02\x01", 36, "1 entries in 0 bytes");
    try expectMalformed(functions ++ "\x01\x00" ++ "\x00", 35, "1 bytes after the last section");
}

// The verifier

/// The types of `Fixture`, after the predeclared ones.
const T = struct {
    const ptr_int = t(0);
    const slice_int = t(1);
    const array_int = t(2);
    const ptr_array = t(3);
    const map = t(4);
    const chan = t(5);
    const recv_chan = t(6);
    const send_chan = t(7);
    const record = t(8);
    const ptr_record = t(9);
    const func = t(10);
    const func_int = t(11);
    const any = t(12);
    const iface = t(13);
    const named = t(14);
    const bytes = t(15);
    const slices = t(16);
    const ptr_uint8 = t(17);
    const func_pair = t(18);
    const method = t(19);
    const everything = t(20);
    const with_iface = t(21);
    const func_variadic = t(22);
    // Only for local values.
    const pair = t(23);
    const int_bool = t(24);
    const next = t(25);
    const iterator = t(26);
    const stack = t(27);
    const ptr_stack = t(28);
    const selected = t(29);
    const next_text = t(30);
    const ptr_named = t(31);

    fn t(i: u32) TypeIndex {
        return @fromBackingInt(TypeIndex.first + i);
    }

    const all = [_]Type{
        .{ .pointer = .int },
        .{ .slice = .int },
        .{ .array = .{ .len = 3, .elem = .int } },
        .{ .pointer = array_int },
        .{ .map = .{ .key = .string, .elem = .int } },
        .{ .chan = .{ .dir = .both, .elem = .int } },
        .{ .chan = .{ .dir = .receive, .elem = .int } },
        .{ .chan = .{ .dir = .send, .elem = .int } },
        .{ .@"struct" = &.{.{ .name = str("A"), .package = .none, .type = .int, .embedded = false, .tag = .empty }} },
        .{ .pointer = record },
        .{ .func = .{ .params = &.{}, .results = &.{}, .variadic = false } },
        .{ .func = .{ .params = &.{.int}, .results = &.{.int}, .variadic = false } },
        .{ .interface = &.{} },
        .{ .interface = &.{
            .{ .name = str("A"), .package = .none, .type = func },
            .{ .name = str("M"), .package = .none, .type = func_int },
        } },
        .{ .named = .{ .package = own, .name = str("T"), .local = 0, .args = &.{}, .underlying = record, .pos = .{} } },
        .{ .slice = .uint8 },
        .{ .@"struct" = &.{.{ .name = str("A"), .package = .none, .type = slice_int, .embedded = false, .tag = .empty }} },
        .{ .pointer = .uint8 },
        .{ .func = .{ .params = &.{}, .results = &.{ .int, .int }, .variadic = false } },
        .{ .func = .{ .params = &.{named}, .results = &.{}, .variadic = false } },
        .{ .func = .{ .params = &values, .results = &.{}, .variadic = false } },
        .{ .interface = &.{.{ .name = str("M"), .package = .none, .type = func_int }} },
        .{ .func = .{ .params = &.{slice_int}, .results = &.{}, .variadic = true } },
        .{ .tuple = &.{ .int, .int } },
        .{ .tuple = &.{ .int, .bool } },
        .{ .tuple = &.{ .bool, .string, .none } },
        .range_iterator,
        .defer_stack,
        .{ .pointer = stack },
        .{ .tuple = &.{ .int, .bool, .int } },
        .{ .tuple = &.{ .bool, .int, .int32 } },
        .{ .pointer = named },
    };

    /// The parameters of the function `ex.F`, so that tests have a value of
    /// every type.
    const values = blk: {
        var list: [17 + 20]TypeIndex = undefined;
        for (&list, 1..) |*entry, i| entry.* = @fromBackingInt(@intCast(i));
        // Not itself.
        list[36] = method;
        break :blk list;
    };
};

const own: gsir.PackageRef = @fromBackingInt(1);

const names = [_][]const u8{
    "", "ex", "other", "A", "M", "T", "ex.F", "ex.closure", "other.F", "ex.T.M", "ex.G", "other.G", "ex.asm", "ex.x",
};

fn str(comptime text: []const u8) gsir.String {
    inline for (names, 0..) |s, i| if (comptime std.mem.eql(u8, s, text)) return @fromBackingInt(i);
    @compileError("no string " ++ text);
}

/// The parameter with the type.
fn v(t: TypeIndex) Operand {
    return local(@backingInt(t) - 1);
}

fn local(i: u32) Operand {
    return .init(.local, i);
}

/// The first value after the parameters.
const first = T.values.len;

const const_int: Operand = .init(.constant, 0);
const const_slice: Operand = .init(.constant, 1);
const const_string: Operand = .init(.constant, 2);
const f_closure: Operand = .init(.function, 1);
const f_other: Operand = .init(.function, 2);

const ret: Instruction = .{ .op = .{ .@"return" = &.{} } };

fn jump(to: u32) Instruction {
    return .{ .op = .{ .jump = @fromBackingInt(to) } };
}

fn branch(then: u32, other: u32) Instruction {
    return .{ .op = .{ .@"if" = .{ .cond = v(.bool), .then = @fromBackingInt(then), .@"else" = @fromBackingInt(other) } } };
}

fn give(t: TypeIndex, op: Op) Instruction {
    return .{ .type = t, .op = op };
}

fn call(t: TypeIndex, builtin: gsir.Builtin, args: []const Operand) Instruction {
    return give(t, .{ .call = .{ .callee = .{ .builtin = builtin }, .args = args } });
}

/// A small file that is right, for tests to break.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    packages: []gsir.Package = &.{},
    types: []Type = &.{},
    constants: []gsir.Constant = &.{},
    globals: []gsir.Global = &.{},
    functions: []Function = &.{},
    method_sets: []gsir.MethodSet = &.{},

    fn init() !Fixture {
        var f: Fixture = .{ .arena = .init(testing.allocator) };
        errdefer f.arena.deinit();
        const a = f.arena.allocator();
        f.packages = try a.dupe(gsir.Package, &.{
            .{ .path = str("ex"), .name = str("ex"), .direct = false },
            .{ .path = str("other"), .name = str("other"), .direct = true },
        });
        f.types = try std.mem.concat(a, Type, &.{ &@as([TypeIndex.first]Type, @splat(.predeclared)), &T.all });
        f.constants = try a.dupe(gsir.Constant, &.{
            .{ .type = .int, .value = .{ .int = 1 } },
            .{ .type = T.slice_int, .value = .zero },
            .{ .type = .string, .value = .{ .string = str("A") } },
            .{ .type = .int8, .value = .{ .int = -128 } },
            .{ .type = .uint8, .value = .{ .uint = 255 } },
        });
        const global: gsir.Global = .{
            .symbol = str("ex.G"),
            .package = .own,
            .type = T.ptr_int,
            .defined = true,
            .link_name = .empty,
            .embeds = &.{},
            .pos = .{},
        };
        f.globals = try a.dupe(gsir.Global, &.{ global, global });
        f.globals[1].symbol = str("other.G");
        f.globals[1].package = @fromBackingInt(1);
        f.globals[1].defined = false;
        const function: Function = .{
            .symbol = str("ex.F"),
            .package = own,
            .kind = .defined,
            .flags = .{},
            .type = T.everything,
            .link_name = .empty,
            .pos = .{},
            .params = &@as([T.values.len]gsir.String, @splat(.empty)),
            .free = &.{},
            .parent = .none,
            .blocks = &.{&.{ret}},
        };
        f.functions = try a.dupe(Function, &.{ function, function, function, function, function, function });
        const closure = &f.functions[1];
        closure.symbol = str("ex.closure");
        closure.type = T.func;
        closure.params = &.{};
        closure.free = &.{.{ .name = .empty, .type = .int }};
        const other = &f.functions[2];
        other.symbol = str("other.F");
        other.package = @fromBackingInt(2);
        other.kind = .imported;
        other.type = T.func_int;
        other.params = &.{.empty};
        const method = &f.functions[3];
        method.symbol = str("ex.T.M");
        method.type = T.method;
        method.params = &.{.empty};
        const assembly = &f.functions[4];
        assembly.symbol = str("ex.asm");
        assembly.kind = .external;
        assembly.flags.no_escape = true;
        assembly.type = T.func;
        assembly.params = &.{};
        const pair = &f.functions[5];
        pair.symbol = str("ex.x");
        pair.kind = .external;
        pair.type = T.func_pair;
        pair.params = &.{};
        f.method_sets = try a.dupe(gsir.MethodSet, &.{
            .{ .type = T.named, .methods = comptime &.{.{ .name = str("M"), .package = .none, .function = @fromBackingInt(3) }} },
        });
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }

    /// Expects that the file is right, or the problem that it has.
    fn expect(f: *Fixture, text: ?[]const u8) !void {
        const file: gsir.File = .{
            .goos = "linux",
            .goarch = "amd64",
            .strings = &names,
            .packages = f.packages,
            .types = f.types,
            .constants = f.constants,
            .globals = f.globals,
            .functions = f.functions,
            .method_sets = f.method_sets,
        };
        var problem: gsir.Problem = .{};
        gsir.verify(f.arena.allocator(), testing.allocator, &file, &problem) catch |err| {
            if (err != error.BadGsir) return err;
            try testing.expectEqualStrings(text orelse "no problem", problem.text);
            return;
        };
        if (text) |t| {
            std.debug.print("expected: {s}\n", .{t});
            return error.TestExpectedError;
        }
        // What is right can also be printed.
        var discard: std.Io.Writer.Discarding = .init(&.{});
        try gsir.writeText(testing.allocator, &file, &discard.writer);
    }
};

/// Expects that a table is wrong with another value in a field of an entry.
fn expectField(comptime table: []const u8, i: usize, comptime field: []const u8, value: Field(table, field), text: ?[]const u8) !void {
    var f: Fixture = try .init();
    defer f.deinit();
    @field(@field(f, table)[i], field) = value;
    try f.expect(text);
}

fn Field(comptime table: []const u8, comptime field: []const u8) type {
    return @FieldType(std.meta.Child(@FieldType(Fixture, table)), field);
}

fn expectType(t: Type, text: ?[]const u8) !void {
    var f: Fixture = try .init();
    defer f.deinit();
    // Nothing else needs the last type.
    const last = f.types.len - 1;
    f.types[last] = t;
    try f.expect(if (text) |x| try std.fmt.allocPrint(f.arena.allocator(), "type {d}: {s}", .{ last, x }) else null);
}

fn expectBlocks(blocks: []const []const Instruction, recover: u32, place: []const u8, text: []const u8) !void {
    var f: Fixture = try .init();
    defer f.deinit();
    f.functions[0].blocks = blocks;
    f.functions[0].recover = @fromBackingInt(recover);
    if (place.len == 0 and text.len == 0) return f.expect(null);
    const full = try std.fmt.allocPrint(f.arena.allocator(), "function 0 (ex.F){s}: {s}", .{ place, text });
    try f.expect(full);
}

/// Expects that the instruction is right.
fn accept(in: Instruction) !void {
    errdefer std.debug.print("in {t}\n", .{in.op});
    try expectBlocks(&.{&.{ in, ret }}, 0, "", "");
}

/// Expects that the instruction is wrong.
fn reject(in: Instruction, text: []const u8) !void {
    errdefer std.debug.print("in {t}\n", .{in.op});
    try expectBlocks(&.{&.{ in, ret }}, 0, ", block 0, instruction 0", text);
}

test "the rules of the tables" {
    {
        var f: Fixture = try .init();
        defer f.deinit();
        try f.expect(null);
    }
    try expectField("packages", 1, "path", .empty, "package 1: it has no path");
    try expectField("packages", 1, "path", str("ex"), "package 1: the path is there twice");

    try expectField("constants", 0, "type", .none, "constant 0: a type is missing");
    try expectField("constants", 0, "type", T.pair, "constant 0: only local values have type 42");
    try expectField("constants", 3, "value", .{ .int = 128 }, "constant 3: the value does not fit into 8 bits");
    try expectField("constants", 4, "value", .{ .uint = 256 }, "constant 4: the value does not fit into 8 bits");

    try expectField("globals", 0, "type", .int, "global 0: the type is not a pointer");
    try expectField("globals", 0, "type", T.ptr_stack, "global 0: only local values have type 46");
    const defines = "the file defines the variables of its own package, and no others";
    try expectField("globals", 0, "defined", false, "global 0: " ++ defines);
    try expectField("globals", 1, "defined", true, "global 1: " ++ defines);
    try expectField("globals", 1, "link_name", str("A"), "global 1: only the file that defines it has its link name and embedded files");
    try expectField("globals", 0, "symbol", .empty, "global 0: it has no symbol");
    try expectField("globals", 1, "symbol", str("ex.G"), "global 1: the symbol ex.G is there twice");
    const files: []const gsir.Global.Embed = &.{
        .{ .name = str("A"), .content = .empty },
        .{ .name = str("M"), .content = .empty },
    };
    try expectField("globals", 0, "embeds", files, "global 0: a variable of this type has no embedded files");
    {
        var f: Fixture = try .init();
        defer f.deinit();
        f.types[@backingInt(T.ptr_int)] = .{ .pointer = T.bytes };
        f.functions[0].blocks = &.{&.{ret}};
        f.globals[0].embeds = files[0..1];
        try f.expect(null);
        f.globals[0].embeds = files;
        try f.expect("global 0: only one file can be embedded here");
        f.types[@backingInt(T.ptr_int)] = .{ .pointer = T.named };
        try f.expect(null);
        f.globals[0].embeds = &.{ files[1], files[0] };
        try f.expect("global 0: the embedded files are not sorted");
    }

    try expectField("functions", 1, "symbol", .empty, "function 1 (): it has no symbol");
    try expectField("functions", 1, "symbol", str("ex.F"), "function 1 (ex.F): the symbol ex.F is there twice");
    try expectField("functions", 2, "package", own, "function 2 (other.F): the file has to define the function");
    try expectField("functions", 2, "link_name", str("A"), "function 2 (other.F): only the file of its package has the link name");
    try expectField("functions", 1, "package", .none, "function 1 (ex.closure): the function belongs to another package");
    try expectField("functions", 1, "flags", .{ .no_escape = true }, "function 1 (ex.closure): noescape on a function with a body");
    try expectField("functions", 1, "flags", .{ .wrapper = true }, "function 1 (ex.closure): a wrapper has to be shared");
    try expectField("functions", 1, "flags", .{ .loop_body = true }, "function 1 (ex.closure): a loop body needs a parent");
    const free: []const Function.Variable = &.{.{ .name = .empty, .type = T.stack }};
    try expectField("functions", 1, "free", free, "function 1 (ex.closure): only local values have type 46");
    try expectField("functions", 1, "parent", @fromBackingInt(1), null);
    try expectField("functions", 1, "parent", @fromBackingInt(2), "function 1 (ex.closure): the function is inside itself");

    const set = "method set 0: ";
    try expectField("method_sets", 0, "type", .none, set ++ "a type is missing");
    try expectField("method_sets", 0, "type", T.any, set ++ "an interface has no method set");
    try expectField("method_sets", 0, "type", T.record, set ++ "ex.T.M takes another receiver");
    try expectField("method_sets", 0, "methods", &.{}, set ++ "the method set is empty");
    const method = struct {
        fn method(name: gsir.String, package: gsir.PackageRef, function: u32) gsir.MethodSet.Method {
            return .{ .name = name, .package = package, .function = @fromBackingInt(function) };
        }
    }.method;
    const other: gsir.PackageRef = @fromBackingInt(2);
    try expectField("method_sets", 0, "methods", &.{ method(str("M"), .none, 3), method(str("M"), own, 3), method(str("M"), other, 3) }, null);
    try expectField("method_sets", 0, "methods", &.{ method(str("M"), own, 3), method(str("M"), .none, 3) }, set ++ "the methods are not sorted");
    try expectField("method_sets", 0, "methods", &.{ method(str("M"), .none, 3), method(str("A"), .none, 3) }, set ++ "the methods are not sorted");
    try expectField("method_sets", 0, "methods", &.{ method(str("M"), .none, 3), method(str("M"), .none, 3) }, set ++ "the methods are not sorted");
    {
        var f: Fixture = try .init();
        defer f.deinit();
        f.functions[3].free = &.{.{ .name = .empty, .type = .int }};
        try f.expect(set ++ "ex.T.M has free variables");
        f.functions[3].free = &.{};
        f.method_sets = try f.arena.allocator().dupe(gsir.MethodSet, &.{ f.method_sets[0], f.method_sets[0] });
        try f.expect("method set 1: the method sets are not sorted");
    }
}

test "the rules of types" {
    const missing = "a type is missing";
    try expectType(.{ .pointer = .none }, missing);
    try expectType(.{ .slice = .none }, missing);
    try expectType(.{ .slice = T.stack }, "only local values have type 46");
    try expectType(.{ .slice = T.iterator }, "only local values have type 45");
    try expectType(.{ .slice = T.pair }, "only local values have type 42");
    try expectType(.{ .pointer = T.pair }, "only local values have type 42");
    try expectType(.{ .array = .{ .len = 1, .elem = .none } }, missing);
    try expectType(.{ .array = .{ .len = 1 << 63, .elem = .int } }, "the array is too long");
    try expectType(.{ .map = .{ .key = .none, .elem = .int } }, missing);
    try expectType(.{ .map = .{ .key = .int, .elem = .none } }, missing);
    try expectType(.{ .map = .{ .key = T.slices, .elem = .int } }, "the keys of the map cannot be compared");
    try expectType(.{ .chan = .{ .dir = .both, .elem = .none } }, missing);
    const field: Type.Field = .{ .name = .empty, .package = .none, .type = .none, .embedded = false, .tag = .empty };
    try expectType(.{ .@"struct" = &.{field} }, missing);
    try expectType(.{ .func = .{ .params = &.{.none}, .results = &.{}, .variadic = false } }, missing);
    try expectType(.{ .func = .{ .params = &.{}, .results = &.{.none}, .variadic = false } }, missing);
    const variadic = "the last parameter of a variadic function is a slice";
    try expectType(.{ .func = .{ .params = &.{}, .results = &.{}, .variadic = true } }, variadic);
    try expectType(.{ .func = .{ .params = &.{.int}, .results = &.{}, .variadic = true } }, variadic);
    try expectType(.{ .interface = &.{.{ .name = .empty, .package = .none, .type = .int }} }, "a method needs a function type");
    try expectType(.{ .interface = &.{
        .{ .name = str("M"), .package = .none, .type = T.func },
        .{ .name = str("A"), .package = .none, .type = T.func },
    } }, "the methods are not sorted");
    try expectType(.{ .tuple = &.{ .int, T.pair } }, "only local values have type 42");

    var named: Type.Named = .{ .package = own, .name = str("A"), .local = 0, .args = &.{.none}, .underlying = .int, .pos = .{} };
    try expectType(.{ .named = named }, missing);
    named.args = &.{};
    try expectType(.{ .named = named }, null);
    named.package = .none;
    try expectType(.{ .named = named }, "the type has no package");
    named.package = own;
    named.underlying = .none;
    try expectType(.{ .named = named }, missing);
    named.underlying = T.named;
    try expectType(.{ .named = named }, "the underlying type has a name");

    // Type 50 is the last one.
    const last = T.ptr_named;
    try expectType(.{ .pointer = last }, "the type contains itself");
    named.underlying = .int;
    named.args = &.{last};
    try expectType(.{ .named = named }, "the type contains itself");

    // A type with a name can contain itself behind a pointer, but not directly.
    var f: Fixture = try .init();
    defer f.deinit();
    f.functions[0].blocks = &.{&.{ret}};
    f.types[@backingInt(T.record)] = .{ .@"struct" = &.{.{ .name = .empty, .package = .none, .type = last, .embedded = false, .tag = .empty }} };
    f.types[@backingInt(last)] = .{ .pointer = T.named };
    try f.expect(null);
    f.types[@backingInt(last)] = .{ .array = .{ .len = 1, .elem = T.named } };
    try f.expect("type 33: the type contains itself");
}

test "nested types" {
    const count = 100_000;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const types = try arena.allocator().alloc(Type, TypeIndex.first + count);
    @memset(types[0..TypeIndex.first], .predeclared);
    for (types[TypeIndex.first..], TypeIndex.first..) |*t, i| t.* = .{ .pointer = @fromBackingInt(@intCast(i + 1)) };
    types[types.len - 1] = .{ .slice = .int };
    const packages = [_]gsir.Package{.{ .path = str("ex"), .name = str("ex"), .direct = false }};
    var file: gsir.File = .{ .strings = &names, .packages = &packages, .types = types };
    var problem: gsir.Problem = .{};
    try testing.expectError(error.BadGsir, gsir.verify(arena.allocator(), testing.allocator, &file, &problem));
    try testing.expectStringEndsWith(problem.text, "more than 1000 types are nested");

    file.types = types[0 .. TypeIndex.first + 1000];
    types[file.types.len - 1] = .{ .slice = .int };
    try gsir.verify(arena.allocator(), testing.allocator, &file, &problem);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    try gsir.writeText(testing.allocator, &file, &discard.writer);

    // Structs with names can contain each other to any depth.
    file.types = types;
    for (types[TypeIndex.first..], TypeIndex.first..) |*t, i| {
        t.* = if (i % 2 == 1) .{ .named = .{
            .package = own,
            .name = str("A"),
            .local = @intCast(i),
            .args = &.{},
            .underlying = @fromBackingInt(@intCast(i + 1)),
            .pos = .{},
        } } else .{ .array = .{ .len = 1, .elem = @fromBackingInt(@intCast(i + 1)) } };
    }
    types[types.len - 1] = .{ .slice = .int };
    try gsir.verify(arena.allocator(), testing.allocator, &file, &problem);
}

test "the rules of blocks" {
    const none = "";
    const jump1 = &.{jump(1)};
    try expectBlocks(&.{&.{}}, 0, ", block 0, instruction 0", "the block is empty");
    const one = "a block has one terminator, at its end";
    try expectBlocks(&.{&.{ ret, ret }}, 0, ", block 0, instruction 0", one);
    const store: Instruction = .{ .op = .{ .store = .{ .address = v(T.ptr_int), .value = v(.int) } } };
    try expectBlocks(&.{&.{store}}, 0, ", block 0, instruction 0", one);
    try expectBlocks(&.{ &.{branch(1, 1)}, &.{ret} }, 0, ", block 0, instruction 0", "both ways lead to one block");
    try expectBlocks(&.{&.{jump(0)}}, 0, ", block 0, instruction 0", "nothing can jump to block 0");
    try expectBlocks(&.{ jump1, &.{ret} }, 1, ", block 0, instruction 0", "nothing can jump to block 1");
    try expectBlocks(&.{ &.{ret}, &.{ret} }, 0, ", block 1, instruction 0", "nothing leads to the block");
    // Two blocks that only lead to each other.
    try expectBlocks(&.{ &.{ret}, &.{jump(2)}, jump1 }, 0, ", block 1, instruction 0", "nothing leads to the block");
    try expectBlocks(&.{&.{ give(.none, .{ .load = v(T.ptr_int) }), ret }}, 0, ", block 0, instruction 0", "the result has no type");

    // Dominance: 0 -> 1, 2; 1 -> 3; 2 -> 3; 3 -> 1. A value is made in block 1.
    const make = give(.int, .{ .load = v(T.ptr_int) });
    const use: Instruction = .{ .op = .{ .store = .{ .address = v(T.ptr_int), .value = local(first) } } };
    const missing = "t37 does not exist here";
    try expectBlocks(&.{&.{ make, use, ret }}, 0, none, none);
    try expectBlocks(&.{&.{ use, make, ret }}, 0, ", block 0, instruction 0", missing);
    try expectBlocks(&.{&.{ give(.int, .{ .neg = local(first) }), ret }}, 0, ", block 0, instruction 0", missing);
    try expectBlocks(&.{&.{ use, ret }}, 0, ", block 0, instruction 0", "there is no t37");
    try expectBlocks(&.{ &.{branch(1, 2)}, &.{ make, jump(3) }, &.{ use, jump(3) }, &.{ret} }, 0, ", block 2, instruction 0", missing);
    try expectBlocks(&.{ &.{branch(1, 2)}, &.{ make, jump(3) }, &.{jump(3)}, &.{ use, ret } }, 0, ", block 3, instruction 0", missing);
    try expectBlocks(&.{ jump1, &.{ make, branch(2, 3) }, &.{ use, jump(3) }, &.{ use, ret } }, 0, none, none);
    // The use comes first in the file, and the definition first in the way.
    try expectBlocks(&.{ &.{jump(2)}, &.{ use, ret }, &.{ make, jump(1) } }, 0, none, none);

    // Phis: 0 -> 1, 2; 1 -> 2, so block 2 comes after the blocks 0 and 1.
    const edges = struct {
        fn edges(comptime a: u32, comptime x: Operand, comptime b: u32, comptime y: Operand) Op {
            return comptime .{ .phi = .{ .name = .empty, .edges = &.{
                .{ .block = @fromBackingInt(a), .value = x },
                .{ .block = @fromBackingInt(b), .value = y },
            } } };
        }
    }.edges;
    const cases = comptime [_]struct { TypeIndex, Op, []const u8 }{
        .{ .int, edges(0, v(.int), 1, local(first)), none },
        .{ .int, edges(1, v(.int), 0, v(.int)), "a phi has one value for each block before it, sorted" },
        .{ .int, edges(0, v(.int), 2, v(.int)), "a phi has one value for each block before it, sorted" },
        .{ .int, .{ .phi = .{ .name = .empty, .edges = &.{} } }, "a phi has one value for each block before it, sorted" },
        .{ .int, edges(0, local(first), 1, v(.int)), missing },
        .{ .int, edges(0, v(.string), 1, v(.int)), "an operand has type 17 instead of 2" },
        .{ .int, edges(0, .none, 1, v(.int)), "an operand is missing" },
    };
    for (cases) |case| {
        const blocks: []const []const Instruction = &.{ &.{branch(1, 2)}, &.{ make, jump(2) }, &.{ give(case[0], case[1]), ret } };
        try expectBlocks(blocks, 0, if (case[2].len > 0) ", block 2, instruction 0" else "", case[2]);
    }
    // A loop, whose phi uses itself and a value that comes later.
    const loop = comptime edges(0, v(.int), 1, local(first + 1));
    try expectBlocks(&.{ jump1, &.{ give(.int, loop), give(.int, .{ .neg = local(first) }), branch(1, 2) }, &.{ret} }, 0, none, none);
    try expectBlocks(&.{ jump1, &.{ make, give(.int, loop), branch(1, 2) }, &.{ret} }, 0, ", block 1, instruction 1", "a phi after another instruction");
}

test "the rules of deferred calls" {
    const place = ", block 1, instruction 0";
    const run: Instruction = .{ .op = .rundefers };
    const later: Instruction = .{ .op = .{ .@"defer" = .{ .call = .{ .callee = .{ .value = v(T.func) }, .args = &.{} }, .stack = .none } } };
    const variable = give(T.ptr_int, .{ .local = .empty });
    const load = give(.int, .{ .load = local(first) });

    try expectBlocks(&.{ &.{ variable, later, run, ret }, &.{ load, ret } }, 1, "", "");
    try expectBlocks(&.{&.{ later, run, ret }}, 0, "", "a function has a recover block exactly if it has defers");
    try expectBlocks(&.{ &.{ret}, &.{ret} }, 1, "", "a function has a recover block exactly if it has defers");
    try expectBlocks(&.{ &.{ later, run, ret }, &.{ variable, ret } }, 1, place, "the recover block only loads and returns");

    const no_run = "a way to the return has no rundefers";
    try expectBlocks(&.{ &.{ later, ret }, &.{ret} }, 1, ", block 0, instruction 1", no_run);
    try expectBlocks(&.{ &.{ later, branch(2, 3) }, &.{ret}, &.{ run, jump(4) }, &.{jump(4)}, &.{ret} }, 1, ", block 4, instruction 0", no_run);
    try expectBlocks(&.{ &.{ later, branch(2, 3) }, &.{ret}, &.{ run, jump(4) }, &.{ run, jump(4) }, &.{ret} }, 1, "", "");

    // The recover block has what exists before the first trap.
    const missing = "t37 does not exist here";
    const store: Instruction = .{ .op = .{ .store = .{ .address = local(first), .value = v(.int) } } };
    const trap: Instruction = .{ .op = .{ .store = .{ .address = v(T.ptr_int), .value = v(.int) } } };
    try expectBlocks(&.{ &.{ variable, store, variable, later, run, ret }, &.{ give(.int, .{ .load = local(first + 1) }), ret } }, 1, "", "");
    try expectBlocks(&.{ &.{ trap, variable, later, run, ret }, &.{ load, ret } }, 1, place, missing);
    try expectBlocks(&.{ &.{ later, variable, run, ret }, &.{ load, ret } }, 1, place, missing);

    // A defer stack, from the function itself.
    const stack = call(T.stack, .deferstack, &.{});
    const push = struct {
        fn push(on: Operand) Instruction {
            return .{ .op = .{ .@"defer" = .{ .call = .{ .callee = .{ .builtin = .println }, .args = &.{} }, .stack = on } } };
        }
    }.push;
    const keep = give(T.ptr_stack, .{ .new = .empty });
    const save: Instruction = .{ .op = .{ .store = .{ .address = local(first + 1), .value = local(first) } } };
    try expectBlocks(&.{ &.{ stack, keep, save, push(local(first)), run, ret }, &.{ret} }, 1, "", "");
    try expectBlocks(&.{&.{ stack, ret }}, 0, "", "a function has a recover block exactly if it has defers");
    try expectBlocks(&.{&.{ push(v(.int)), ret }}, 0, ", block 0, instruction 0", "type 2 is not a defer stack");
    try expectBlocks(&.{ &.{ call(.int, .deferstack, &.{}), run, ret }, &.{ret} }, 1, ", block 0, instruction 0", "the result is not a defer stack");
}

test "the rules of memory and arithmetic" {
    try accept(give(T.ptr_int, .{ .new = .empty }));
    try reject(give(.int, .{ .new = .empty }), "the result is not a pointer");
    try reject(give(.int, .{ .local = .empty }), "the result is not a pointer");
    try accept(give(.int, .{ .load = .init(.global, 0) }));
    try reject(give(.int, .{ .load = .none }), "an operand is missing");
    try reject(give(.int, .{ .load = v(.int) }), "type 2 is not a pointer");
    try reject(give(.uint, .{ .load = v(T.ptr_int) }), "the result has type 7 instead of 2");
    try accept(.{ .op = .{ .store = .{ .address = v(T.ptr_int), .value = const_int } } });
    try reject(.{ .op = .{ .store = .{ .address = v(T.ptr_int), .value = const_string } } }, "an operand has type 17 instead of 2");
    try reject(.{ .op = .{ .store = .{ .address = v(T.any), .value = const_int } } }, "type 31 is not a pointer");

    const Case = struct { TypeIndex, TypeIndex, TypeIndex, ?[]const u8 };
    inline for (.{ .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot, .shl, .shr }) |op| {
        const name = @tagName(op);
        const shift = op == .shl or op == .shr;
        const real = op == .add or op == .sub or op == .mul or op == .quo;
        const not_integer = if (shift) "type 14 is not an integer" else "type 14 has no " ++ name;
        const cases = [_]Case{
            .{ .int8, .int8, .int8, null },
            .{ .int, .int8, .int, if (shift) null else "an operand has type 3 instead of 2" },
            .{ .int8, .int, .int, "an operand has type 3 instead of 2" },
            .{ .float64, if (shift) .int else .float64, .float64, if (real) null else not_integer },
            .{ .complex64, if (shift) .int else .complex64, .complex64, if (real) null else if (shift) "type 15 is not an integer" else "type 15 has no " ++ name },
            .{ .string, if (shift) .int else .string, .string, if (op == .add) null else if (shift) "type 17 is not an integer" else "type 17 has no " ++ name },
            .{ .bool, if (shift) .int else .bool, .bool, if (shift) "type 1 is not an integer" else "type 1 has no " ++ name },
            .{ .int, .float64, .int, if (shift) not_integer else "an operand has type 14 instead of 2" },
        };
        for (cases) |case| {
            const in = give(case[2], @unionInit(Op, name, .{ .x = v(case[0]), .y = v(case[1]) }));
            if (case[3]) |text| try reject(in, text) else try accept(in);
        }
    }

    const eql = struct {
        fn eql(x: Operand, y: Operand) Instruction {
            return give(.bool, .{ .eql = .{ .x = x, .y = y } });
        }
    }.eql;
    for ([_]TypeIndex{ .bool, .complex64, .string, T.ptr_int, T.chan, T.record, T.any, T.array_int, T.named }) |t| {
        try accept(eql(v(t), v(t)));
        try accept(give(.bool, .{ .neq = .{ .x = v(t), .y = v(t) } }));
    }
    try accept(eql(v(T.slice_int), const_slice));
    try accept(eql(const_slice, v(T.slice_int)));
    try accept(eql(v(T.chan), v(T.recv_chan)));
    try accept(eql(v(T.recv_chan), v(T.chan)));
    try reject(eql(v(T.slice_int), v(T.slice_int)), "values of type 20 cannot be compared");
    try reject(eql(v(T.slices), v(T.slices)), "values of type 35 cannot be compared");
    try reject(eql(v(T.func), v(T.func)), "values of type 29 cannot be compared");
    try reject(eql(v(.int), v(.int8)), "type 2 cannot be compared with type 3");
    try reject(give(.int, .{ .neq = .{ .x = v(.int), .y = v(.int) } }), "the result is not a boolean");

    inline for (.{ .lss, .leq, .gtr, .geq }) |op| {
        const compare = struct {
            fn compare(t: TypeIndex, x: Operand, y: Operand) Instruction {
                return give(t, @unionInit(Op, @tagName(op), .{ .x = x, .y = y }));
            }
        }.compare;
        for ([_]TypeIndex{ .int8, .uint, .float32, .string }) |t| try accept(compare(.bool, v(t), v(t)));
        try reject(compare(.bool, v(.complex64), v(.complex64)), "type 15 has no order");
        try reject(compare(.bool, v(.int), v(.int8)), "an operand has type 3 instead of 2");
        try reject(compare(.int, v(.int), v(.int)), "the result is not a boolean");
    }

    try accept(give(.bool, .{ .not = v(.bool) }));
    try reject(give(.int, .{ .not = v(.int) }), "type 2 has no not");
    try accept(give(.complex64, .{ .neg = v(.complex64) }));
    try reject(give(.string, .{ .neg = v(.string) }), "type 17 has no neg");
    try accept(give(.uint, .{ .com = v(.uint) }));
    try reject(give(.float32, .{ .com = v(.float32) }), "type 13 has no com");
    try reject(give(.int, .{ .neg = v(.uint) }), "an operand has type 7 instead of 2");
}

test "the rules of conversions" {
    const change = struct {
        fn change(from: TypeIndex, to: TypeIndex) Instruction {
            return give(to, .{ .changetype = v(from) });
        }
    }.change;
    try accept(change(T.named, T.record));
    try accept(change(T.record, T.named));
    try accept(change(T.chan, T.recv_chan));
    try reject(change(T.recv_chan, T.chan), "type 24 is not another name for type 25");
    try reject(change(T.recv_chan, T.send_chan), "type 26 is not another name for type 25");
    try reject(change(T.record, T.slices), "type 35 is not another name for type 27");
    try reject(change(.int, .int64), "type 6 is not another name for type 2");
    {
        // The same struct with a tag, and pointers to both.
        var f: Fixture = try .init();
        defer f.deinit();
        var field = f.types[@backingInt(T.record)].@"struct"[0];
        field.tag = str("M");
        f.types[@backingInt(T.next_text)] = .{ .@"struct" = &.{field} };
        f.types[@backingInt(T.selected)] = .{ .pointer = T.next_text };
        f.functions[0].blocks = &.{&.{ change(T.record, T.next_text), change(T.named, T.next_text), change(T.ptr_record, T.selected), ret }};
        try f.expect(null);
    }

    const convert = struct {
        fn convert(from: TypeIndex, to: TypeIndex) Instruction {
            return give(to, .{ .convert = v(from) });
        }
    }.convert;
    for ([_][2]TypeIndex{
        .{ .int, .float32 },             .{ .float64, .uint8 },           .{ .complex64, .complex128 },
        .{ .int32, .string },            .{ T.bytes, .string },           .{ .string, T.bytes },
        .{ T.ptr_int, .unsafe_pointer }, .{ .unsafe_pointer, T.ptr_int }, .{ .uintptr, .unsafe_pointer },
        .{ .unsafe_pointer, .uintptr },
    }) |pair| try accept(convert(pair[0], pair[1]));
    for ([_][2]TypeIndex{
        .{ .int, .complex64 },      .{ .complex64, .float32 },  .{ .float64, .string },
        .{ T.slice_int, .string },  .{ .string, T.slice_int },  .{ .bool, .int },
        .{ .int, .unsafe_pointer }, .{ .unsafe_pointer, .int }, .{ T.ptr_int, T.ptr_uint8 },
        .{ T.ptr_int, .uintptr },   .{ T.any, .int },
    }) |pair| {
        var buffer: [100]u8 = undefined;
        try reject(convert(pair[0], pair[1]), try std.fmt.bufPrint(&buffer, "there is no conversion from type {d} to type {d}", .{ pair[0], pair[1] }));
    }

    try accept(give(T.any, .{ .changeinterface = v(T.iface) }));
    try reject(give(T.iface, .{ .changeinterface = v(T.any) }), "the operand has no method A");
    try reject(give(T.any, .{ .changeinterface = v(.int) }), "one type is not an interface");
    try reject(give(.int, .{ .changeinterface = v(T.any) }), "one type is not an interface");
    {
        // From {A, M} to {M}, and to an M of another type.
        var f: Fixture = try .init();
        defer f.deinit();
        f.functions[0].blocks = &.{&.{ give(T.with_iface, .{ .changeinterface = v(T.iface) }), ret }};
        try f.expect(null);
        f.types[@backingInt(T.with_iface)] = .{ .interface = &.{.{ .name = str("M"), .package = .none, .type = T.func }} };
        try f.expect("function 0 (ex.F), block 0, instruction 0: the operand has no method M");
    }

    const array = "this is not a slice and a pointer to an array of the same elements";
    try accept(give(T.ptr_array, .{ .slicetoarray = v(T.slice_int) }));
    try reject(give(T.ptr_array, .{ .slicetoarray = v(T.bytes) }), array);
    try reject(give(T.ptr_array, .{ .slicetoarray = v(T.array_int) }), array);
    try reject(give(T.ptr_int, .{ .slicetoarray = v(T.slice_int) }), array);
    try reject(give(T.array_int, .{ .slicetoarray = v(T.slice_int) }), array);

    try accept(give(T.any, .{ .makeinterface = v(.int) }));
    try reject(give(T.any, .{ .makeinterface = v(T.any) }), "the operand is an interface already");
    try reject(give(.int, .{ .makeinterface = v(.int) }), "the result is not an interface");
    try expectBlocks(&.{&.{
        give(T.int_bool, .{ .typeassertok = .{ .x = v(T.any), .type = .int } }),
        give(T.any, .{ .makeinterface = local(first) }),
        ret,
    }}, 0, ", block 0, instruction 1", "only local values have type 43");

    try accept(give(.int, .{ .typeassert = .{ .x = v(T.any), .type = .int } }));
    try accept(give(T.int_bool, .{ .typeassertok = .{ .x = v(T.any), .type = .int } }));
    try reject(give(.int, .{ .typeassert = .{ .x = v(.int), .type = .int } }), "the operand is not an interface");
    try reject(give(.int, .{ .typeassert = .{ .x = v(T.any), .type = .none } }), "a type is missing");
    try reject(give(.int, .{ .typeassert = .{ .x = v(T.any), .type = .bool } }), "the result has type 2 instead of 1");
    try reject(give(T.pair, .{ .typeassertok = .{ .x = v(T.any), .type = .int } }), "the result is not the right tuple");
    try reject(give(.int, .{ .typeassertok = .{ .x = v(T.any), .type = .int } }), "the result is not the right tuple");
}

test "the rules of composite values" {
    try accept(give(T.func, .{ .makeclosure = .{ .function = f_closure, .free = &.{v(.int)} } }));
    try reject(give(T.func, .{ .makeclosure = .{ .function = f_closure, .free = &.{v(.uint)} } }), "an operand has type 7 instead of 2");
    try reject(give(T.func_int, .{ .makeclosure = .{ .function = f_closure, .free = &.{v(.int)} } }), "the result has type 30 instead of 29");
    try reject(give(T.any, .{ .makeinterface = f_closure }), "only makeclosure takes a function with free variables");

    try accept(give(T.slice_int, .{ .makeslice = .{ .len = v(.uint8), .cap = v(.int) } }));
    try reject(give(T.map, .{ .makeslice = .{ .len = v(.int), .cap = v(.int) } }), "the result is not a slice");
    try reject(give(T.slice_int, .{ .makeslice = .{ .len = v(.float32), .cap = v(.int) } }), "type 13 is not an integer");
    try reject(give(T.slice_int, .{ .makeslice = .{ .len = v(.int), .cap = .none } }), "an operand is missing");
    try accept(give(T.map, .{ .makemap = .none }));
    try accept(give(T.map, .{ .makemap = v(.int) }));
    try reject(give(T.map, .{ .makemap = v(.string) }), "type 17 is not an integer");
    try reject(give(T.chan, .{ .makemap = .none }), "the result is not a map");
    try accept(give(T.chan, .{ .makechan = v(.int) }));
    try reject(give(T.chan, .{ .makechan = .none }), "an operand is missing");
    try reject(give(T.map, .{ .makechan = v(.int) }), "the result is not a channel");

    const variable = struct {
        fn variable(x: Operand, name: gsir.String, files: [3]u32) gsir.Op.Variable {
            var places: [3]gsir.Position = undefined;
            for (&places, files) |*place, file| place.* = if (file == 0) .{} else .{ .file = @fromBackingInt(file), .line = 1, .column = 1 };
            return .{ .value = x, .name = name, .pos = places[0], .from = places[1], .to = places[2] };
        }
    }.variable;
    try accept(.{ .op = .{ .debugref = variable(v(.int), str("A"), .{ 1, 0, 0 }) } });
    try accept(.{ .op = .{ .debugaddr = variable(v(T.ptr_int), str("A"), .{ 1, 1, 1 }) } });
    try reject(.{ .op = .{ .debugref = variable(.none, str("A"), .{ 1, 0, 0 }) } }, "an operand is missing");
    try reject(.{ .op = .{ .debugaddr = variable(v(.int), str("A"), .{ 1, 0, 0 }) } }, "type 2 is not a pointer");
    try reject(.{ .op = .{ .debugref = variable(v(.int), .empty, .{ 1, 0, 0 }) } }, "a variable has no name or no position");
    try reject(.{ .op = .{ .debugref = variable(v(.int), str("A"), .{ 0, 0, 0 }) } }, "a variable has no name or no position");
    try reject(.{ .op = .{ .debugref = variable(v(.int), str("A"), .{ 1, 1, 0 }) } }, "the scope of a variable is in another file");
    try reject(.{ .op = .{ .debugref = variable(v(.int), str("A"), .{ 1, 2, 1 }) } }, "the scope of a variable is in another file");

    const slice = struct {
        fn slice(t: TypeIndex, x: TypeIndex, low: Operand, high: Operand, max: Operand) Instruction {
            return give(t, .{ .slice = .{ .x = v(x), .low = low, .high = high, .max = max } });
        }
    }.slice;
    try accept(slice(T.slice_int, T.slice_int, v(.int), v(.uint8), v(.int)));
    try accept(slice(T.slice_int, T.ptr_array, .none, .none, .none));
    try accept(slice(.string, .string, v(.int), .none, .none));
    try reject(slice(T.bytes, T.slice_int, .none, .none, .none), "the result has type 34 instead of 20");
    try reject(slice(T.bytes, .string, .none, .none, .none), "the result has type 34 instead of 17");
    try reject(slice(.string, .string, .none, .none, v(.int)), "a string has no capacity");
    try reject(slice(T.slice_int, T.array_int, .none, .none, .none), "type 21 has no slices");
    const address = "this is not an array's address and a slice of the same elements";
    try reject(slice(T.slice_int, T.ptr_int, .none, .none, .none), address);
    try reject(slice(T.bytes, T.ptr_array, .none, .none, .none), address);
    try reject(slice(T.array_int, T.ptr_array, .none, .none, .none), address);
    try reject(slice(T.slice_int, T.slice_int, v(.bool), .none, .none), "type 1 is not an integer");
    try reject(slice(T.slice_int, T.slice_int, .none, v(.bool), .none), "type 1 is not an integer");
    try reject(slice(T.slice_int, T.slice_int, .none, .none, v(.bool)), "type 1 is not an integer");

    try accept(give(T.ptr_int, .{ .fieldaddr = .{ .x = v(T.ptr_record), .index = 0 } }));
    try reject(give(T.ptr_int, .{ .fieldaddr = .{ .x = v(T.record), .index = 0 } }), "type 27 is not a pointer");
    try reject(give(T.ptr_int, .{ .fieldaddr = .{ .x = v(T.ptr_int), .index = 0 } }), "type 2 is not a struct");
    try reject(give(T.ptr_int, .{ .fieldaddr = .{ .x = v(T.ptr_record), .index = 1 } }), "there is no field 1");
    try reject(give(T.ptr_uint8, .{ .fieldaddr = .{ .x = v(T.ptr_record), .index = 0 } }), "the result is not a pointer to type 2");
    try accept(give(.int, .{ .field = .{ .x = v(T.named), .index = 0 } }));
    try reject(give(.int, .{ .field = .{ .x = v(T.named), .index = 1 } }), "there is no field 1");
    try reject(give(.uint, .{ .field = .{ .x = v(T.named), .index = 0 } }), "the result has type 7 instead of 2");

    try accept(give(T.ptr_int, .{ .indexaddr = .{ .x = v(T.slice_int), .index = v(.uint8) } }));
    try accept(give(T.ptr_int, .{ .indexaddr = .{ .x = v(T.ptr_array), .index = v(.int) } }));
    try reject(give(T.ptr_int, .{ .indexaddr = .{ .x = v(T.array_int), .index = v(.int) } }), "type 21 has no elements with an address");
    try reject(give(T.ptr_int, .{ .indexaddr = .{ .x = v(T.ptr_int), .index = v(.int) } }), "type 19 has no elements with an address");
    try reject(give(T.ptr_uint8, .{ .indexaddr = .{ .x = v(T.slice_int), .index = v(.int) } }), "the result is not a pointer to type 2");
    try reject(give(T.ptr_int, .{ .indexaddr = .{ .x = v(T.slice_int), .index = v(.string) } }), "type 17 is not an integer");
    try accept(give(.int, .{ .index = .{ .x = v(T.array_int), .index = v(.int) } }));
    try accept(give(.uint8, .{ .index = .{ .x = v(.string), .index = v(.int) } }));
    try reject(give(.int32, .{ .index = .{ .x = v(.string), .index = v(.int) } }), "the result has type 5 instead of 8");
    try reject(give(.int, .{ .index = .{ .x = v(T.slice_int), .index = v(.int) } }), "type 20 is neither an array nor a string");
    try reject(give(.int, .{ .index = .{ .x = v(T.array_int), .index = v(.float32) } }), "type 13 is not an integer");

    const two = give(T.int_bool, .{ .typeassertok = .{ .x = v(T.any), .type = .int } });
    const place = ", block 0, instruction 1";
    try expectBlocks(&.{&.{ two, give(.bool, .{ .extract = .{ .x = local(first), .index = 1 } }), ret }}, 0, "", "");
    try expectBlocks(&.{&.{ two, give(.int, .{ .extract = .{ .x = local(first), .index = 1 } }), ret }}, 0, place, "the result has type 2 instead of 1");
    try expectBlocks(&.{&.{ two, give(.int, .{ .extract = .{ .x = local(first), .index = 2 } }), ret }}, 0, place, "there is no part 2");
    try reject(give(.int, .{ .extract = .{ .x = v(T.record), .index = 0 } }), "type 27 is not a tuple");
}

test "the rules of maps and channels" {
    try accept(give(.int, .{ .lookup = .{ .x = v(T.map), .index = const_string } }));
    try accept(give(T.int_bool, .{ .lookupok = .{ .x = v(T.map), .index = const_string } }));
    try reject(give(.int, .{ .lookup = .{ .x = v(T.map), .index = const_int } }), "an operand has type 2 instead of 17");
    try reject(give(.string, .{ .lookup = .{ .x = v(T.map), .index = const_string } }), "the result has type 17 instead of 2");
    try reject(give(T.pair, .{ .lookupok = .{ .x = v(T.map), .index = const_string } }), "the result is not the right tuple");
    try reject(give(.int, .{ .lookup = .{ .x = v(T.slice_int), .index = const_int } }), "type 20 is not a map");
    try accept(.{ .op = .{ .mapupdate = .{ .map = v(T.map), .key = const_string, .value = const_int } } });
    try reject(.{ .op = .{ .mapupdate = .{ .map = v(T.map), .key = const_int, .value = const_int } } }, "an operand has type 2 instead of 17");
    try reject(.{ .op = .{ .mapupdate = .{ .map = v(T.map), .key = const_string, .value = const_string } } }, "an operand has type 17 instead of 2");

    const range = struct {
        fn range(x: TypeIndex) Instruction {
            return give(T.iterator, .{ .range = v(x) });
        }
    }.range;
    try reject(range(T.slice_int), "type 20 is neither a string nor a map");
    try reject(give(.int, .{ .range = v(.string) }), "the result is not an iterator");
    const place = ", block 0, instruction 1";
    try expectBlocks(&.{&.{ range(T.map), give(T.next, .{ .next = local(first) }), ret }}, 0, "", "");
    try expectBlocks(&.{&.{ range(.string), give(T.next_text, .{ .next = local(first) }), ret }}, 0, "", "");
    try expectBlocks(&.{&.{ range(.string), give(T.next, .{ .next = local(first) }), ret }}, 0, place, "the result is not the right tuple");
    try expectBlocks(&.{&.{ range(T.map), give(T.pair, .{ .next = local(first) }), ret }}, 0, place, "the result is not the right tuple");
    try expectBlocks(&.{&.{ range(T.map), give(.int, .{ .next = local(first) }), ret }}, 0, place, "the result is not the right tuple");
    try reject(give(T.next, .{ .next = v(T.map) }), "the operand is not the result of range");
    // The range comes later in the file, and its operand is wrong.
    const next = give(T.next, .{ .next = local(first + 1) });
    try expectBlocks(&.{ &.{jump(2)}, &.{ next, ret }, &.{ give(T.iterator, .{ .range = local(1000) }), jump(1) } }, 0, ", block 1, instruction 0", "the range is wrong");

    try accept(give(.int, .{ .recv = v(T.chan) }));
    try accept(give(.int, .{ .recv = v(T.recv_chan) }));
    try accept(give(T.int_bool, .{ .recvok = v(T.chan) }));
    try reject(give(.int, .{ .recv = v(T.send_chan) }), "type 26 is not a channel for this");
    try reject(give(.int, .{ .recv = v(.int) }), "type 2 is not a channel for this");
    try reject(give(.uint, .{ .recv = v(T.chan) }), "the result has type 7 instead of 2");
    try reject(give(T.pair, .{ .recvok = v(T.chan) }), "the result is not the right tuple");
    try accept(.{ .op = .{ .send = .{ .chan = v(T.send_chan), .value = const_int } } });
    try reject(.{ .op = .{ .send = .{ .chan = v(T.recv_chan), .value = const_int } } }, "type 25 is not a channel for this");
    try reject(.{ .op = .{ .send = .{ .chan = v(T.chan), .value = const_string } } }, "an operand has type 17 instead of 2");

    const recv: Op.Case = .{ .recv = v(T.chan) };
    const send: Op.Case = .{ .send = .{ .chan = v(T.chan), .value = const_int } };
    try accept(give(T.selected, .{ .select = &.{ send, recv } }));
    try accept(give(T.int_bool, .{ .trysel = &.{send} }));
    try reject(give(T.selected, .{ .trysel = &.{ recv, recv } }), "the result is not the right tuple");
    try reject(give(T.selected, .{ .select = &.{.{ .recv = v(T.send_chan) }} }), "type 26 is not a channel for this");
    try reject(give(T.int_bool, .{ .select = &.{.{ .send = .{ .chan = v(T.recv_chan), .value = const_int } }} }), "type 25 is not a channel for this");
    try reject(give(T.int_bool, .{ .select = &.{.{ .send = .{ .chan = v(T.chan), .value = const_string } }} }), "an operand has type 17 instead of 2");
}

test "the rules of calls" {
    const value = struct {
        fn value(f: Operand, args: []const Operand) Op.Call {
            return .{ .callee = .{ .value = f }, .args = args };
        }
    }.value;
    const invoke = struct {
        fn invoke(t: TypeIndex, method: u32, args: []const Operand) Op.Call {
            return .{ .callee = .{ .invoke = .{ .value = v(t), .method = method } }, .args = args };
        }
    }.invoke;
    try accept(give(.int, .{ .call = value(f_other, &.{v(.int)}) }));
    try accept(give(.none, .{ .call = value(v(T.func), &.{}) }));
    try accept(give(T.pair, .{ .call = value(.init(.function, 5), &.{}) }));
    try accept(give(.int, .{ .call = invoke(T.iface, 1, &.{v(.int)}) }));
    try reject(give(.uint, .{ .call = value(f_other, &.{v(.int)}) }), "the result has type 7 instead of 2");
    try reject(give(.none, .{ .call = value(f_other, &.{v(.int)}) }), "the result has type 0 instead of 2");
    try reject(give(.int, .{ .call = value(v(T.func), &.{}) }), "the result has type 2 instead of 0");
    try reject(give(T.int_bool, .{ .call = value(.init(.function, 5), &.{}) }), "the result is not the right tuple");
    try reject(give(.int, .{ .call = value(f_other, &.{}) }), "0 arguments for 1 parameters");
    try reject(give(.int, .{ .call = value(f_other, &.{v(.string)}) }), "an operand has type 17 instead of 2");
    try reject(give(.none, .{ .call = value(v(.int), &.{}) }), "type 2 is not a function");
    try reject(give(.none, .{ .call = value(f_closure, &.{}) }), "only makeclosure takes a function with free variables");
    try reject(give(.none, .{ .call = invoke(T.iface, 2, &.{}) }), "there is no method 2");
    try reject(give(.none, .{ .call = invoke(T.record, 0, &.{}) }), "type 27 is not an interface");
    try reject(give(.none, .{ .call = invoke(T.iface, 0, &.{v(.int)}) }), "1 arguments for 0 parameters");
    try accept(.{ .op = .{ .go = value(f_other, &.{v(.int)}) } });
    try accept(.{ .op = .{ .go = .{ .callee = .{ .builtin = .panic }, .args = &.{v(T.any)} } } });
    try reject(.{ .op = .{ .go = value(f_other, &.{}) } }, "0 arguments for 1 parameters");

    const place = ", block 0, instruction 0";
    try expectBlocks(&.{&.{.{ .op = .{ .panic = v(T.any) } }}}, 0, "", "");
    try expectBlocks(&.{&.{.{ .op = .{ .panic = v(T.iface) } }}}, 0, place, "a panic needs an interface without methods");
    try expectBlocks(&.{&.{.{ .op = .{ .panic = v(.int) } }}}, 0, place, "a panic needs an interface without methods");
    try expectBlocks(&.{&.{.{ .op = .{ .panicrange = v(.int) } }}}, 0, "", "");
    try expectBlocks(&.{&.{.{ .op = .{ .panicrange = v(.string) } }}}, 0, place, "an operand has type 17 instead of 2");
    const wrong: Instruction = .{ .op = .{ .@"if" = .{ .cond = v(.int), .then = @fromBackingInt(1), .@"else" = @fromBackingInt(2) } } };
    try expectBlocks(&.{ &.{wrong}, &.{ret}, &.{ret} }, 0, place, "type 2 is not a boolean");
    {
        var f: Fixture = try .init();
        defer f.deinit();
        f.functions[2].kind = .shared;
        f.functions[2].blocks = &.{&.{.{ .op = .{ .@"return" = &.{const_int} } }}};
        try f.expect(null);
        f.functions[2].blocks = &.{&.{.{ .op = .{ .@"return" = &.{const_string} } }}};
        try f.expect("function 2 (other.F), block 0, instruction 0: an operand has type 17 instead of 2");
    }
}

test "the rules of builtins" {
    const Case = struct { TypeIndex, gsir.Builtin, []const Operand };
    const x = v(T.slice_int);
    var buffer: [64]u8 = undefined;
    for ([_]Case{
        .{ T.slice_int, .append, &.{ x, x } },
        .{ T.bytes, .append, &.{ v(T.bytes), v(.string) } },
        .{ .int, .copy, &.{ v(T.bytes), v(.string) } },
        .{ .int, .cap, &.{x} },
        .{ .int, .cap, &.{v(T.chan)} },
        .{ .int, .len, &.{x} },
        .{ .int, .len, &.{v(.string)} },
        .{ .int, .len, &.{v(T.map)} },
        .{ .int, .len, &.{v(T.chan)} },
        .{ .none, .clear, &.{x} },
        .{ .none, .clear, &.{v(T.map)} },
        .{ .none, .close, &.{v(T.send_chan)} },
        .{ .none, .delete, &.{ v(T.map), v(.string) } },
        .{ .complex64, .complex, &.{ v(.float32), v(.float32) } },
        .{ .complex128, .complex, &.{ v(.float64), v(.float64) } },
        .{ .float32, .real, &.{v(.complex64)} },
        .{ .float64, .imag, &.{v(.complex128)} },
        .{ .int, .max, &.{v(.int)} },
        .{ .string, .min, &.{ v(.string), v(.string), v(.string) } },
        .{ .none, .print, &.{} },
        .{ .none, .println, &.{ v(.int), v(.string) } },
        .{ T.any, .recover, &.{} },
        .{ .unsafe_pointer, .add, &.{ v(.unsafe_pointer), v(.uint8) } },
        .{ T.slice_int, .slicefrom, &.{ v(T.ptr_int), v(.int) } },
        .{ T.ptr_int, .slicedata, &.{x} },
        .{ .string, .stringfrom, &.{ v(T.ptr_uint8), v(.int) } },
        .{ T.ptr_uint8, .stringdata, &.{v(.string)} },
    }) |case| {
        try accept(call(case[0], case[1], case[2]));
        const later: Instruction = .{ .op = .{ .go = .{ .callee = .{ .builtin = case[1] }, .args = case[2] } } };
        switch (case[1]) {
            .clear, .close, .copy, .delete, .print, .println, .recover => try accept(later),
            else => |builtin| try reject(later, try std.fmt.bufPrint(&buffer, "{t} can only be called", .{builtin})),
        }
    }

    // The backend makes a text of its operands.
    const receiver = give(T.ptr_named, .{ .new = .empty });
    for ([_]struct { []const Operand, []const u8 }{
        .{ &.{ local(first), const_string, const_string }, "" },
        .{ &.{ local(first), v(.string), const_string }, "wrong arguments for wrapnilchk" },
        .{ &.{ local(first), const_string, v(.string) }, "wrong arguments for wrapnilchk" },
    }) |case| {
        const place = if (case[1].len > 0) ", block 0, instruction 1" else "";
        try expectBlocks(&.{&.{ receiver, call(T.ptr_named, .wrapnilchk, case[0]), ret }}, 0, place, case[1]);
    }

    const Wrong = struct { TypeIndex, gsir.Builtin, []const Operand, []const u8 };
    for ([_]Wrong{
        .{ T.slice_int, .append, &.{x}, "wrong number of arguments for append" },
        .{ .int, .len, &.{ x, x }, "wrong number of arguments for len" },
        .{ .int, .max, &.{}, "wrong number of arguments for max" },
        .{ T.slice_int, .append, &.{ x, v(T.bytes) }, "wrong arguments for append" },
        .{ T.slice_int, .append, &.{ x, v(.string) }, "wrong arguments for append" },
        .{ .string, .append, &.{ v(.string), v(.string) }, "wrong arguments for append" },
        .{ T.bytes, .append, &.{ x, x }, "the result has type 34 instead of 20" },
        .{ .int, .copy, &.{ x, v(.string) }, "wrong arguments for copy" },
        .{ .int, .cap, &.{v(T.map)}, "wrong arguments for cap" },
        .{ .int, .len, &.{v(T.array_int)}, "wrong arguments for len" },
        .{ .uint, .len, &.{x}, "the result has type 7 instead of 2" },
        .{ .none, .clear, &.{v(T.chan)}, "wrong arguments for clear" },
        .{ .none, .close, &.{v(T.recv_chan)}, "wrong arguments for close" },
        .{ .none, .delete, &.{ v(T.map), v(.int) }, "an operand has type 2 instead of 17" },
        .{ .none, .delete, &.{ x, v(.int) }, "wrong arguments for delete" },
        .{ .complex64, .complex, &.{ v(.float32), v(.float64) }, "an operand has type 14 instead of 13" },
        .{ .complex64, .complex, &.{ v(.int), v(.int) }, "wrong arguments for complex" },
        .{ .complex64, .complex, &.{ v(.float64), v(.float64) }, "the result has type 15 instead of 16" },
        .{ .float32, .real, &.{v(.float32)}, "wrong arguments for real" },
        .{ .float64, .imag, &.{v(.complex64)}, "the result has type 14 instead of 13" },
        .{ .int, .min, &.{ v(.int), v(.uint) }, "an operand has type 7 instead of 2" },
        .{ .complex64, .max, &.{v(.complex64)}, "wrong arguments for max" },
        .{ .none, .panic, &.{v(T.any)}, "panic is a terminator here" },
        .{ T.iface, .recover, &.{}, "the result is not the empty interface" },
        .{ .unsafe_pointer, .add, &.{ v(.uintptr), v(.int) }, "wrong arguments for add" },
        .{ .unsafe_pointer, .add, &.{ v(.unsafe_pointer), v(.string) }, "type 17 is not an integer" },
        .{ T.bytes, .slicefrom, &.{ v(T.ptr_int), v(.int) }, "wrong arguments for slicefrom" },
        .{ T.slice_int, .slicefrom, &.{ v(.unsafe_pointer), v(.int) }, "wrong arguments for slicefrom" },
        .{ T.slice_int, .slicefrom, &.{ v(T.ptr_int), v(.string) }, "type 17 is not an integer" },
        .{ T.ptr_uint8, .slicedata, &.{x}, "the result is not a pointer to type 2" },
        .{ T.ptr_int, .slicedata, &.{v(.string)}, "wrong arguments for slicedata" },
        .{ .string, .stringfrom, &.{ v(T.ptr_int), v(.int) }, "wrong arguments for stringfrom" },
        .{ .string, .stringfrom, &.{ v(T.ptr_uint8), v(.string) }, "type 17 is not an integer" },
        .{ T.ptr_int, .stringdata, &.{v(.string)}, "the result is not a pointer to type 8" },
        .{ T.ptr_uint8, .stringdata, &.{x}, "wrong arguments for stringdata" },
        .{ .int, .wrapnilchk, &.{ v(.int), v(.string), v(.string) }, "wrong arguments for wrapnilchk" },
        .{ T.ptr_int, .wrapnilchk, &.{ v(T.ptr_int), const_string, const_string }, "wrong arguments for wrapnilchk" },
        .{ T.ptr_int, .wrapnilchk, &.{ v(T.ptr_int), v(.int), v(.string) }, "an operand has type 2 instead of 17" },
    }) |case| try reject(call(case[0], case[1], case[2]), case[3]);

    try reject(.{ .op = .{ .go = .{ .callee = .{ .builtin = .wrapnilchk }, .args = &.{ v(T.ptr_int), v(.string), v(.string) } } } }, "wrapnilchk can only be called");
    try reject(.{ .op = .{ .go = .{ .callee = .{ .builtin = .deferstack }, .args = &.{} } } }, "deferstack can only be called");
    try reject(.{ .op = .{ .go = .{ .callee = .{ .builtin = .panic }, .args = &.{v(.int)} } } }, "a panic needs an interface without methods");
}
