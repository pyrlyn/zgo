//! The text form of MIR, which `write` makes and `parse` reads. Both take the
//! syntax of an operation from the type of its fields.

const std = @import("std");
const mir = @import("mir.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Module = mir.Module;
const Type = mir.Type;
const Value = mir.Value;
const Op = mir.Op;

/// More of them in one function are an error, so that a number in a text
/// cannot ask for all the memory.
const max_values = 1 << 24;
const max_type_depth = 100;

pub fn write(m: *const Module, w: *Writer) Writer.Error!void {
    if (m.counted) try w.writeAll("counted\n");
    for (m.files.items, 0..) |file, i| {
        try w.print("file {d} \"{f}\"\n", .{ i, std.zig.fmtString(file) });
    }
    for (m.data.items) |data| try writeData(m, data, w);
    for (m.functions.items, 0..) |*f, i| {
        if (i > 0 or m.counted or m.files.items.len > 0 or m.data.items.len > 0) try w.writeByte('\n');
        try writeFunction(m, f, w);
    }
}

fn writePosition(pos: mir.Position, w: *Writer) Writer.Error!void {
    if (!std.meta.eql(pos, .{})) try w.print(" !{d}:{d}:{d}", .{ pos.file, pos.line, pos.column });
}

fn writeData(m: *const Module, data: mir.Data, w: *Writer) Writer.Error!void {
    try w.print("data {s}@\"{f}\" size {d} align {d}", .{ if (data.shared) "shared " else "", std.zig.fmtString(data.name), data.size, data.alignment });
    for (data.parts, 0..) |part, i| {
        try w.print("{s}{d}: ", .{ if (i == 0) " [" else ", ", part.offset });
        switch (part.value) {
            .int => |int| try w.print("{t} {d}", .{ int.type, int.value }),
            .address => |address| {
                try w.print("@\"{f}\"", .{std.zig.fmtString(address.symbol.name)});
                if (address.offset > 0) try w.print(" + {d}", .{address.offset});
            },
            .bytes => |bytes| try w.print("\"{f}\"", .{std.zig.fmtString(bytes.text)}),
            .function => |function| try w.print("function @\"{f}\"", .{std.zig.fmtString(m.functionAt(function).name)}),
        }
    }
    try w.writeAll(if (data.parts.len > 0) "]\n" else "\n");
}

fn writeFunction(m: *const Module, f: *const mir.Function, w: *Writer) Writer.Error!void {
    try w.print("func {s}@\"{f}\"", .{ if (f.shared) "shared " else "", std.zig.fmtString(f.name) });
    try writeField(m, f.signature, w);
    if (f.framed) try w.writeAll(" framed");
    if (f.title.len > 0) try w.print(" as \"{f}\"", .{std.zig.fmtString(f.title)});
    try writePosition(f.pos, w);
    if (f.blocks.items.len == 0) return w.writeByte('\n');
    try w.writeAll(" {\n");
    for (f.variables.items) |variable| {
        try w.print("    variable \"{f}\" type {d} ", .{ std.zig.fmtString(variable.name), variable.type });
        try w.print("{s} %{d}", .{ if (variable.is_address) "address" else "value", @backingInt(variable.memory) });
        if (variable.parameter > 0) try w.print(" parameter {d}", .{variable.parameter});
        try writePosition(variable.pos, w);
        if (!std.meta.eql(variable.from, .{}) or !std.meta.eql(variable.to, .{})) {
            try w.writeAll(" from");
            try writePosition(variable.from, w);
            try w.writeAll(" to");
            try writePosition(variable.to, w);
        }
        try w.writeByte('\n');
    }
    for (f.blocks.items, 0..) |block, i| {
        try w.print("b{d}", .{i});
        if (block.params.len > 0) {
            try w.writeByte('(');
            try writeDefinitions(m, f, block.params, w);
            try w.writeByte(')');
        }
        try w.writeAll(":\n");
        for (block.instructions.items) |in| {
            try w.writeAll("    ");
            if (in.results.len > 0) {
                try writeDefinitions(m, f, in.results, w);
                try w.writeAll(" = ");
            }
            try w.writeAll(@tagName(in.op));
            switch (in.op) {
                inline else => |payload| if (@TypeOf(payload) != void) {
                    try w.writeByte(' ');
                    try writeFields(m, payload, w);
                },
            }
            try writePosition(in.pos, w);
            try w.writeByte('\n');
        }
    }
    try w.writeAll("}\n");
}

fn writeDefinitions(m: *const Module, f: *const mir.Function, values: []const Value, w: *Writer) Writer.Error!void {
    for (values, 0..) |value, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("%{d}: ", .{@backingInt(value)});
        try writeTyped(m, f.typeOf(value), w);
    }
}

