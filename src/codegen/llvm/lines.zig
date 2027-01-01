//! Reads from an object file of LLVM where the code of each function is, and
//! which discriminators it has in the line table, which is that of DWARF 4.

const std = @import("std");
const elf = std.elf;
const macho = std.macho;
const Allocator = std.mem.Allocator;

pub const Code = struct { size: u32, rows: []const Row };
/// From `offset` on, the code of a function has this discriminator.
pub const Row = struct { offset: u32, discriminator: u32 };

/// By symbol.
pub const Functions = std.StringHashMapUnmanaged(Code);
pub const Error = Allocator.Error || error{BadObject};

pub fn read(arena: Allocator, bytes: []const u8) Error!Functions {
    var object: Object = .{ .arena = arena, .bytes = bytes };
    try object.load();
    const symbols = object.symbols.items;
    const places = object.places.items;
    std.mem.sort(Symbol, symbols, {}, Symbol.lessThan);
    std.mem.sort(Place, places, {}, Place.lessThan);

    var result: Functions = .empty;
    var next: usize = 0;
    for (symbols, 0..) |symbol, i| {
        while (next < places.len and places[next].at < symbol.at) next += 1;
        const limit = if (i + 1 < symbols.len) symbols[i + 1].at else std.math.maxInt(u64);
        var rows: std.ArrayList(Row) = .empty;
        const end = while (next < places.len) : (next += 1) {
            const place = places[next];
            if (place.at >= limit) break limit;
            const offset = std.math.cast(u32, place.at - symbol.at) orelse return error.BadObject;
            const discriminator = place.discriminator orelse {
                // Also the end of the code before this function.
                if (offset == 0) continue;
                break place.at;
            };
            if (rows.getLastOrNull()) |last| {
                if (last.offset == offset) _ = rows.pop();
            }
            if (rows.getLastOrNull()) |last| {
                if (last.discriminator == discriminator) continue;
            }
            try rows.append(arena, .{ .offset = offset, .discriminator = discriminator });
        } else {
            if (rows.items.len > 0) return error.BadObject;
            // The last functions have no lines, as the compiler has made them.
            break;
        };
        // No trace has a function without lines. The next one can be in another section.
        if (rows.items.len == 0) continue;
        const size = std.math.cast(u32, end - symbol.at) orelse return error.BadObject;
        try result.put(arena, symbol.name, .{ .size = size, .rows = rows.items });
    }
    return result;
}

const Symbol = struct {
    name: []const u8,
    at: u64,

    fn lessThan(_: void, a: Symbol, b: Symbol) bool {
        return a.at < b.at;
    }
};

/// The start of a row of the line table.
const Place = struct {
    at: u64,
    /// Null at the end of a piece of code.
    discriminator: ?u32,

    fn lessThan(_: void, a: Place, b: Place) bool {
        return a.at < b.at;
    }
};

