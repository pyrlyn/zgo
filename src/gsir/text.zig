const std = @import("std");
const gsir = @import("gsir.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = Allocator.Error || Writer.Error;

/// Prints a verified file as docs/gsir.md describes it. The frontend prints
/// the same.
pub fn write(gpa: Allocator, file: *const gsir.File, w: *Writer) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var p: Printer = .{
        .arena = arena.allocator(),
        .file = file,
        .w = w,
        .names = try arena.allocator().alloc(?[]const u8, file.types.len),
    };
    @memset(p.names, null);
    try p.print();
}

/// The text of each type, which is different for different types. Files that
/// use the same type have the same text for it.
pub fn typeTexts(arena: Allocator, file: *const gsir.File) Allocator.Error![]const []const u8 {
    var p: Printer = .{
        .arena = arena,
        .file = file,
        .w = undefined, // only for whole files
        .names = try arena.alloc(?[]const u8, file.types.len),
    };
    @memset(p.names, null);
    const texts = try arena.alloc([]const u8, file.types.len);
    for (texts, 0..) |*text, i| text.* = try p.typ(@fromBackingInt(@intCast(i)));
    return texts;
}

const Printer = struct {
    arena: Allocator,
    file: *const gsir.File,
    w: *Writer,
    /// The text of types that were already printed.
    names: []?[]const u8,
    /// The types of the values of the function.
    locals: std.ArrayList(gsir.TypeIndex) = .empty,

    fn print(p: *Printer) Error!void {
        const file = p.file;
        try p.w.print("gsir {d} {s}/{s}\n", .{ gsir.version, file.goos, file.goarch });
        try p.w.print("package {s} {s}\n", .{ file.string(file.packages[0].path), file.string(file.packages[0].name) });
        var imports: std.ArrayList(Entry) = .empty;
        for (file.packages, 0..) |package, i| {
            if (package.direct) try imports.append(p.arena, .{ .name = file.string(package.path), .index = i });
        }
        for (sorted(imports.items)) |import| try p.w.print("import {s}\n", .{import.name});

        var entries: std.ArrayList(Entry) = .empty;
        for (file.types, 0..) |t, i| {
            if (t == .named) try entries.append(p.arena, .{ .name = try p.typ(@fromBackingInt(@intCast(i))), .index = i });
        }
        for (sorted(entries.items)) |entry| {
            const named = file.types[entry.index].named;
            try p.w.print("\ntype {s} = {s}", .{ entry.name, try p.typ(named.underlying) });
            try p.position(named.pos, .none);
            try p.w.writeByte('\n');
        }

        entries.clearRetainingCapacity();
        for (file.method_sets, 0..) |set, i| {
            try entries.append(p.arena, .{ .name = try p.typ(set.type), .index = i });
        }
        for (sorted(entries.items)) |entry| {
            try p.w.print("\nmethods {s}:\n", .{entry.name});
            for (file.method_sets[entry.index].methods) |method| {
                try p.w.writeAll("  ");
                try p.member(p.w, method.package, method.name);
                try p.w.print(" = @{s}\n", .{file.string(file.functions[@backingInt(method.function)].symbol)});
            }
        }

        entries.clearRetainingCapacity();
        for (file.globals, 0..) |global, i| {
            if (global.defined) try entries.append(p.arena, .{ .name = file.string(global.symbol), .index = i });
        }
        for (sorted(entries.items)) |entry| {
            const global = file.globals[entry.index];
            try p.w.print("\nglobal @{s} {s}", .{ entry.name, try p.typ(file.typ(global.type).pointer) });
            if (global.link_name != .empty) try p.w.print(" linkname {f}", .{p.quote(global.link_name)});
            for (global.embeds) |embed| {
                try p.w.print(" embed {f} {f}", .{ p.quote(embed.name), p.quote(embed.content) });
            }
            try p.position(global.pos, .none);
            try p.w.writeByte('\n');
        }

        entries.clearRetainingCapacity();
        for (file.functions, 0..) |f, i| {
            if (f.kind == .imported and f.flags == gsir.Function.Flags{}) continue;
            try entries.append(p.arena, .{ .name = file.string(f.symbol), .index = i });
        }
        for (sorted(entries.items)) |entry| {
            try p.w.writeByte('\n');
            try p.function(&file.functions[entry.index]);
        }
    }

    const Entry = struct { name: []const u8, index: usize };

    fn sorted(entries: []Entry) []const Entry {
        std.mem.sort(Entry, entries, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        return entries;
    }

    fn function(p: *Printer, f: *const gsir.Function) Error!void {
        const file = p.file;
        const w = p.w;
        const func = file.typ(f.type).func;
        p.locals.clearRetainingCapacity();
        try w.print("func @{s}(", .{file.string(f.symbol)});
        for (f.params, func.params, 0..) |name, t, i| {
            if (i > 0) try w.writeAll(", ");
            try p.variable(name, t);
        }
        try w.writeByte(')');
        if (func.results.len > 0) {
            try w.writeByte(' ');
            try p.types(w, func.results, false);
        }
        if (f.free.len > 0) {
            try w.writeAll(" free [");
            for (f.free, 0..) |free, i| {
                if (i > 0) try w.writeAll(", ");
                try p.variable(free.name, free.type);
            }
            try w.writeByte(']');
        }
        if (f.kind != .defined) try w.print(" {t}", .{f.kind});
        if (f.flags.no_escape) try w.writeAll(" noescape");
        if (f.flags.uintptr_escapes) try w.writeAll(" uintptrescapes");
        if (f.flags.wrapper) try w.writeAll(" wrapper");
        if (f.link_name != .empty) try w.print(" linkname {f}", .{p.quote(f.link_name)});
        if (f.flags.loop_body) {
            try w.print(" loopbody of @{s}", .{file.string(file.functions[f.parent.index().?].symbol)});
        }
        if (f.recover != .entry) try w.print(" recover b{d}", .{f.recover});
        if (f.kind.hasBody()) try w.writeAll(" {");
        try p.position(f.pos, .none);
        try w.writeByte('\n');
        if (!f.kind.hasBody()) return;

        var next = p.locals.items.len;
        for (f.blocks) |block| {
            for (block) |in| {
                if (in.type != .none) try p.locals.append(p.arena, in.type);
            }
        }
        for (f.blocks, 0..) |block, i| {
            try w.print("b{d}:\n", .{i});
            for (block) |*in| {
                try w.writeAll("  ");
                if (in.type != .none) {
                    try w.print("t{d} = ", .{next});
                    next += 1;
                }
                try p.instruction(in);
                if (in.type != .none) try w.print(" : {s}", .{try p.typ(in.type)});
                try p.position(in.pos, f.pos.file);
                try w.writeByte('\n');
            }
        }
        try w.writeAll("}\n");
    }

    fn variable(p: *Printer, name: gsir.String, t: gsir.TypeIndex) Error!void {
        try p.w.print("t{d} {s} {f}", .{ p.locals.items.len, try p.typ(t), p.quote(name) });
        try p.locals.append(p.arena, t);
    }

    fn instruction(p: *Printer, in: *const gsir.Instruction) Error!void {
        const w = p.w;
        try w.writeAll(@tagName(in.op));
        switch (in.op) {
            .local, .new => |name| {
                try w.print(" {s} {f}", .{ try p.typ(p.file.typ(in.type).pointer), p.quote(name) });
            },
            .phi => |phi| {
                try w.writeAll(" [");
                for (phi.edges, 0..) |edge, i| {
                    if (i > 0) try w.writeAll(", ");
                    try w.print("b{d}: ", .{edge.block});
                    try p.operand(edge.value);
                }
                try w.print("] {f}", .{p.quote(phi.name)});
            },
            .debugref, .debugaddr => |about| {
                try w.writeByte(' ');
                try p.operand(about.value);
                try w.print(", {f}", .{p.quote(about.name)});
                for ([_][]const u8{ " ", " in ", "-" }, [_]gsir.Position{ about.pos, about.from, about.to }) |before, pos| {
                    if (pos.file == .none) continue;
                    try w.writeAll(before);
                    try p.place(pos, about.pos.file);
                }
            },
            .typeassert, .typeassertok => |assert| {
                try w.writeByte(' ');
                try p.operand(assert.x);
                try w.print(", {s}", .{try p.typ(assert.type)});
            },
            .makeclosure => |closure| {
                try w.writeByte(' ');
                try p.operand(closure.function);
                try w.writeAll(" [");
                try p.operands(closure.free);
                try w.writeByte(']');
            },
            .slice => |slice| {
                try w.writeByte(' ');
                try p.operand(slice.x);
                try w.writeAll(" [");
                try p.operand(slice.low);
                try w.writeByte(':');
                try p.operand(slice.high);
                try w.writeByte(':');
                try p.operand(slice.max);
                try w.writeByte(']');
            },
            .fieldaddr, .field, .extract => |part| {
                try w.writeByte(' ');
                try p.operand(part.x);
                try w.print(", #{d}", .{part.index});
            },
            .select, .trysel => |cases| {
                try w.writeAll(" [");
                for (cases, 0..) |case, i| {
                    if (i > 0) try w.writeAll("; ");
                    try w.print("{t} ", .{case});
                    switch (case) {
                        .recv => |chan| try p.operand(chan),
                        .send => |send| try p.operands(&.{ send.chan, send.value }),
                    }
                }
                try w.writeByte(']');
            },
            .call, .go => |c| try p.call(c),
            .@"defer" => |d| {
                try p.call(d.call);
                if (d.stack != .none) {
                    try w.writeAll(" on ");
                    try p.operand(d.stack);
                }
            },
            .rundefers => {},
            .jump => |block| try w.print(" b{d}", .{block}),
            .@"if" => |branch| {
                try w.writeByte(' ');
                try p.operand(branch.cond);
                try w.print(", b{d}, b{d}", .{ branch.then, branch.@"else" });
            },
            .@"return" => |results| if (results.len > 0) {
                try w.writeByte(' ');
                try p.operands(results);
            },
            // The others have nothing but operands.
            inline else => |payload| {
                try w.writeByte(' ');
                if (@TypeOf(payload) == gsir.Operand) return p.operand(payload);
                inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names, 0..) |name, i| {
                    if (i > 0) try w.writeAll(", ");
                    try p.operand(@field(payload, name));
                }
            },
        }
    }

    fn call(p: *Printer, c: gsir.Op.Call) Error!void {
        const w = p.w;
        switch (c.callee) {
            .value => |f| {
                try w.writeByte(' ');
                try p.operand(f);
            },
            .invoke => |invoke| {
                try w.writeAll(" invoke ");
                try p.operand(invoke.value);
                try w.writeByte('.');
                const interface = p.file.typ(p.file.underlying(p.valueType(invoke.value))).interface;
                try p.member(w, interface[invoke.method].package, interface[invoke.method].name);
            },
            .builtin => |builtin| try w.print(" builtin {t}", .{builtin}),
        }
        try w.writeByte('(');
        try p.operands(c.args);
        try w.writeByte(')');
    }

    /// Not for functions.
    fn valueType(p: *Printer, o: gsir.Operand) gsir.TypeIndex {
        return switch (o.kind()) {
            .local => p.locals.items[o.index()],
            .constant => p.file.constants[o.index()].type,
            .global => p.file.globals[o.index()].type,
            .function => unreachable,
        };
    }

    fn operands(p: *Printer, list: []const gsir.Operand) Error!void {
        for (list, 0..) |o, i| {
            if (i > 0) try p.w.writeAll(", ");
            try p.operand(o);
        }
    }

    fn operand(p: *Printer, o: gsir.Operand) Error!void {
        if (o == .none) return p.w.writeByte('_');
        switch (o.kind()) {
            .local => try p.w.print("t{d}", .{o.index()}),
            .constant => try p.constant(p.file.constants[o.index()]),
            .global => try p.w.print("@{s}", .{p.file.string(p.file.globals[o.index()].symbol)}),
            .function => try p.w.print("@{s}", .{p.file.string(p.file.functions[o.index()].symbol)}),
        }
    }

    fn constant(p: *Printer, c: gsir.Constant) Error!void {
        const w = p.w;
        if (c.value == .zero) return w.print("zero({s})", .{try p.typ(c.type)});
        const plain = switch (c.type) {
            .bool, .int, .string => true,
            else => false,
        };
        if (!plain) try w.print("{s}(", .{try p.typ(c.type)});
        const single = switch (p.file.underlying(c.type)) {
            .float32, .complex64 => true,
            else => false,
        };
        switch (c.value) {
            .zero => unreachable,
            .bool => |value| try w.print("{}", .{value}),
            .string => |value| try w.print("{f}", .{p.quote(value)}),
            inline .int, .uint => |value| try w.print("{d}", .{value}),
            .float => |value| try float(w, value, single),
            .complex => |value| {
                try float(w, value[0], single);
                try w.writeAll(", ");
                try float(w, value[1], single);
            },
        }
        if (!plain) try w.writeByte(')');
    }

    fn float(w: *Writer, value: f64, single: bool) Error!void {
        if (single) return w.print("{e}", .{@as(f32, @floatCast(value))});
        try w.print("{e}", .{value});
    }

    /// Leaves out the name of the file if it is that of the function.
    fn position(p: *Printer, pos: gsir.Position, file: gsir.FileRef) Error!void {
        if (pos.file == .none) return;
        try p.w.writeAll("  ");
        try p.place(pos, file);
    }

    fn place(p: *Printer, pos: gsir.Position, file: gsir.FileRef) Error!void {
        try p.w.writeByte('@');
        if (pos.file != file) {
            const name = p.file.string(p.file.files[@backingInt(pos.file) - 1]);
            try p.w.print("{s}:", .{std.fs.path.basenamePosix(name)});
        }
        try p.w.print("{d}:{d}", .{ pos.line, pos.column });
    }

    fn member(p: *Printer, w: *Writer, package: gsir.PackageRef, name: gsir.String) Error!void {
        if (package != .none) {
            try w.print("{s}.", .{p.file.string(p.file.packages[@backingInt(package) - 1].path)});
        }
        try w.writeAll(p.file.string(name));
    }

    /// The text of a type, which later calls return again.
    fn typ(p: *Printer, t: gsir.TypeIndex) Allocator.Error![]const u8 {
        switch (t) {
            .none => return "_",
            .unsafe_pointer => return "unsafe.Pointer",
            _ => {},
            else => return @tagName(t),
        }
        const slot = &p.names[@backingInt(t)];
        if (slot.*) |name| return name;
        var text: Writer.Allocating = .init(p.arena);
        p.typeText(&text.writer, p.file.typ(t)) catch return error.OutOfMemory;
        slot.* = text.written();
        return text.written();
    }

    fn typeText(p: *Printer, w: *Writer, t: *const gsir.Type) Error!void {
        switch (t.*) {
            .predeclared => unreachable,
            .pointer => |elem| try w.print("*{s}", .{try p.typ(elem)}),
            .slice => |elem| try w.print("[]{s}", .{try p.typ(elem)}),
            .array => |array| try w.print("[{d}]{s}", .{ array.len, try p.typ(array.elem) }),
            .map => |map| try w.print("map[{s}]{s}", .{ try p.typ(map.key), try p.typ(map.elem) }),
            .chan => |chan| try w.print("{s} ({s})", .{
                switch (chan.dir) {
                    .both => "chan",
                    .send => "chan<-",
                    .receive => "<-chan",
                },
                try p.typ(chan.elem),
            }),
            .@"struct" => |fields| {
                try w.writeAll("struct{");
                for (fields, 0..) |field, i| {
                    if (i > 0) try w.writeAll("; ");
                    if (field.embedded) try w.writeAll("embed ");
                    try p.member(w, field.package, field.name);
                    try w.print(" {s}", .{try p.typ(field.type)});
                    if (field.tag != .empty) try w.print(" {f}", .{p.quote(field.tag)});
                }
                try w.writeByte('}');
            },
            .func => |func| {
                try w.writeAll("func");
                try p.signature(w, func);
            },
            .interface => |methods| {
                try w.writeAll("interface{");
                for (methods, 0..) |method, i| {
                    if (i > 0) try w.writeAll("; ");
                    try p.member(w, method.package, method.name);
                    try p.signature(w, p.file.typ(method.type).func);
                }
                try w.writeByte('}');
            },
            .named => |named| {
                try p.member(w, named.package, named.name);
                if (named.local != 0) try w.print("#{d}", .{named.local});
                if (named.args.len > 0) {
                    try w.writeByte('[');
                    try p.typeList(w, named.args, false);
                    try w.writeByte(']');
                }
            },
            .tuple => |parts| try p.types(w, parts, false),
            .range_iterator => try w.writeAll("rangeiter"),
            .defer_stack => try w.writeAll("deferstack"),
        }
    }

    fn signature(p: *Printer, w: *Writer, func: gsir.Type.Func) Error!void {
        try p.types(w, func.params, func.variadic);
        if (func.results.len > 0) {
            try w.writeByte(' ');
            try p.types(w, func.results, false);
        }
    }

    fn types(p: *Printer, w: *Writer, all: []const gsir.TypeIndex, variadic: bool) Error!void {
        try w.writeByte('(');
        try p.typeList(w, all, variadic);
        try w.writeByte(')');
    }

    fn typeList(p: *Printer, w: *Writer, all: []const gsir.TypeIndex, variadic: bool) Error!void {
        for (all, 0..) |t, i| {
            if (i > 0) try w.writeAll(", ");
            if (variadic and i == all.len - 1) {
                try w.print("...{s}", .{try p.typ(p.file.typ(t).slice)});
            } else {
                try w.writeAll(try p.typ(t));
            }
        }
    }

    fn quote(p: *Printer, s: gsir.String) std.fmt.Alt([]const u8, writeQuoted) {
        return .{ .data = p.file.string(s) };
    }
};

fn writeQuoted(s: []const u8, w: *Writer) Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"', '\\' => try w.writeAll(&.{ '\\', c }),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11...31, 127...255 => try w.print("\\x{x:0>2}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}