fn writeFields(m: *const Module, payload: anytype, w: *Writer) Writer.Error!void {
    const Payload = @TypeOf(payload);
    inline for (@typeInfo(Payload).@"struct".field_names, 0..) |name, i| {
        if (i > 0) try w.writeAll(if (hasComma(Payload, name)) ", " else " ");
        if (@FieldType(Payload, name) == mir.Edge) try w.writeAll(name ++ " ");
        try writeField(m, @field(payload, name), w);
    }
}

/// Whether there is a comma before the field, if it is not the first.
fn hasComma(comptime Payload: type, comptime name: []const u8) bool {
    return Payload != Op.Case and @FieldType(Payload, name) != mir.Signature;
}

fn writeField(m: *const Module, field: anytype, w: *Writer) Writer.Error!void {
    switch (@TypeOf(field)) {
        i64, u32 => try w.print("{d}", .{field}),
        Op.FloatBits => try w.print("0x{x}", .{@backingInt(field)}),
        Value => try w.print("%{d}", .{@backingInt(field)}),
        Type => try writeType(m, field, w),
        mir.Symbol => try w.print("@\"{f}\"", .{std.zig.fmtString(field.name)}),
        mir.Bytes => try w.print("\"{f}\"", .{std.zig.fmtString(field.text)}),
        mir.FunctionIndex => try w.print("@\"{f}\"", .{std.zig.fmtString(m.functionAt(field).name)}),
        mir.Edge => {
            try w.print("b{d}", .{@backingInt(field.block)});
            if (field.args.len > 0) try writeField(m, field.args, w);
        },
        []const Value => {
            try w.writeByte('(');
            for (field, 0..) |value, i| {
                if (i > 0) try w.writeAll(", ");
                try writeField(m, value, w);
            }
            try w.writeByte(')');
        },
        []const Op.Case => {
            try w.writeByte('[');
            for (field, 0..) |case, i| {
                if (i > 0) try w.writeAll(", ");
                try writeFields(m, case, w);
            }
            try w.writeByte(']');
        },
        mir.Signature => {
            try writeTypes(m, field.params, w);
            if (field.results.len > 0) {
                try w.writeAll(" -> ");
                try writeTypes(m, field.results, w);
            }
            if (field.nounwind) try w.writeAll(" nounwind");
            if (field.noreturn) try w.writeAll(" noreturn");
            if (field.c_abi) try w.writeAll(" c_abi");
            if (field.preserves) try w.writeAll(" preserves");
        },
        else => |T| @compileError("no text for " ++ @typeName(T)),
    }
}

fn writeTypes(m: *const Module, types: []const mir.Typed, w: *Writer) Writer.Error!void {
    try w.writeByte('(');
    for (types, 0..) |typed, i| {
        if (i > 0) try w.writeAll(", ");
        try writeTyped(m, typed, w);
    }
    try w.writeByte(')');
}

fn writeTyped(m: *const Module, typed: mir.Typed, w: *Writer) Writer.Error!void {
    try writeType(m, typed.type, w);
    if (typed.kind != .none) try w.print(" {t}", .{typed.kind});
}

pub fn writeType(m: *const Module, t: Type, w: *Writer) Writer.Error!void {
    switch (m.aggregateOf(t) orelse return w.writeAll(@tagName(t))) {
        .@"struct" => |parts| {
            try w.writeByte('{');
            for (parts, 0..) |part, i| {
                if (i > 0) try w.writeAll(", ");
                try writeType(m, part, w);
            }
            try w.writeByte('}');
        },
        .array => |array| {
            try w.print("[{d} x ", .{array.len});
            try writeType(m, array.elem, w);
            try w.writeByte(']');
        },
    }
}