const Object = struct {
    arena: Allocator,
    bytes: []const u8,
    symbols: std.ArrayList(Symbol) = .empty,
    places: std.ArrayList(Place) = .empty,

    fn slice(o: *const Object, start: u64, len: u64) Error![]const u8 {
        if (start > o.bytes.len or len > o.bytes.len - start) return error.BadObject;
        return o.bytes[@intCast(start)..][0..@intCast(len)];
    }

    fn get(o: *const Object, comptime T: type, start: u64) Error!T {
        return @as(*align(1) const T, @ptrCast(try o.slice(start, @sizeOf(T)))).*;
    }

    fn string(o: *const Object, start: u64) Error![]const u8 {
        const rest = try o.slice(start, o.bytes.len -| start);
        return rest[0 .. std.mem.findScalar(u8, rest, 0) orelse return error.BadObject];
    }

    fn load(o: *Object) Error!void {
        const magic = try o.get(u32, 0);
        return if (magic == macho.MH_MAGIC_64) o.loadMachO() else o.loadElf();
    }

    fn loadMachO(o: *Object) Error!void {
        const header = try o.get(macho.mach_header_64, 0);
        var line: []const u8 = "";
        var symtab: macho.symtab_command = .{};
        var sections: std.ArrayList(macho.section_64) = .empty;
        var at: u64 = @sizeOf(macho.mach_header_64);
        for (0..header.ncmds) |_| {
            const command = try o.get(macho.load_command, at);
            switch (command.cmd) {
                .SYMTAB => symtab = try o.get(macho.symtab_command, at),
                .SEGMENT_64 => for (0..(try o.get(macho.segment_command_64, at)).nsects) |i| {
                    const section = try o.get(macho.section_64, at + @sizeOf(macho.segment_command_64) + i * @sizeOf(macho.section_64));
                    try sections.append(o.arena, section);
                    if (std.mem.eql(u8, section.sectName(), "__debug_line")) line = try o.slice(section.offset, section.size);
                },
                else => {},
            }
            at += command.cmdsize;
        }
        for (0..symtab.nsyms) |i| {
            const symbol = try o.get(macho.nlist_64, symtab.symoff + i * @sizeOf(macho.nlist_64));
            if (symbol.n_type.bits.is_stab != 0 or symbol.n_type.bits.type != .sect) continue;
            if (symbol.n_sect == 0 or symbol.n_sect > sections.items.len) return error.BadObject;
            if (!std.mem.eql(u8, sections.items[symbol.n_sect - 1].sectName(), "__text")) continue;
            // Others are labels of LLVM.
            const name = std.mem.cutPrefix(u8, try o.string(symtab.stroff + symbol.n_strx), "_") orelse continue;
            try o.symbols.append(o.arena, .{ .name = name, .at = symbol.n_value });
        }
        try o.lines(line, null);
    }

    /// Sections of ELF all start at 0, so this gives them different addresses.
    fn addressOf(section: u64) u64 {
        return section << 32;
    }

    fn loadElf(o: *Object) Error!void {
        const header = try o.get(elf.Elf64_Ehdr, 0);
        const sections = try o.arena.alloc(elf.Elf64_Shdr, header.e_shnum);
        for (sections, 0..) |*section, i| section.* = try o.get(elf.Elf64_Shdr, header.e_shoff + i * @sizeOf(elf.Elf64_Shdr));
        if (header.e_shstrndx >= sections.len) return error.BadObject;
        var line: []const u8 = "";
        var relocations: ?elf.Elf64_Shdr = null;
        var symtab: ?elf.Elf64_Shdr = null;
        for (sections) |section| {
            const name = try o.string(sections[header.e_shstrndx].sh_offset + section.sh_name);
            if (std.mem.eql(u8, name, ".debug_line")) line = try o.slice(section.sh_offset, section.sh_size);
            if (std.mem.eql(u8, name, ".rela.debug_line")) relocations = section;
            if (std.mem.eql(u8, name, ".symtab")) symtab = section;
        }
        const table = symtab orelse return error.BadObject;
        if (table.sh_link >= sections.len) return error.BadObject;
        for (0..table.sh_size / @sizeOf(elf.Elf64_Sym)) |i| {
            const symbol = try o.get(elf.Elf64_Sym, table.sh_offset + i * @sizeOf(elf.Elf64_Sym));
            if (symbol.st_type() != elf.STT_FUNC or symbol.st_shndx == elf.SHN_UNDEF) continue;
            try o.symbols.append(o.arena, .{
                .name = try o.string(sections[table.sh_link].sh_offset + symbol.st_name),
                .at = addressOf(symbol.st_shndx) + symbol.st_value,
            });
        }

        var addresses: Addresses = .empty;
        if (relocations) |list| for (0..list.sh_size / @sizeOf(elf.Elf64_Rela)) |i| {
            const relocation = try o.get(elf.Elf64_Rela, list.sh_offset + i * @sizeOf(elf.Elf64_Rela));
            const symbol = try o.get(elf.Elf64_Sym, table.sh_offset + relocation.r_sym() * @sizeOf(elf.Elf64_Sym));
            try addresses.put(o.arena, relocation.r_offset, addressOf(symbol.st_shndx) + symbol.st_value +% @as(u64, @bitCast(relocation.r_addend)));
        };
        try o.lines(line, &addresses);
    }

    /// What relocations put into the line table, by offset.
    const Addresses = std.AutoHashMapUnmanaged(u64, u64);

    /// Runs the programs of the line table.
    fn lines(o: *Object, table: []const u8, addresses: ?*const Addresses) Error!void {
        var r: std.Io.Reader = .fixed(table);
        while (r.seek < table.len) o.program(&r, addresses) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadObject,
        };
    }

    fn program(o: *Object, r: *std.Io.Reader, addresses: ?*const Addresses) !void {
        const end = try r.takeInt(u32, .little) + r.seek;
        if (try r.takeInt(u16, .little) != 4) return error.BadObject;
        const start = try r.takeInt(u32, .little) + r.seek;
        const min_length = try r.takeByte();
        // Operations in an instruction, and whether rows are statements at first.
        try r.discardAll(2);
        _ = try r.takeByte(); // The base of the lines.
        const line_range = try r.takeByte();
        const opcode_base = try r.takeByte();
        if (line_range == 0 or opcode_base == 0) return error.BadObject;
        const operands = try r.take(opcode_base - 1);
        if (start < r.seek) return error.BadObject;
        try r.discardAll(start - r.seek);

        var at: u64 = 0;
        var discriminator: u32 = 0;
        while (r.seek < end) {
            const opcode = try r.takeByte();
            if (opcode >= opcode_base) {
                at += @as(u64, (opcode - opcode_base) / line_range) * min_length;
                try o.places.append(o.arena, .{ .at = at, .discriminator = discriminator });
                discriminator = 0;
            } else switch (opcode) {
                0 => {
                    const next = try r.takeLeb128(u32) + r.seek;
                    switch (try r.takeByte()) {
                        std.dwarf.LNE.end_sequence => {
                            try o.places.append(o.arena, .{ .at = at, .discriminator = null });
                            at = 0;
                            discriminator = 0;
                        },
                        std.dwarf.LNE.set_address => {
                            at = if (addresses) |all| all.get(r.seek) orelse return error.BadObject else try r.takeInt(u64, .little);
                        },
                        std.dwarf.LNE.set_discriminator => discriminator = try r.takeLeb128(u32),
                        else => {},
                    }
                    if (next < r.seek) return error.BadObject;
                    try r.discardAll(next - r.seek);
                },
                std.dwarf.LNS.copy => {
                    try o.places.append(o.arena, .{ .at = at, .discriminator = discriminator });
                    discriminator = 0;
                },
                std.dwarf.LNS.advance_pc => at += try r.takeLeb128(u64) * min_length,
                std.dwarf.LNS.const_add_pc => at += @as(u64, (255 - opcode_base) / line_range) * min_length,
                std.dwarf.LNS.fixed_advance_pc => at += try r.takeInt(u16, .little),
                else => for (0..operands[opcode - 1]) |_| {
                    _ = try r.takeLeb128(u64);
                },
            }
        }
    }
};

