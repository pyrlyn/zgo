const std = @import("std");
const gsir = @import("gsir.zig");
const Allocator = std.mem.Allocator;
const Error = gsir.Error;

/// Reads a file. All of the result is in `arena` or in `bytes`, and takes at
/// most a fixed multiple of the size of `bytes`.
pub fn decode(arena: Allocator, bytes: []const u8, problem: *gsir.Problem) Error!gsir.File {
    var d: Decoder = .{ .arena = arena, .bytes = bytes, .end = bytes.len, .problem = problem };
    try d.header();
    try d.section("target", Decoder.target);
    try d.section("strings", Decoder.strings);
    try d.section("files", Decoder.files);
    try d.section("packages", Decoder.packages);
    try d.section("types", Decoder.types);
    try d.section("constants", Decoder.constants);
    try d.section("globals", Decoder.globals);
    try d.section("functions", Decoder.functions);
    try d.section("method sets", Decoder.methodSets);
    if (d.pos != d.end) return d.fail(d.pos, "{d} bytes after the last section", .{d.end - d.pos});
    return d.file;
}

const Decoder = struct {
    arena: Allocator,
    bytes: []const u8,
    pos: usize = 0,
    /// Of what is being read.
    end: usize,
    problem: *gsir.Problem,
    file: gsir.File = .{},
    // The sizes of tables whose entries are still being read.
    type_count: usize = gsir.TypeIndex.first,
    function_count: usize = 0,
    block_count: usize = 0,
    /// Of the function whose body is being read.
    result_count: usize = 0,

    fn fail(d: *Decoder, offset: usize, comptime format: []const u8, args: anytype) Error {
        d.problem.* = .{ .offset = offset, .text = try std.fmt.allocPrint(d.arena, format, args) };
        return error.BadGsir;
    }

    fn header(d: *Decoder) Error!void {
        const magic = "GSIR";
        if (!std.mem.startsWith(u8, d.bytes, magic)) return d.fail(0, "not a GSIR file", .{});
        d.pos = magic.len;
        const version = try d.unsigned();
        if (version != gsir.version) {
            return d.fail(magic.len, "GSIR version {d}, but this zgo reads version {d}", .{ version, gsir.version });
        }
        const sum_size = 4;
        if (d.end - d.pos < sum_size) return d.truncated();
        d.end -= sum_size;
        const sum = std.mem.readInt(u32, d.bytes[d.end..][0..sum_size], .little);
        if (sum != std.hash.Crc32.hash(d.bytes[0..d.end])) return d.fail(d.end, "wrong checksum, the file is damaged", .{});
    }

    fn section(d: *Decoder, name: []const u8, read_: fn (*Decoder) Error!void) Error!void {
        const outer = try d.enter();
        try read_(d);
        try d.leave(outer, name);
    }

    /// Reads a length, and makes that many bytes the only ones that can be
    /// read until `leave`.
    fn enter(d: *Decoder) Error!usize {
        const at = d.pos;
        const len = try d.unsigned();
        if (len > d.end - d.pos) return d.fail(at, "{d} bytes, but only {d} follow", .{ len, d.end - d.pos });
        const outer = d.end;
        d.end = d.pos + @as(usize, @intCast(len));
        return outer;
    }

    fn leave(d: *Decoder, outer: usize, name: []const u8) Error!void {
        if (d.pos != d.end) return d.fail(d.pos, "{d} bytes after the end of {s}", .{ d.end - d.pos, name });
        d.end = outer;
    }

    fn truncated(d: *Decoder) Error {
        return d.fail(d.end, "the data ends too early", .{});
    }

    fn byte(d: *Decoder) Error!u8 {
        if (d.pos == d.end) return d.truncated();
        defer d.pos += 1;
        return d.bytes[d.pos];
    }

    fn take(d: *Decoder, len: u64) Error![]const u8 {
        if (len > d.end - d.pos) return d.truncated();
        defer d.pos += @intCast(len);
        return d.bytes[d.pos..][0..@intCast(len)];
    }

    fn unsigned(d: *Decoder) Error!u64 {
        const at = d.pos;
        var value: u64 = 0;
        var shift: u32 = 0;
        while (true) : (shift += 7) {
            const b = try d.byte();
            if (shift == 63 and b > 1) return d.fail(at, "a number of more than 64 bits", .{});
            value |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) {
                if (b == 0 and shift > 0) return d.fail(at, "a number that is not in the shortest form", .{});
                return value;
            }
        }
    }

    fn signed(d: *Decoder) Error!i64 {
        const at = d.pos;
        var value: u64 = 0;
        var shift: u32 = 0;
        var previous: u8 = 0;
        while (true) : (shift += 7) {
            const b = try d.byte();
            if (shift == 63 and b != 0 and b != 0x7f) return d.fail(at, "a number of more than 64 bits", .{});
            value |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) {
                const sign: u8 = if (b & 0x40 != 0) 0x7f else 0;
                // The byte says no more than the sign of the one before it.
                if (shift > 0 and b == sign and (previous ^ sign) & 0x40 == 0) {
                    return d.fail(at, "a number that is not in the shortest form", .{});
                }
                if (sign != 0 and shift < 57) value |= @as(u64, std.math.maxInt(u64)) << @intCast(shift + 7);
                return @bitCast(value);
            }
            previous = b;
        }
    }

    /// Reads an index into something of `len` entries.
    fn index(d: *Decoder, len: usize, what: []const u8) Error!u32 {
        const at = d.pos;
        const value = try d.unsigned();
        if (value >= len) return d.fail(at, "{s} {d} of {d}", .{ what, value, len });
        return std.math.cast(u32, value) orelse d.fail(at, "{d} is too large", .{value});
    }

    /// Reads how many entries follow. Each takes a byte or more.
    fn count(d: *Decoder) Error!usize {
        const at = d.pos;
        const value = try d.unsigned();
        if (value > d.end - d.pos) return d.fail(at, "{d} entries in {d} bytes", .{ value, d.end - d.pos });
        return @intCast(value);
    }

    fn list(d: *Decoder, comptime T: type, len: usize) Error![]T {
        const result = try d.arena.alloc(T, len);
        for (result) |*entry| entry.* = try d.read(T);
        return result;
    }

    /// Reads a value as its type says. Tags and enums without a case below
    /// are one byte.
    fn read(d: *Decoder, comptime T: type) Error!T {
        switch (T) {
            void => return,
            bool => {
                const at = d.pos;
                const value = try d.byte();
                if (value > 1) return d.fail(at, "{d} is neither 0 nor 1", .{value});
                return value == 1;
            },
            u32 => return d.index(std.math.maxInt(u32), "number"),
            u64 => return d.unsigned(),
            gsir.String => return @fromBackingInt(try d.index(d.file.strings.len, "string")),
            gsir.PackageIndex => return @fromBackingInt(try d.index(d.file.packages.len, "package")),
            gsir.PackageRef => return @fromBackingInt(try d.index(d.file.packages.len + 1, "package")),
            gsir.FileRef => return @fromBackingInt(try d.index(d.file.files.len + 1, "file")),
            gsir.TypeIndex => return @fromBackingInt(try d.index(d.type_count, "type")),
            gsir.FunctionIndex => return @fromBackingInt(try d.index(d.function_count, "function")),
            gsir.FunctionRef => return @fromBackingInt(try d.index(d.function_count + 1, "function")),
            gsir.Block => return @fromBackingInt(try d.index(d.block_count, "block")),
            gsir.Operand => return d.operand(),
            gsir.Position => {
                const file = try d.read(gsir.FileRef);
                if (file == .none) return .{};
                const at = d.pos;
                const line = try d.read(u32);
                if (line == 0) return d.fail(at, "lines start at 1", .{});
                return .{ .file = file, .line = line, .column = try d.read(u32) };
            },
            gsir.Function.Flags => {
                const at = d.pos;
                const flags: gsir.Function.Flags = @bitCast(try d.byte());
                if (flags.unused != 0) return d.fail(at, "unknown flags", .{});
                return flags;
            },
            gsir.Instruction => {
                const code = try d.tag(gsir.Op.Code, "instruction");
                const pos = try d.read(gsir.Position);
                const result: gsir.TypeIndex = if (gsir.Op.hasResult(code)) try d.read(gsir.TypeIndex) else .none;
                return .{ .pos = pos, .type = result, .op = try d.payload(gsir.Op, code) };
            },
            gsir.Op.MakeClosure => {
                const at = d.pos;
                const function = try d.operand();
                if (function == .none or function.kind() != .function) return d.fail(at, "a closure needs a function", .{});
                const free = d.file.functions[function.index()].free.len;
                return .{ .function = function, .free = try d.list(gsir.Operand, try d.fits(free)) };
            },
            else => {},
        }
        switch (@typeInfo(T)) {
            .pointer => |pointer| return d.list(pointer.child, try d.count()),
            .@"enum" => return d.tag(T, "code"),
            .@"union" => |info| return d.payload(T, try d.tag(info.tag_type.?, "code")),
            .@"struct" => |info| {
                var result: T = undefined;
                inline for (info.field_names, info.field_types) |name, Field| {
                    @field(result, name) = try d.read(Field);
                }
                return result;
            },
            else => comptime unreachable,
        }
    }

    fn tag(d: *Decoder, comptime T: type, what: []const u8) Error!T {
        const at = d.pos;
        const value = try d.byte();
        return std.enums.fromInt(T, value) orelse d.fail(at, "unknown {s} {d}", .{ what, value });
    }

    fn payload(d: *Decoder, comptime T: type, code: std.meta.Tag(T)) Error!T {
        switch (code) {
            inline else => |c| {
                if (T == gsir.Op and c == .@"return") {
                    return .{ .@"return" = try d.list(gsir.Operand, try d.fits(d.result_count)) };
                }
                return @unionInit(T, @tagName(c), try d.read(@FieldType(T, @tagName(c))));
            },
        }
    }

    /// Checks a count that is not in front of its entries, before they get
    /// memory.
    fn fits(d: *Decoder, len: usize) Error!usize {
        return if (len > d.end - d.pos) d.truncated() else len;
    }

    fn operand(d: *Decoder) Error!gsir.Operand {
        const at = d.pos;
        const value = try d.unsigned();
        if (value == 0) return .none;
        const i = (value - 1) >> 2;
        const kind: gsir.Operand.Kind = @fromBackingInt(@intCast((value - 1) & 3));
        const len = switch (kind) {
            .local => gsir.Operand.max_index, // `verify` knows how many there are
            .constant => d.file.constants.len,
            .global => d.file.globals.len,
            .function => d.file.functions.len,
        };
        if (i >= len or i >= gsir.Operand.max_index) return d.fail(at, "{t} {d} of {d}", .{ kind, i, len });
        return .init(kind, @intCast(i));
    }

    /// Finds equal entries by their bytes: there is one way to write each.
    const Seen = struct {
        entries: std.StringHashMapUnmanaged(void) = .empty,

        fn add(seen: *Seen, d: *Decoder, start: usize, what: []const u8) Error!void {
            const entry = try seen.entries.getOrPut(d.arena, d.bytes[start..d.pos]);
            if (entry.found_existing) return d.fail(start, "the {s} is there twice", .{what});
        }
    };

    fn target(d: *Decoder) Error!void {
        d.file.goos = try d.take(try d.unsigned());
        d.file.goarch = try d.take(try d.unsigned());
    }

    fn strings(d: *Decoder) Error!void {
        const table = try d.arena.alloc([]const u8, try d.count());
        var seen: Seen = .{};
        for (table, 0..) |*entry, i| {
            const at = d.pos;
            entry.* = try d.take(try d.unsigned());
            if (i == 0 and entry.len != 0) return d.fail(at, "string 0 is not empty", .{});
            try seen.add(d, at, "string");
        }
        if (table.len == 0) return d.fail(d.pos, "there is no string 0", .{});
        d.file.strings = table;
    }

    fn files(d: *Decoder) Error!void {
        d.file.files = try d.read([]const gsir.String);
    }

    fn packages(d: *Decoder) Error!void {
        d.file.packages = try d.read([]const gsir.Package);
        if (d.file.packages.len == 0) return d.fail(d.pos, "there is no package 0", .{});
    }

    fn types(d: *Decoder) Error!void {
        const len = try d.count();
        d.type_count += len;
        const table = try d.arena.alloc(gsir.Type, d.type_count);
        @memset(table[0..gsir.TypeIndex.first], .predeclared);
        var seen: Seen = .{};
        for (table[gsir.TypeIndex.first..]) |*entry| {
            const at = d.pos;
            const kind = try d.tag(std.meta.Tag(gsir.Type), "type");
            if (kind == .predeclared) return d.fail(at, "unknown type 0", .{});
            if (kind == .named) {
                // The same name must not have two meanings.
                var named: gsir.Type.Named = undefined;
                named.package = try d.read(gsir.PackageRef);
                named.name = try d.read(gsir.String);
                named.local = try d.read(u32);
                named.args = try d.read([]const gsir.TypeIndex);
                try seen.add(d, at, "type");
                named.underlying = try d.read(gsir.TypeIndex);
                named.pos = try d.read(gsir.Position);
                entry.* = .{ .named = named };
            } else {
                entry.* = try d.payload(gsir.Type, kind);
                try seen.add(d, at, "type");
            }
        }
        d.file.types = table;
    }

    fn constants(d: *Decoder) Error!void {
        const table = try d.arena.alloc(gsir.Constant, try d.count());
        var seen: Seen = .{};
        for (table) |*entry| {
            const at = d.pos;
            const t = try d.read(gsir.TypeIndex);
            entry.* = .{ .type = t, .value = try d.constant(d.file.underlying(t)) };
            try seen.add(d, at, "constant");
        }
        d.file.constants = table;
    }

    fn constant(d: *Decoder, t: gsir.TypeIndex) Error!gsir.Constant.Value {
        return switch (t) {
            .bool => .{ .bool = try d.read(bool) },
            .string => .{ .string = try d.read(gsir.String) },
            .int, .int8, .int16, .int32, .int64 => .{ .int = try d.signed() },
            .uint, .uint8, .uint16, .uint32, .uint64, .uintptr, .unsafe_pointer => .{ .uint = try d.unsigned() },
            .float32 => .{ .float = try d.float(f32) },
            .float64 => .{ .float = try d.float(f64) },
            .complex64 => .{ .complex = .{ try d.float(f32), try d.float(f32) } },
            .complex128 => .{ .complex = .{ try d.float(f64), try d.float(f64) } },
            .none, _ => .zero,
        };
    }

    fn float(d: *Decoder, comptime T: type) Error!f64 {
        const Bits = @Int(.unsigned, @bitSizeOf(T));
        const bytes = try d.take(@sizeOf(T));
        return @as(T, @bitCast(std.mem.readInt(Bits, bytes[0..@sizeOf(T)], .little)));
    }

    fn globals(d: *Decoder) Error!void {
        d.file.globals = try d.read([]const gsir.Global);
    }

    fn functions(d: *Decoder) Error!void {
        const table = try d.arena.alloc(gsir.Function, try d.count());
        d.function_count = table.len;
        for (table) |*f| {
            f.* = .{
                .symbol = try d.read(gsir.String),
                .package = try d.read(gsir.PackageRef),
                .kind = try d.read(gsir.Function.Kind),
                .flags = try d.read(gsir.Function.Flags),
                .type = .none,
                .link_name = .empty,
                .pos = .{},
                .params = &.{},
                .free = &.{},
                .parent = .none,
            };
            const at = d.pos;
            f.type = try d.read(gsir.TypeIndex);
            if (d.file.typ(f.type).* != .func) return d.fail(at, "a function needs a function type", .{});
            f.link_name = try d.read(gsir.String);
            f.pos = try d.read(gsir.Position);
            f.params = try d.list(gsir.String, try d.fits(d.file.typ(f.type).func.params.len));
            f.free = try d.read([]const gsir.Function.Variable);
            f.parent = try d.read(gsir.FunctionRef);
        }
        d.file.functions = table;

        for (table) |*f| {
            if (!f.kind.hasBody()) continue;
            const outer = try d.enter();
            const at = d.pos;
            const recover = try d.unsigned();
            d.block_count = try d.count();
            if (recover >= d.block_count) return d.fail(at, "recover block {d} of {d}", .{ recover, d.block_count });
            f.recover = @fromBackingInt(@intCast(recover));
            d.result_count = d.file.typ(f.type).func.results.len;
            f.blocks = try d.list([]const gsir.Instruction, d.block_count);
            try d.leave(outer, "a function");
        }
    }

    fn methodSets(d: *Decoder) Error!void {
        d.file.method_sets = try d.read([]const gsir.MethodSet);
    }
};