/// Reads a module from a text. It checks the syntax only, so the result needs
/// `verify`. The text of `problem` is in the arena too.
pub fn parse(arena: Allocator, source: []const u8, problem: *mir.Problem) mir.Error!Module {
    var p: Parser = .{ .module = .{ .arena = arena }, .problem = problem };

    // A function can call one that comes later.
    var names: std.StringHashMapUnmanaged(mir.FunctionIndex) = .empty;
    var lines = p.start(source);
    while (p.next(&lines)) {
        if (!p.eat("func ")) continue;
        const shared = p.eat("shared ");
        const name = try p.symbol();
        const signature = try p.field(mir.Signature);
        const entry = try names.getOrPut(arena, name);
        if (entry.found_existing) return p.fail("the function has a second definition", .{});
        entry.value_ptr.* = try p.module.addFunction(name, signature);
        p.module.functionAt(entry.value_ptr.*).shared = shared;
    }
    p.names = names;

    lines = p.start(source);
    var functions: usize = 0;
    while (p.next(&lines)) {
        if (p.eat("counted")) {
            p.module.counted = true;
        } else if (p.eat("file ")) {
            if (try p.number(usize) != p.module.files.items.len) return p.fail("the files have the numbers 0, 1 and so on", .{});
            try p.module.files.append(arena, try p.string());
        } else if (p.eat("data ")) {
            try p.module.data.append(arena, try p.data());
        } else if (p.eat("func ")) {
            const f = &p.module.functions.items[functions];
            functions += 1;
            _ = p.eat("shared ");
            _ = try p.symbol();
            _ = try p.field(mir.Signature);
            f.framed = p.eat("framed");
            if (p.eat("as ")) f.title = try p.string();
            f.pos = try p.position();
            if (p.eat("{")) {
                try p.end();
                try p.body(f, &lines);
            }
        } else return p.fail("expected \"func\", \"data\" or \"file\"", .{});
        try p.end();
    }
    return p.module;
}