test "the line table has the numbers of all calls" {
    const mir = @import("../../mir/mir.zig");
    const object = @import("object.zig");
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: mir.Problem = .{};
    const m = try mir.parse(arena,
        \\file 0 "main.go"
        \\func @"stop"(i64)
        \\func @"wrapper"(i64) {
        \\b0(%0: i64):
        \\    call @"stop", (%0)
        \\    ret ()
        \\}
        \\func @"inner"(i64) as "main.inner" !0:3:1 {
        \\b0(%0: i64):
        \\    call @"stop", (%0) !0:4:2
        \\    call @"stop", (%0) !0:5:2
        \\    ret ()
        \\}
        \\func @"outer"(i64) as "main.outer" !0:8:1 {
        \\b0(%0: i64):
        \\    call @"inner", (%0) !0:9:2
        \\    call @"wrapper", (%0) !0:10:2
        \\    call @"stop", (%0)
        \\    ret ()
        \\}
        \\func shared @"shared"(i64) as "main.shared" !0:12:1 {
        \\b0(%0: i64):
        \\    call @"stop", (%0) !0:13:2
        \\    ret ()
        \\}
        \\func @"without_lines"(ref borrowed) -> (i64) nounwind {
        \\b0(%0: ref borrowed):
        \\    %1: i64 = call @"atomic:load.i64", (%0)
        \\    ret (%1)
        \\}
        \\func @"atomic:load.i64"(ref borrowed) -> (i64) nounwind
        \\
    , &bad);
    const triples = [_][:0]const u8{ "arm64-apple-macosx15.0.0", "aarch64-unknown-linux-gnu", "x86_64-unknown-linux-gnu" };
    for (triples) |triple| for ([_]u2{ 0, 2 }) |level| for ([_]bool{ false, true }) |debug| {
        var problem: []const u8 = "";
        const made = try object.make(arena, testing.allocator, &m, null, .{
            .triple = triple,
            .level = level,
            .directories = &.empty,
            .debug = debug,
        }, &problem);
        const codes = try read(arena, made.bytes);
        // The calls of `wrapper` are where that is called, if LLVM inlines it.
        const outer: []const [2]u32 = if (level == 0) &.{ .{ 9, 0 }, .{ 10, 0 }, .{ 8, 0 } } else &.{ .{ 9, 0 }, .{ 4, 1 }, .{ 5, 1 }, .{ 10, 0 }, .{ 8, 0 } };
        const all = [_]struct { []const u8, []const [2]u32 }{
            .{ "inner", &.{ .{ 4, 0 }, .{ 5, 0 } } },
            .{ "outer", outer },
            .{ "shared", &.{.{ 13, 0 }} },
        };
        // Nothing uses the shared function, so LLVM removes it.
        const expected = if (level == 0) all[0..] else all[0..2];
        try testing.expectEqual(expected.len, made.functions.len);
        for (expected, made.functions) |want, f| {
            try testing.expectEqualStrings(want[0], f.symbol);
            try testing.expectEqual(want[1].len, f.places.len);
            for (want[1], f.places) |place, got| try testing.expectEqual(place, .{ got.line, got.caller });
            const code = codes.get(f.symbol).?;
            for (1..f.places.len + 1) |number| {
                // No call is in line 9 itself after inlining.
                if (level > 0 and want[1].len == 5 and number == 1) continue;
                for (code.rows) |row| {
                    try testing.expect(row.offset < code.size);
                    if (row.discriminator == number) break;
                } else return error.MissingNumber;
            }
        }
    };
    try testing.expectError(error.BadObject, read(arena, "\x7fELF"));
}