const Parser = struct {
    module: Module,
    problem: *mir.Problem,
    names: std.StringHashMapUnmanaged(mir.FunctionIndex) = .empty,
    /// What is left of the line.
    rest: []const u8 = "",
    line: usize = 0,

    const Lines = std.mem.SplitIterator(u8, .scalar);

    fn fail(p: *Parser, comptime format: []const u8, args: anytype) mir.Error {
        p.problem.* = .{ .text = try std.fmt.allocPrint(p.module.arena, format, args), .line = p.line };
        return error.BadMir;
    }

    fn start(p: *Parser, source: []const u8) Lines {
        p.line = 0;
        return std.mem.splitScalar(u8, source, '\n');
    }

    /// Goes to the next line that has something.
    fn next(p: *Parser, lines: *Lines) bool {
        while (lines.next()) |line| {
            p.line += 1;
            p.rest = line;
            p.skipSpace();
            if (p.rest.len > 0) return true;
        }
        return false;
    }

    fn skipSpace(p: *Parser) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t\r");
        if (std.mem.startsWith(u8, p.rest, "//")) p.rest = "";
    }

    fn eat(p: *Parser, text: []const u8) bool {
        if (!std.mem.startsWith(u8, p.rest, text)) return false;
        p.rest = p.rest[text.len..];
        p.skipSpace();
        return true;
    }

    fn expect(p: *Parser, text: []const u8) mir.Error!void {
        if (!p.eat(text)) return p.fail("expected \"{s}\"", .{text});
    }

    fn end(p: *Parser) mir.Error!void {
        if (p.rest.len > 0) return p.fail("expected the end of the line", .{});
    }

    /// The word that comes next, which can be empty.
    fn peek(p: *Parser) []const u8 {
        const len = for (p.rest, 0..) |c, i| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') break i;
        } else p.rest.len;
        return p.rest[0..len];
    }

    fn number(p: *Parser, comptime T: type) mir.Error!T {
        const sign = @intFromBool(std.mem.startsWith(u8, p.rest, "-"));
        const len = for (p.rest[sign..], sign..) |c, i| {
            if (!std.ascii.isAlphanumeric(c)) break i;
        } else p.rest.len;
        const result = std.fmt.parseInt(T, p.rest[0..len], 0) catch return p.fail("expected a number", .{});
        p.rest = p.rest[len..];
        p.skipSpace();
        return result;
    }

    fn string(p: *Parser) mir.Error![]const u8 {
        var escaped = false;
        const len = for (p.rest, 0..) |c, i| {
            if (i > 0 and c == '"' and !escaped) break i + 1;
            escaped = c == '\\' and !escaped;
        } else 0;
        if (len == 0 or p.rest[0] != '"') return p.fail("expected a string", .{});
        const result = std.zig.string_literal.parseAlloc(p.module.arena, p.rest[0..len]) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidLiteral => return p.fail("the string has a wrong escape sequence", .{}),
        };
        p.rest = p.rest[len..];
        p.skipSpace();
        return result;
    }

    fn symbol(p: *Parser) mir.Error![]const u8 {
        if (!std.mem.startsWith(u8, p.rest, "@")) return p.fail("expected a symbol", .{});
        p.rest = p.rest[1..];
        return p.string();
    }

    fn data(p: *Parser) mir.Error!mir.Data {
        var result: mir.Data = .{ .shared = p.eat("shared "), .name = try p.symbol(), .size = undefined, .alignment = undefined };
        try p.expect("size ");
        result.size = try p.number(u64);
        try p.expect("align ");
        result.alignment = try p.number(u32);
        if (std.mem.startsWith(u8, p.rest, "[")) result.parts = try p.list(mir.Data.Part, "[", "]", dataPart);
        return result;
    }

    fn dataPart(p: *Parser, comptime Part: type) mir.Error!Part {
        const offset = try p.number(u64);
        try p.expect(":");
        const value: mir.Data.Content = if (std.mem.startsWith(u8, p.rest, "\""))
            .{ .bytes = .{ .text = try p.string() } }
        else if (p.eat("function "))
            .{ .function = try p.field(mir.FunctionIndex) }
        else if (std.mem.startsWith(u8, p.rest, "@"))
            .{ .address = .{ .symbol = .{ .name = try p.symbol() }, .offset = if (p.eat("+")) try p.number(u64) else 0 } }
        else
            .{ .int = .{ .type = try p.typ(0), .value = try p.number(i64) } };
        return .{ .offset = offset, .value = value };
    }

    fn body(p: *Parser, f: *mir.Function, lines: *Lines) mir.Error!void {
        while (p.next(lines)) {
            if (p.eat("}")) {
                if (f.blocks.items.len == 0) return p.fail("the function has no blocks", .{});
                return;
            }
            const word = p.peek();
            if (word.len > 1 and word[0] == 'b' and std.ascii.isDigit(word[1])) {
                if (try p.index("b") != f.blocks.items.len) return p.fail("the blocks have the numbers 0, 1 and so on", .{});
                var params: []const Value = &.{};
                if (p.eat("(")) {
                    params = try p.definitions(f);
                    try p.expect(")");
                }
                try p.expect(":");
                try f.blocks.append(p.module.arena, .{ .params = params });
            } else if (f.blocks.items.len == 0 and p.eat("variable ")) {
                try f.variables.append(p.module.arena, try p.variable());
            } else {
                if (f.blocks.items.len == 0) return p.fail("expected a block", .{});
                const in = try p.instruction(f);
                try f.blocks.items[f.blocks.items.len - 1].instructions.append(p.module.arena, in);
            }
            try p.end();
        }
        return p.fail("expected \"}}\"", .{});
    }

    fn variable(p: *Parser) mir.Error!mir.Variable {
        const name = try p.string();
        try p.expect("type ");
        var result: mir.Variable = .{ .name = name, .pos = .{}, .type = try p.number(u32), .memory = undefined };
        result.is_address = p.eat("address ");
        if (!result.is_address) try p.expect("value ");
        result.memory = try p.field(Value);
        if (p.eat("parameter ")) result.parameter = try p.number(u32);
        result.pos = try p.position();
        if (p.eat("from")) {
            result.from = try p.position();
            try p.expect("to");
            result.to = try p.position();
        }
        return result;
    }

    fn instruction(p: *Parser, f: *mir.Function) mir.Error!mir.Instruction {
        var in: mir.Instruction = .{ .op = .yield };
        if (std.mem.startsWith(u8, p.rest, "%")) {
            in.results = try p.definitions(f);
            try p.expect("=");
        }
        const name = p.peek();
        const tag = std.meta.stringToEnum(std.meta.Tag(Op), name) orelse return p.fail("there is no operation \"{s}\"", .{name});
        _ = p.eat(name);
        switch (tag) {
            inline else => |t| in.op = @unionInit(Op, @tagName(t), try p.fields(@FieldType(Op, @tagName(t)))),
        }
        in.pos = try p.position();
        return in;
    }

    fn position(p: *Parser) mir.Error!mir.Position {
        var pos: mir.Position = .{};
        if (!p.eat("!")) return pos;
        pos.file = try p.number(u32);
        try p.expect(":");
        pos.line = try p.number(u32);
        try p.expect(":");
        pos.column = try p.number(u32);
        return pos;
    }

    fn definitions(p: *Parser, f: *mir.Function) mir.Error![]const Value {
        var values: std.ArrayList(Value) = .empty;
        while (true) {
            const value = try p.field(Value);
            const i = @backingInt(value);
            if (i >= max_values) return p.fail("the function has too many values", .{});
            try p.expect(":");
            if (i >= f.values.items.len) try f.values.appendNTimes(p.module.arena, .{ .type = .i1 }, i + 1 - f.values.items.len);
            f.values.items[i] = try p.typed();
            try values.append(p.module.arena, value);
            if (!p.eat(",")) return values.items;
        }
    }

    fn typed(p: *Parser) mir.Error!mir.Typed {
        var result: mir.Typed = .{ .type = try p.typ(0) };
        const word = p.peek();
        if (std.meta.stringToEnum(mir.Kind, word)) |kind| {
            if (kind == .none) return p.fail("a value without references has no kind", .{});
            _ = p.eat(word);
            result.kind = kind;
        }
        return result;
    }

    fn typ(p: *Parser, depth: usize) mir.Error!Type {
        if (depth > max_type_depth) return p.fail("the type is too deep", .{});
        if (p.eat("{")) {
            var parts: std.ArrayList(Type) = .empty;
            while (!p.eat("}")) {
                if (parts.items.len > 0) try p.expect(",");
                try parts.append(p.module.arena, try p.typ(depth + 1));
            }
            return p.module.aggregateType(.{ .@"struct" = parts.items });
        }
        if (p.eat("[")) {
            const len = try p.number(u64);
            try p.expect("x");
            const elem = try p.typ(depth + 1);
            try p.expect("]");
            return p.module.aggregateType(.{ .array = .{ .len = len, .elem = elem } });
        }
        const word = p.peek();
        const result = std.meta.stringToEnum(Type, word) orelse return p.fail("there is no type \"{s}\"", .{word});
        _ = p.eat(word);
        return result;
    }

    fn fields(p: *Parser, comptime Payload: type) mir.Error!Payload {
        if (Payload == void) return;
        var result: Payload = undefined;
        inline for (@typeInfo(Payload).@"struct".field_names, 0..) |name, i| {
            const Field = @FieldType(Payload, name);
            if (i > 0 and hasComma(Payload, name)) try p.expect(",");
            if (Field == mir.Edge) try p.expect(name ++ " ");
            @field(result, name) = try p.field(Field);
        }
        return result;
    }

    fn field(p: *Parser, comptime T: type) mir.Error!T {
        switch (T) {
            i64, u32 => return p.number(T),
            Op.FloatBits => return @fromBackingInt(try p.number(u64)),
            Value => return @fromBackingInt(try p.index("%")),
            Type => return p.typ(0),
            mir.Symbol => return .{ .name = try p.symbol() },
            mir.Bytes => return .{ .text = try p.string() },
            mir.FunctionIndex => {
                const name = try p.symbol();
                return p.names.get(name) orelse p.fail("there is no function \"{f}\"", .{std.zig.fmtString(name)});
            },
            mir.Edge => {
                const block: mir.BlockIndex = @fromBackingInt(try p.index("b"));
                const args = if (std.mem.startsWith(u8, p.rest, "(")) try p.field([]const Value) else &.{};
                return .{ .block = block, .args = args };
            },
            []const Value => return p.list(Value, "(", ")", field),
            []const Op.Case => return p.list(Op.Case, "[", "]", fields),
            mir.Signature => {
                var result: mir.Signature = .{ .params = try p.types() };
                if (p.eat("->")) result.results = try p.types();
                result.nounwind = p.eat("nounwind");
                result.noreturn = p.eat("noreturn");
                result.c_abi = p.eat("c_abi");
                result.preserves = p.eat("preserves");
                return result;
            },
            else => @compileError("no text for " ++ @typeName(T)),
        }
    }

    fn index(p: *Parser, comptime prefix: []const u8) mir.Error!u32 {
        if (!std.mem.startsWith(u8, p.rest, prefix)) return p.fail("expected \"" ++ prefix ++ "\" and a number", .{});
        p.rest = p.rest[prefix.len..];
        return p.number(u32);
    }

    fn list(
        p: *Parser,
        comptime T: type,
        comptime open: []const u8,
        comptime close: []const u8,
        /// Reads one, given the type.
        comptime one: anytype,
    ) mir.Error![]const T {
        try p.expect(open);
        var items: std.ArrayList(T) = .empty;
        while (!p.eat(close)) {
            if (items.items.len > 0) try p.expect(",");
            try items.append(p.module.arena, try one(p, T));
        }
        return items.items;
    }

    fn types(p: *Parser) mir.Error![]const mir.Typed {
        try p.expect("(");
        var items: std.ArrayList(mir.Typed) = .empty;
        while (!p.eat(")")) {
            if (items.items.len > 0) try p.expect(",");
            try items.append(p.module.arena, try p.typed());
        }
        return items.items;
    }
};
