//! Makes MIR from a GSIR file. docs/mir.md describes the result.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const mir = @import("../mir/mir.zig");
const static = @import("../mir/static.zig");
const abi = @import("abi");
const Graph = @import("../graph.zig").Graph;
const layout = @import("layout.zig");
const symbols = @import("symbol.zig");
const title = @import("title.zig");
const Closures = @import("closure.zig").Closures;
const Allocator = std.mem.Allocator;
const Code = gsir.Op.Code;
const Operand = gsir.Operand;
const TypeIndex = gsir.TypeIndex;
const Value = mir.Value;

pub const Error = gsir.Error || error{Unsupported};

pub const Result = struct {
    module: mir.Module,
    types: symbols.Types,
    /// Whether the function `init` of the package has something to do. The
    /// other variables are in static data with their values.
    has_init: bool,
    /// Whether the package has the function `clearFunction`, which releases what
    /// its variables refer to.
    has_clear: bool,
};

/// The name of that function. No other one in a program ends like that.
pub fn clearFunction(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}$clear", .{path});
}

/// Lowers the functions with a body in a verified file. The result refers to
/// the names in the file. If something in it is not supported yet, or a type
/// is too large, `problem` says what and where.
pub fn lower(arena: Allocator, gpa: Allocator, verified: *const gsir.File, problem: *gsir.Problem) Error!Result {
    const closures: Closures = try .init(arena, verified);
    const file = closures.file;
    var l: Lowering = .{
        .file = file,
        .closures = closures,
        .module = .{ .arena = arena },
        .layouts = try .init(arena, file, problem),
        .symbols = try .init(arena, file),
        .types = try arena.alloc(?mir.Type, file.types.len),
        .functions = try arena.alloc(?mir.FunctionIndex, file.functions.len),
        .titles = try title.all(arena, file),
        .framed = try framedFunctions(arena, file),
        .problem = problem,
    };
    @memset(l.functions, null);
    for (l.layouts.order) |t| l.types[@backingInt(t)] = try l.computeType(t);
    for (file.files) |name| try l.module.files.append(arena, file.string(name));
    for (file.globals) |*g| {
        if (!l.isOwn(g)) continue;
        l.pos = g.pos;
        const of = l.layouts.of(file.typ(g.type).pointer);
        try l.module.data.append(arena, .{ .name = try l.variable(g), .size = of.size, .alignment = of.alignment });
    }

    try l.wordFunctions();
    const init_name = try std.fmt.allocPrint(arena, "{s}.init", .{file.string(file.packages[0].path)});
    var has_init = false;
    var made: []const static.Made = &.{};
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (file.functions, 0..) |*f, i| {
        if (!f.kind.hasBody()) continue;
        _ = scratch.reset(.retain_capacity);
        l.pos = f.pos;
        var body: Body = .{
            .l = &l,
            .f = f,
            .number = @intCast(i),
            .scratch = scratch.allocator(),
            .b = .{ .module = &l.module, .function = try l.function(@intCast(i)) },
        };
        try body.lower();
        if (std.mem.eql(u8, file.string(f.symbol), init_name)) {
            // It runs once, before everything else in the package.
            var objects: static.Types = .empty;
            for (l.descriptors.keys()) |d| {
                const of = l.layouts.of(d.type);
                try objects.put(scratch.allocator(), try l.symbols.descriptor(scratch.allocator(), d), .{
                    .layout = .{ .size = of.size, .alignment = of.alignment },
                    .type = l.types[@backingInt(d.type)],
                });
            }
            made = try static.evaluate(gpa, &l.module, body.b.function, &objects);
            const blocks = &l.module.functionAt(body.b.function).blocks;
            has_init = blocks.items.len > 1 or blocks.items[0].instructions.items.len > 1;
            // Nothing calls it then.
            if (!has_init) blocks.* = .empty;
        }
    }
    const has_clear = try l.addClearFunction(made);
    return .{
        .module = l.module,
        .types = .{ .file = file, .descriptors = l.descriptors.keys(), .itabs = l.itabs.keys() },
        .has_init = has_init,
        .has_clear = has_clear,
    };
}

/// Those with deferred calls, and those that call `recover`.
fn framedFunctions(arena: Allocator, file: *const gsir.File) Allocator.Error!std.DynamicBitSetUnmanaged {
    var result: std.DynamicBitSetUnmanaged = try .initEmpty(arena, file.functions.len);
    for (file.functions, 0..) |*f, number| {
        if (f.recover != .entry) result.set(number);
        for (f.blocks) |block| for (block) |in| {
            if (in.op != .call or in.op.call.callee != .builtin or in.op.call.callee.builtin != .recover) continue;
            result.set(number);
        };
    }
    return result;
}

/// Whether there is code for an instruction, for some types at least.
fn isSupported(code: Code) bool {
    return switch (code) {
        .debugref, .debugaddr => true,
        .phi, .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot, .shl, .shr => true,
        .eql, .neq, .lss, .leq, .gtr, .geq, .not, .neg, .com, .changetype, .convert => true,
        .local, .load, .store, .slicetoarray, .slice, .fieldaddr, .field, .indexaddr, .index => true,
        .new, .makeclosure, .makeslice, .range, .next, .typeassert, .typeassertok => true,
        .extract, .call, .@"defer", .rundefers => true,
        .jump, .@"if", .@"return", .panicrange => true,
        .changeinterface, .makeinterface => true,
        .makemap, .lookup, .lookupok, .mapupdate => true,
        .makechan, .recv, .recvok, .send, .select, .trysel => true,
        .go => true,
        .panic => true,
    };
}

fn mirPosition(pos: gsir.Position) mir.Position {
    if (pos.file == .none) return .{};
    return .{ .file = @backingInt(pos.file) - 1, .line = pos.line, .column = pos.column };
}

/// Functions of runtime/ that lowering calls, and one of C.
const Runtime = enum {
    zgo_complex_div,
    zgo_panic,
    zgo_panic_divide,
    zgo_panic_shift,
    zgo_panic_nil,
    zgo_panic_text,
    zgo_panic_range,
    zgo_panic_bounds,
    zgo_panic_assertion,
    zgo_recover,
    zgo_recovered,
    zgo_end_panic,
    zgo_itab,
    zgo_make_slice,
    zgo_grow,
    zgo_copy,
    zgo_move,
    zgo_clear,
    zgo_check_unsafe,
    memcmp,
    zgo_equal,
    zgo_compare_strings,
    zgo_concat,
    zgo_decode_rune,
    zgo_string_to_bytes,
    zgo_bytes_to_string,
    zgo_count_runes,
    zgo_string_to_runes,
    zgo_runes_to_string,
    zgo_rune_to_string,
    zgo_print,
    zgo_go,
    zgo_go_of_nil,
    zgo_block,
    zgo_make_chan,
    zgo_send,
    zgo_receive,
    zgo_close,
    zgo_chan_len,
    zgo_chan_cap,
    zgo_select,
    zgo_make_map,
    zgo_map_find,
    zgo_map_put,
    zgo_map_delete,
    zgo_map_clear,
    zgo_map_len,
    zgo_map_range,
    zgo_map_next,

    fn signature(f: Runtime) mir.Signature {
        const f64s: []const mir.Typed = &.{ .{ .type = .f64 }, .{ .type = .f64 }, .{ .type = .f64 }, .{ .type = .f64 } };
        const size: mir.Typed = .{ .type = .i64 };
        const int: mir.Typed = .{ .type = .i32 };
        const address: mir.Typed = .{ .type = .ref, .kind = .borrowed };
        const object: mir.Typed = .{ .type = .ref, .kind = .owned };
        const descriptor: mir.Typed = .{ .type = .ptr };
        return switch (f) {
            .zgo_complex_div => .{ .params = f64s, .results = f64s[0..2], .nounwind = true, .c_abi = true },
            .zgo_panic => panic(&.{ descriptor, object }),
            .zgo_panic_divide, .zgo_panic_shift, .zgo_panic_nil => panic(&.{}),
            .zgo_panic_bounds => panic(&.{ .{ .type = .i64 }, .{ .type = .i64 }, .{ .type = .i32 } }),
            .zgo_panic_text => panic(&.{ address, size }),
            .zgo_panic_range => panic(&.{.{ .type = .i64 }}),
            .zgo_panic_assertion => panic(&.{ descriptor, descriptor, descriptor }),
            .zgo_recover => known(&.{}, &.{ descriptor, object }),
            .zgo_recovered => known(&.{address}, &.{}),
            .zgo_end_panic => known(&.{}, &.{}),
            .zgo_itab => known(&.{ descriptor, descriptor }, &.{descriptor}),
            .zgo_make_slice => failing(&.{ descriptor, size, size }, &.{object}),
            .zgo_grow => failing(&.{ descriptor, object, size, size, size }, &.{ object, size }),
            .zgo_copy => changing(&.{ descriptor, address, address, size }),
            .zgo_move => changing(&.{ descriptor, address, object, size }),
            .zgo_clear => changing(&.{ descriptor, address, size }),
            .zgo_check_unsafe => failing(&.{ size, size, size, int }, &.{}),
            .memcmp => known(&.{ address, address, size }, &.{int}),
            .zgo_equal => failing(&.{ descriptor, address, address }, &.{int}),
            .zgo_compare_strings => known(&.{ address, size, address, size }, &.{int}),
            .zgo_concat => known(&.{ address, size }, &.{ object, size }),
            .zgo_decode_rune => known(&.{ address, size, size }, &.{ int, size }),
            .zgo_string_to_bytes => known(&.{ address, size }, &.{ object, size }),
            .zgo_bytes_to_string => known(&.{ address, size }, &.{object}),
            .zgo_count_runes => known(&.{ address, size }, &.{size}),
            .zgo_string_to_runes => known(&.{ address, size, size }, &.{ object, size }),
            .zgo_runes_to_string => known(&.{ address, size }, &.{ object, size }),
            .zgo_rune_to_string => known(&.{size}, &.{ object, size }),
            .zgo_print => known(&.{ address, size, int }, &.{}),
            .zgo_go => changing(&.{object}),
            .zgo_go_of_nil, .zgo_block => .{ .nounwind = true, .noreturn = true, .c_abi = true, .preserves = true },
            .zgo_make_chan => failing(&.{ descriptor, size }, &.{object}),
            // These can panic, and let other goroutines change memory.
            .zgo_send => .{ .params = &.{ address, address }, .c_abi = true },
            .zgo_select => .{ .params = &.{ address, size, int }, .results = &.{ size, int }, .c_abi = true },
            .zgo_close => .{ .params = &.{address}, .c_abi = true },
            // It has a result, unlike those of `changing`.
            .zgo_receive => .{ .params = &.{ address, address }, .results = &.{int}, .nounwind = true, .c_abi = true },
            .zgo_chan_len, .zgo_chan_cap, .zgo_map_len => known(&.{address}, &.{size}),
            .zgo_make_map => known(&.{ descriptor, size }, &.{object}),
            // An address in the map, whose entries are like other memory on the heap.
            .zgo_map_find => failing(&.{ descriptor, address, address }, &.{descriptor}),
            .zgo_map_put => .{ .params = &.{ address, address }, .results = &.{descriptor}, .c_abi = true },
            .zgo_map_delete => .{ .params = &.{ descriptor, address, address }, .c_abi = true },
            .zgo_map_clear => changing(&.{address}),
            .zgo_map_range => changing(&.{ address, address }),
            .zgo_map_next => .{ .params = &.{ address, address }, .results = &.{ descriptor, descriptor }, .nounwind = true, .c_abi = true },
        };
    }

    /// One that can panic instead.
    fn failing(params: []const mir.Typed, results: []const mir.Typed) mir.Signature {
        return .{ .params = params, .results = results, .c_abi = true, .preserves = true };
    }

    fn known(params: []const mir.Typed, results: []const mir.Typed) mir.Signature {
        return .{ .params = params, .results = results, .nounwind = true, .c_abi = true, .preserves = true };
    }

    /// One that changes memory with references, or lets another goroutine do it.
    fn changing(params: []const mir.Typed) mir.Signature {
        return .{ .params = params, .nounwind = true, .c_abi = true };
    }

    fn panic(params: []const mir.Typed) mir.Signature {
        return .{ .params = params, .noreturn = true, .c_abi = true, .preserves = true };
    }
};

const Lowering = struct {
    file: *const gsir.File,
    module: mir.Module,
    layouts: layout.Layouts,
    symbols: symbols.Symbols,
    /// For each type. Null for those without values in MIR.
    types: []?mir.Type,
    descriptors: std.AutoArrayHashMapUnmanaged(symbols.Descriptor, void) = .empty,
    itabs: std.AutoArrayHashMapUnmanaged(symbols.Itab, void) = .empty,
    closures: Closures,
    /// By the number in the file. Null for those that nothing has used yet.
    functions: []?mir.FunctionIndex,
    /// The same for the names that debuggers show.
    titles: []const []const u8,
    /// The same for those whose frames the runtime looks for.
    framed: std.DynamicBitSetUnmanaged,
    /// The same by name. A program can have two names for one function.
    names: std.StringHashMapUnmanaged(mir.FunctionIndex) = .empty,
    /// The shared data of the module.
    shared: std.StringHashMapUnmanaged(void) = .empty,
    problem: *gsir.Problem,
    /// How many places make objects.
    sites: u32 = 0,
    /// What is lowered now.
    pos: gsir.Position = .{},

    fn unsupported(l: *Lowering, comptime format: []const u8, args: anytype) Error {
        const arena = l.module.arena;
        const place = if (l.pos.file == .none) "" else try std.fmt.allocPrint(arena, "{s}:{d}:{d}: ", .{
            l.file.string(l.file.files[@backingInt(l.pos.file) - 1]), l.pos.line, l.pos.column,
        });
        l.problem.* = .{ .text = try std.fmt.allocPrint(arena, "{s}" ++ format ++ " is not supported yet", .{place} ++ args) };
        return error.Unsupported;
    }

    /// The type of a value in MIR.
    fn typeOf(l: *Lowering, t: TypeIndex) Error!mir.Type {
        return l.types[@backingInt(t)] orelse l.unsupported("a value of type {s}", .{l.symbols.text(t)});
    }

    /// The types of which `t` consists have theirs already.
    fn computeType(l: *Lowering, t: TypeIndex) Allocator.Error!?mir.Type {
        const of = l.layouts.of(t);
        const m = &l.module;
        return switch (l.file.typ(t).*) {
            .predeclared => switch (t) {
                .none => null,
                .bool => .i1,
                .int8, .uint8 => .i8,
                .int16, .uint16 => .i16,
                .int32, .uint32 => .i32,
                // Every target has 64 bits.
                .int, .int64, .uint, .uint64, .uintptr => .i64,
                .float32 => .f32,
                .float64 => .f64,
                .complex64 => try m.aggregateType(.{ .@"struct" = &.{ .f32, .f32 } }),
                .complex128 => try m.aggregateType(.{ .@"struct" = &.{ .f64, .f64 } }),
                .string => try m.aggregateType(.{ .@"struct" = &.{ .ref, .i64 } }),
                .unsafe_pointer => .ref,
                _ => unreachable,
            },
            .named => |named| l.types[@backingInt(named.underlying)],
            .pointer, .map, .chan, .func => address(of),
            .slice => try m.aggregateType(.{ .@"struct" = &.{ address(of), .i64, .i64 } }),
            .interface => try m.aggregateType(.{ .@"struct" = &.{ .ptr, .ref } }),
            .array => |array| try m.aggregateType(.{ .array = .{ .len = array.len, .elem = l.types[@backingInt(array.elem)].? } }),
            .@"struct" => |fields| {
                var parts: std.ArrayList(mir.Type) = .empty;
                for (fields) |field| try parts.append(m.arena, l.types[@backingInt(field.type)].?);
                // The byte behind a last field without a size. LLVM adds the
                // other gaps itself.
                if (of.size > 0 and l.layouts.of(fields[fields.len - 1].type).size == 0) try parts.append(m.arena, .i8);
                return try m.aggregateType(.{ .@"struct" = parts.items });
            },
            // An address in the stack.
            .defer_stack => .i64,
            .tuple, .range_iterator => null,
        };
    }

    /// The type of the first word.
    fn address(of: layout.Layout) mir.Type {
        return if (of.pointer_bytes == 0) .ptr else .ref;
    }

    /// The type of a value that is `kind` if it has references.
    fn typed(l: *const Lowering, t: mir.Type, kind: mir.Kind) mir.Typed {
        return .{ .type = t, .kind = if (l.module.hasReferences(t)) kind else .none };
    }

    fn typesOf(l: *Lowering, types: []const TypeIndex, kind: mir.Kind) Error![]const mir.Typed {
        const result = try l.module.arena.alloc(mir.Typed, types.len);
        for (types, result) |t, *r| r.* = l.typed(try l.typeOf(t), kind);
        return result;
    }

    fn function(l: *Lowering, i: u32) Error!mir.FunctionIndex {
        if (l.functions[i]) |known| return known;
        const f = &l.file.functions[i];
        const name = l.file.string(if (f.link_name != .empty) f.link_name else f.symbol);
        // It is an instruction, like `llvm.sqrt.f64`.
        const is_intrinsic = f.link_name != .empty and std.mem.startsWith(u8, name, "llvm.");
        const is_atomic = f.link_name != .empty and std.mem.startsWith(u8, name, mir.atomic_prefix);
        // The runtime has it or calls it, with C's calling convention.
        const is_runtime = is_intrinsic or (f.link_name != .empty and std.mem.startsWith(u8, name, "zgo_"));
        const func = l.file.typ(f.type).func;
        // Only a call of its value gets to a function that captures something.
        var signature = if (f.free.len > 0) try l.closureSignature(func) else try l.goSignature(func);
        signature.c_abi = is_runtime;
        signature.nounwind = is_intrinsic or is_atomic;
        const entry = try l.names.getOrPut(l.module.arena, name);
        if (!entry.found_existing) {
            entry.value_ptr.* = try l.module.addFunction(name, signature);
            const added = l.module.functionAt(entry.value_ptr.*);
            added.shared = f.kind == .shared;
            if (f.kind.hasBody()) {
                added.title = l.titles[i];
                added.pos = mirPosition(f.pos);
                added.framed = l.framed.isSet(i);
            }
        } else {
            const other = l.module.functionAt(entry.value_ptr.*).signature;
            if (!eqlTypes(other.params, signature.params) or !eqlTypes(other.results, signature.results)) {
                return l.unsupported("{s} with two types", .{name});
            }
        }
        l.functions[i] = entry.value_ptr.*;
        return entry.value_ptr.*;
    }

    /// Whether it uses the memory at its first argument at once, without a check for nil.
    fn takesAddress(l: *const Lowering, i: u32) bool {
        const link_name = l.file.functions[i].link_name;
        if (link_name == .empty) return false;
        const name = l.file.string(link_name);
        return for ([_][]const u8{ mir.atomic_prefix, "zgo_atomic_" }) |prefix| {
            if (std.mem.startsWith(u8, name, prefix)) break true;
        } else false;
    }

    /// Goes on in a new block, unless the condition holds. Then it calls a function that does
    /// not return.
    fn leaveIf(b: *mir.Builder, condition: Value, call: mir.Op) Allocator.Error!void {
        const here = b.block;
        const bad = try b.startBlock(&.{});
        try b.leave(call);
        const good = try b.addBlock(&.{});
        b.block = here;
        try b.end(.{ .cond_br = .{ .condition = condition, .then = .{ .block = bad }, .@"else" = .{ .block = good } } });
        b.block = good;
    }

    fn goSignature(l: *Lowering, func: gsir.Type.Func) Error!mir.Signature {
        return .{
            .params = try l.typesOf(func.params, .borrowed),
            .results = try l.typesOf(func.results, .owned),
        };
    }

    /// Of the code to which a closure object points. It gets the object first.
    fn closureSignature(l: *Lowering, func: gsir.Type.Func) Error!mir.Signature {
        var signature = try l.goSignature(func);
        signature.params = try std.mem.concat(l.module.arena, mir.Typed, &.{ &.{.{ .type = .ref, .kind = .borrowed }}, signature.params });
        return signature;
    }

    /// The name of the closure object of a function that captures nothing. It
    /// is static data, and its code calls the function.
    fn functionValue(l: *Lowering, i: u32) Error![]const u8 {
        const arena = l.module.arena;
        const f = try l.function(i);
        // Not the link name, which says what to do if it starts with `llvm.` or `atomic:`.
        const symbol = l.file.string(l.file.functions[i].symbol);
        // No other name in a program ends like that.
        const name = try std.fmt.allocPrint(arena, "{s}$value", .{symbol});
        if ((try l.shared.getOrPut(arena, name)).found_existing) return name;
        const signature = try l.closureSignature(l.file.typ(l.file.functions[i].type).func);
        const code = try l.module.addFunction(try std.fmt.allocPrint(arena, "{s}$code", .{symbol}), signature);
        l.module.functionAt(code).shared = true;
        var b: mir.Builder = .{ .module = &l.module, .function = code };
        const params = l.module.functionAt(code).blocks.items[@backingInt(try b.startBlock(signature.params))].params;
        if (l.takesAddress(i) and params.len > 1) {
            const is_nil = try b.addOne(.{ .eq = .{ .a = params[1], .b = try b.addOne(.zero, .{ .type = .ref, .kind = .unmanaged }) } }, .{ .type = .i1 });
            try leaveIf(&b, is_nil, .{ .call = .{ .function = try l.runtimeFunction(.zgo_panic_nil), .args = &.{} } });
        }
        const results = try b.call(.{ .call = .{ .function = f, .args = params[1..] } }, signature.results);
        try b.end(.{ .ret = .{ .values = results } });
        try b.finish();
        try l.module.data.append(arena, .{
            .name = name,
            .shared = true,
            .size = abi.word,
            .alignment = abi.word,
            .parts = try arena.dupe(mir.Data.Part, &.{.{ .offset = 0, .value = .{ .function = code } }}),
        });
        return name;
    }

    /// The function clears the variables of the package, and the data that
    /// `static.zig` made of objects, as the program can store references there.
    fn addClearFunction(l: *Lowering, made: []const static.Made) Error!bool {
        const m = &l.module;
        var all: std.ArrayList(static.Made) = .empty;
        for (l.file.globals) |*g| {
            if (!l.isOwn(g)) continue;
            const t = l.types[@backingInt(l.file.typ(g.type).pointer)] orelse continue;
            if (m.hasReferences(t)) try all.append(m.arena, .{ .name = try l.variable(g), .type = t });
        }
        try all.appendSlice(m.arena, made);
        if (all.items.len == 0) return false;
        var b: mir.Builder = .{ .module = m, .function = try m.addFunction(try clearFunction(m.arena, l.file.string(l.file.packages[0].path)), .{ .nounwind = true }) };
        _ = try b.startBlock(&.{});
        for (all.items) |data| {
            const zero = try b.addOne(.zero, l.typed(data.type, .unmanaged));
            const place = try b.addOne(.{ .address = .{ .symbol = .{ .name = data.name } } }, .{ .type = .ref, .kind = .unmanaged });
            _ = try b.add(.{ .ref_store = .{ .value = zero, .address = place } }, &.{});
        }
        try b.end(.{ .ret = .{ .values = &.{} } });
        return true;
    }

    /// Makes the functions that interfaces call for the methods whose receiver
    /// is not the word that an interface has.
    fn wordFunctions(l: *Lowering) Error!void {
        const arena = l.module.arena;
        for (l.file.method_sets) |set| {
            if (l.layouts.isReference(set.type)) continue;
            for (set.methods) |method| {
                const f = &l.file.functions[@backingInt(method.function)];
                l.pos = f.pos;
                const callee = try l.function(@backingInt(method.function));
                const name = l.module.functionAt(callee).name;
                var func = l.file.typ(f.type).func;
                func.params = func.params[1..];
                const signature = try l.closureSignature(func);
                const code = try l.module.addFunction(try std.fmt.allocPrint(arena, "{s}$word", .{name}), signature);
                l.module.functionAt(code).shared = true;
                var body: Body = .{
                    .l = l,
                    .f = f,
                    .number = @backingInt(method.function),
                    .scratch = arena,
                    .b = .{ .module = &l.module, .function = code },
                };
                const params = l.module.functionAt(code).blocks.items[@backingInt(try body.b.startBlock(signature.params))].params;
                const args = try arena.dupe(Value, params);
                args[0] = try body.fromWord(set.type, params[0]);
                const results = try body.b.call(.{ .call = .{ .function = callee, .args = args } }, signature.results);
                try body.end(.{ .ret = .{ .values = results } });
                try body.b.finish();
            }
        }
    }

    /// The name of data with a constant, or null for a value that needs none.
    /// Equal bytes have the same name.
    fn constantData(l: *Lowering, c: gsir.Constant) Allocator.Error!?[]const u8 {
        const arena = l.module.arena;
        const of = l.layouts.of(c.type);
        if (of.isDirect() or of.size == 0) return null;
        const Part = mir.Data.Part;
        const zero: struct { []const Part, []const u8 } = .{ &.{}, try std.fmt.allocPrint(arena, "constant:zero:{d}:{d}", .{ of.size, of.alignment }) };
        const parts, const name = switch (c.value) {
            .zero => zero,
            .bool, .int, .uint, .float => scalar: {
                const bits: i64 = switch (c.value) {
                    .bool => |x| @intFromBool(x),
                    .int => |x| x,
                    .uint => |x| @bitCast(x),
                    .float => |x| if (of.size == 4) @as(i32, @bitCast(@as(f32, @floatCast(x)))) else @bitCast(x),
                    else => unreachable,
                };
                // MIR's integers are signed.
                const int: mir.Data.Content.Int = switch (of.size) {
                    1 => .{ .type = .i8, .value = @as(i8, @truncate(bits)) },
                    2 => .{ .type = .i16, .value = @as(i16, @truncate(bits)) },
                    4 => .{ .type = .i32, .value = @as(i32, @truncate(bits)) },
                    8 => .{ .type = .i64, .value = bits },
                    else => unreachable,
                };
                break :scalar .{
                    try arena.dupe(Part, &.{.{ .offset = 0, .value = .{ .int = int } }}),
                    try std.fmt.allocPrint(arena, "constant:{t}:{d}", .{ int.type, int.value }),
                };
            },
            .complex => return null,
            .string => |x| string: {
                const text = l.file.string(x);
                if (text.len == 0) break :string zero;
                var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
                break :string .{
                    try arena.dupe(Part, &.{
                        .{ .offset = 0, .value = .{ .bytes = .{ .text = text } } },
                        .{ .offset = abi.word, .value = .{ .int = .{ .type = .i64, .value = @intCast(text.len) } } },
                    }),
                    try std.fmt.allocPrint(arena, "constant:string:{x}", .{&digest}),
                };
            },
        };
        if ((try l.shared.getOrPut(arena, name)).found_existing) return name;
        try l.module.data.append(arena, .{ .name = name, .shared = true, .size = of.size, .alignment = of.alignment, .parts = parts });
        return name;
    }

    /// The symbol of a package-level variable.
    fn variable(l: *Lowering, g: *const gsir.Global) Error![]const u8 {
        const name = l.file.string(if (g.link_name != .empty) g.link_name else g.symbol);
        if (g.embeds.len > 0) return l.unsupported("the variable {s} with embedded files", .{name});
        return name;
    }

    /// Whether this package has the variable. With a link name, it can be that of another package.
    fn isOwn(l: *const Lowering, g: *const gsir.Global) bool {
        return g.defined and (g.link_name == .empty or l.file.isIn(0, g.link_name));
    }

    fn eqlTypes(a: []const mir.Typed, b: []const mir.Typed) bool {
        if (a.len != b.len) return false;
        return for (a, b) |x, y| {
            if (!std.meta.eql(x, y)) break false;
        } else true;
    }

    fn runtimeFunction(l: *Lowering, f: Runtime) Allocator.Error!mir.FunctionIndex {
        const entry = try l.names.getOrPut(l.module.arena, @tagName(f));
        if (!entry.found_existing) entry.value_ptr.* = try l.module.addFunction(@tagName(f), f.signature());
        return entry.value_ptr.*;
    }
};

/// Lowers one function.
const Body = struct {
    l: *Lowering,
    f: *const gsir.Function,
    /// The number of the function in the file.
    number: u32,
    scratch: Allocator,
    b: mir.Builder,
    /// By the number of the local value. A tuple has several values, and a
    /// range iterator too: the string, its length and the address of the index.
    /// A string in `concatenated` can have those of its parts.
    locals: []([]const Value) = &.{},
    types: []const TypeIndex = &.{},
    /// Whether a local value is an address that cannot be null.
    not_null: std.DynamicBitSetUnmanaged = .{},
    /// The variables with references that `local` makes, by the instruction. They are zero
    /// from the start, as a panic can come before the `local`.
    variables: std.AutoHashMapUnmanaged(*const gsir.Instruction, Value) = .empty,
    /// The memory in the stack whose references count. It has to be empty when the
    /// function returns.
    counted: std.ArrayList(struct { address: Value, type: mir.Type }) = .empty,
    /// The concatenations of strings that only another one in the same block
    /// uses, which can then make one string of all parts.
    concatenated: std.DynamicBitSetUnmanaged = .{},
    /// The calls that the function can have to make when it ends, each at most
    /// once. In the order in which the program defers them.
    deferred: std.ArrayList(Deferred) = .empty,
    /// The same before lowering gets to the `defer`.
    slots: std.AutoHashMapUnmanaged(*const gsir.Instruction, Deferred) = .empty,
    /// The address of the first of the records of such calls, if their number
    /// is not known.
    records: ?Value = null,
    /// How many functions make calls for records.
    record_functions: u32 = 0,
    /// Where debuggers find the variables of the source.
    described: std.AutoHashMapUnmanaged(Described, Value) = .empty,
    /// The number of the first value that each block defines.
    firsts: []u32 = &.{},
    /// The instruction that defines each local value. Null for parameters.
    definitions: []?*const gsir.Instruction = &.{},
    /// The values in the new arrays that only an `append` uses, by the number of their
    /// slices. Then there is no array.
    appended: std.AutoHashMapUnmanaged(u32, []const Operand) = .empty,
    /// Blocks that the program never gets to.
    impossible: std.DynamicBitSetUnmanaged = .{},
    /// What would make these arrays.
    skipped: std.AutoHashMapUnmanaged(*const gsir.Instruction, void) = .empty,
    /// The second store of a swap, for which there is nothing left to do.
    swapped: ?*const gsir.Instruction = null,
    /// What goes on after a panic that a deferred call has recovered.
    recover_block: mir.BlockIndex = undefined,
    /// The block that is lowered now.
    block: u32 = 0,
    /// The number that the value of the instruction gets.
    next: u32 = 0,

    const Described = struct { name: gsir.String, pos: gsir.Position, from: gsir.Position, type: TypeIndex, is_address: bool };

    const Deferred = struct {
        in: *const gsir.Instruction,
        /// The address of an `i1`: whether the program got to the `defer`.
        is_set: Value,
        /// Where the values of the captured operands are.
        operands: []const Value,
    };

    /// An instruction without a position gets that of an earlier one, or of the
    /// function, in messages.
    fn moveOn(body: *Body, in: gsir.Instruction) void {
        if (in.pos.file != .none) body.l.pos = in.pos;
    }

    fn lower(body: *Body) Error!void {
        const f = body.f;
        body.firsts = try body.scratch.alloc(u32, f.blocks.len);
        body.types = try f.localTypes(body.scratch, body.l.file);
        var count: u32 = @intCast(body.l.file.typ(f.type).func.params.len + f.free.len);
        for (f.blocks, body.firsts) |block, *first| {
            first.* = count;
            for (block) |in| count += @intFromBool(in.type != .none);
        }
        body.definitions = try body.scratch.alloc(?*const gsir.Instruction, body.types.len);
        @memset(body.definitions, null);
        for (f.blocks, body.firsts) |block, first| {
            var next = first;
            for (block) |*in| if (in.type != .none) {
                body.definitions[next] = in;
                next += 1;
            };
        }
        body.impossible = try .initEmpty(body.scratch, f.blocks.len);
        for (f.blocks) |block| {
            if (body.neverElse(block[block.len - 1].op)) |to| body.impossible.set(@backingInt(to));
        }
        for (f.blocks, 0..) |block, i| for (block) |in| {
            if (body.impossible.isSet(i)) break;
            body.moveOn(in);
            if (isEndless(in.op)) break;
            if (!isSupported(in.op)) return body.l.unsupported("{t}", .{in.op});
        };
        body.locals = try body.scratch.alloc([]const Value, body.types.len);
        body.not_null = try .initEmpty(body.scratch, body.types.len);
        try body.findConcatenated();
        try body.findAppended();

        // The blocks of MIR have the numbers that `blockIndex` gives, and those
        // that lowering adds come after them.
        const functions = &body.l.module.functions;
        for (f.blocks, 0..) |block, i| {
            // `handlePanic` adds it.
            if (i != 0 and i == @backingInt(f.recover)) continue;
            var params: []const mir.Typed = functions.items[@backingInt(body.b.function)].signature.params;
            if (i > 0) {
                const phis = try body.scratch.alloc(TypeIndex, phiCount(block));
                for (phis, block[0..phis.len]) |*t, in| t.* = in.type;
                if (phis.len > 0) body.moveOn(block[0]);
                params = try body.l.typesOf(phis, .borrowed);
            }
            _ = try body.b.addBlock(params);
        }

        // A block that dominates another comes first, so that its values are
        // there. The recover block is not in the order.
        const graph: Graph = try .init(body.scratch, try f.successors(body.scratch));
        for (graph.order) |i| try body.lowerBlock(i);
        try body.handlePanic();
    }

    fn blockIndex(body: *const Body, i: u32) mir.BlockIndex {
        const recover = @backingInt(body.f.recover);
        if (recover != 0 and i == recover) return body.recover_block;
        return @fromBackingInt(if (recover != 0 and i > recover) i - 1 else i);
    }

    fn findConcatenated(body: *Body) Error!void {
        const file = body.l.file;
        body.concatenated = try .initEmpty(body.scratch, body.types.len);
        var used: std.DynamicBitSetUnmanaged = try .initEmpty(body.scratch, body.types.len);
        // The block that has the only use of a value by a concatenation.
        const users = try body.scratch.alloc(?u32, body.types.len);
        @memset(users, null);
        for (body.f.blocks, 0..) |block, i| for (block) |in| {
            const joins = in.op == .add and file.underlying(in.type) == .string;
            var operands: std.ArrayList(Operand) = .empty;
            try in.op.uses(body.scratch, &operands);
            for (operands.items) |operand| {
                if (operand.kind() != .local) continue;
                const local = operand.index();
                users[local] = if (joins and !used.isSet(local)) @intCast(i) else null;
                used.set(local);
            }
        };
        for (body.f.blocks, body.firsts, 0..) |block, first, i| {
            var next = first;
            for (block) |in| {
                if (in.type == .none) continue;
                if (in.op == .add and users[next] == @as(u32, @intCast(i))) body.concatenated.set(next);
                next += 1;
            }
        }
    }

    fn findAppended(body: *Body) Error!void {
        const counts = try body.scratch.alloc(u32, body.types.len);
        @memset(counts, 0);
        var operands: std.ArrayList(Operand) = .empty;
        for (body.f.blocks) |block| for (block) |in| {
            operands.clearRetainingCapacity();
            try in.op.uses(body.scratch, &operands);
            for (operands.items) |operand| if (operand.kind() == .local) {
                counts[operand.index()] += 1;
            };
        };
        for (body.f.blocks) |block| for (block) |*in| {
            if (in.op != .call or in.op.call.callee != .builtin or in.op.call.callee.builtin != .append) continue;
            if (try body.elementsOf(in, block, counts)) |values| try body.appended.put(body.scratch, in.op.call.args[1].index(), values);
        };
    }

    /// The values that the block stores in a new array for the `append`, or null if it
    /// does something else with that.
    fn elementsOf(body: *Body, append_call: *const gsir.Instruction, block: []const gsir.Instruction, counts: []const u32) Error!?[]const Operand {
        const list = append_call.op.call.args[1];
        if (!body.isNew(list) or counts[list.index()] != 1) return null;
        const made = body.definitions[list.index()].?;
        const o = made.op.slice;
        if (o.low != .none or o.high != .none or o.max != .none) return null;
        const new_array = body.definitions[o.x.index()].?;
        if (!isIn(new_array, block)) return null;
        const file = body.l.file;
        const len = file.typ(file.underlying(file.typ(new_array.type).pointer)).array.len;
        // Each element and the slice use the array.
        if (counts[o.x.index()] != len +| 1) return null;
        const values = try body.scratch.alloc(Operand, @intCast(len));
        @memset(values, .none);
        var used: std.ArrayList(*const gsir.Instruction) = .empty;
        for (block[new_array - block.ptr + 1 .. append_call - block.ptr]) |*in| {
            if (in.op != .store or in.op.store.address.kind() != .local) continue;
            const address = in.op.store.address.index();
            const place = body.definitions[address] orelse continue;
            if (place.op != .indexaddr or place.op.indexaddr.x != o.x) continue;
            const i = place.op.indexaddr.index;
            if (i.kind() != .constant or counts[address] != 1) return null;
            const number = switch (file.constants[i.index()].value) {
                .zero => 0,
                .int => |x| std.math.cast(u64, x) orelse return null,
                .uint => |x| x,
                else => return null,
            };
            if (number >= len or values[@intCast(number)] != .none) return null;
            values[@intCast(number)] = in.op.store.value;
            try used.appendSlice(body.scratch, &.{ in, place });
        }
        if (used.items.len != 2 * len) return null;
        try used.appendSlice(body.scratch, &.{ new_array, made });
        for (used.items) |in| try body.skipped.put(body.scratch, in, {});
        return values;
    }

    fn phiCount(block: []const gsir.Instruction) usize {
        return for (block, 0..) |in, i| {
            if (in.op != .phi) break i;
        } else unreachable;
    }

    fn lowerBlock(body: *Body, i: u32) Error!void {
        body.block = i;
        body.b.block = body.blockIndex(i);
        const block = body.f.blocks[i];
        const params = body.l.module.functionAt(body.b.function).blocks.items[@backingInt(body.b.block)].params;
        var next = body.firsts[i];
        if (i == 0) {
            const free = body.f.free;
            const given = if (free.len > 0) params[1..] else params;
            for (given, body.locals[0..given.len]) |*param, *local| local.* = param[0..1];
            const offsets = body.l.layouts.of(body.l.closures.types[body.number]).offsets;
            for (free, body.locals[given.len..][0..free.len], 1..) |variable, *local, field| {
                local.* = try body.one(try body.load(try body.l.typeOf(variable.type), try body.offset(params[0], offsets[field])));
            }
        } else {
            for (params, body.locals[next..][0..params.len]) |*param, *local| local.* = param[0..1];
            next += @intCast(params.len);
        }
        if (i == 0) {
            try body.addVariables();
            try body.addDescribed();
            if (body.l.closures.hasRecords(body.f)) body.records = try body.counting(.ref);
        }
        if (body.impossible.isSet(i)) return body.end(.@"unreachable");
        for (block[phiCount(block)..]) |*in| {
            body.moveOn(in.*);
            body.b.pos = mirPosition(in.pos);
            body.next = next;
            if (isEndless(in.op)) {
                return body.leave(.zgo_block, &.{});
            }
            const values = try body.instruction(in);
            if (in.type == .none) continue;
            body.locals[next] = values;
            if (isNotNull(in.op)) body.not_null.set(next);
            next += 1;
        }
    }

    /// A `select` without cases, which waits forever. go/ssa adds a panic.
    fn isEndless(op: gsir.Op) bool {
        return op == .select and op.select.len == 0;
    }

    /// Where a branch goes if a `select` that waits has chosen none of its cases, which
    /// cannot be. go/ssa compares the index with each case and adds a panic.
    fn neverElse(body: *const Body, op: gsir.Op) ?gsir.Block {
        if (op != .@"if" or op.@"if".cond.kind() != .local) return null;
        const condition = body.definitions[op.@"if".cond.index()] orelse return null;
        if (condition.op != .eql or condition.op.eql.x.kind() != .local or condition.op.eql.y.kind() != .constant) return null;
        const part = body.definitions[condition.op.eql.x.index()] orelse return null;
        if (part.op != .extract or part.op.extract.index != 0) return null;
        const made = body.definitions[part.op.extract.x.index()] orelse return null;
        if (made.op != .select) return null;
        const number = switch (body.l.file.constants[condition.op.eql.y.index()].value) {
            .zero => 0,
            .int => |x| x,
            else => return null,
        };
        return if (number + 1 == made.op.select.len) op.@"if".@"else" else null;
    }

    /// Whether the instruction gives an address that is not null. If it has an
    /// operand that could be null, it panics.
    fn isNotNull(op: gsir.Op) bool {
        return switch (op) {
            .local, .new, .makeclosure, .fieldaddr, .indexaddr => true,
            else => false,
        };
    }

    /// `local` in a loop makes a variable again, and then its old references
    /// have to be released. So there have to be some the first time.
    fn addVariables(body: *Body) Error!void {
        for (body.f.blocks) |block| for (block) |*in| {
            if (in.op != .local) continue;
            const t = try body.l.typeOf(body.l.file.typ(in.type).pointer);
            if (body.l.module.hasReferences(t)) try body.variables.put(body.scratch, in, try body.counting(t));
        };
        // The operands of a deferred call are needed in blocks that other ways
        // lead to as well.
        for (body.f.blocks) |block| for (block) |*in| {
            if (in.op != .@"defer" or body.l.closures.records.contains(in)) continue;
            const captures = try Closures.capturesOf(body.scratch, in);
            const operands = try body.scratch.alloc(Value, captures.len);
            for (operands, captures) |*address, operand| address.* = try body.counting(try body.l.typeOf(body.typeOf(operand)));
            try body.slots.put(body.scratch, in, .{ .in = in, .is_set = try body.zeroed(.i1), .operands = operands });
        };
    }

    /// Makes room for what debuggers show, which is not where the program has it:
    /// a variable can be several values, or none.
    fn addDescribed(body: *Body) Error!void {
        const f = body.f;
        const file = body.l.file;
        for (f.blocks) |block| for (block) |in| {
            const variable = switch (in.op) {
                .debugref, .debugaddr => |variable| variable,
                else => continue,
            };
            const key = body.describedBy(in.op);
            const entry = try body.described.getOrPut(body.scratch, key);
            if (entry.found_existing) continue;
            const t: mir.Type = if (key.is_address) .ref else try body.l.typeOf(key.type);
            entry.value_ptr.* = if (body.isEmpty(key)) try body.stack(t) else try body.zeroed(t);
            const is_everywhere = variable.from.file == .none;
            const parameter = for (f.params, 1..) |name, number| {
                // The function's own variables have other names.
                if (is_everywhere and name == variable.name) break number;
            } else 0;
            const function = body.l.module.functionAt(body.b.function);
            try function.variables.append(body.l.module.arena, .{
                .name = file.string(variable.name),
                .pos = mirPosition(variable.pos),
                .from = mirPosition(variable.from),
                .to = mirPosition(variable.to),
                .type = @backingInt(key.type),
                .parameter = @intCast(parameter),
                .memory = entry.value_ptr.*,
                .is_address = key.is_address,
            });
        };
    }

    /// LLVM 22 crashes if a variable is a constant without a size, so none gets one.
    fn isEmpty(body: *Body, key: Described) bool {
        return !key.is_address and body.l.layouts.of(key.type).size == 0;
    }

    fn describedBy(body: *Body, op: gsir.Op) Described {
        switch (op) {
            inline .debugref, .debugaddr => |variable, tag| {
                const t = body.typeOf(variable.value);
                return .{
                    .name = variable.name,
                    .pos = variable.pos,
                    .from = variable.from,
                    .type = if (tag == .debugaddr) body.l.file.typ(t).pointer else t,
                    .is_address = tag == .debugaddr,
                };
            },
            else => unreachable,
        }
    }

    /// The address of memory in the stack that has the zero value when the
    /// function begins. Only for the entry.
    fn zeroed(body: *Body, t: mir.Type) Error!Value {
        const address = try body.stack(t);
        try body.effect(.{ .store = .{ .value = try body.add(.zero, t), .address = address } });
        return address;
    }

    /// The same for a value whose references count, if it has any.
    fn counting(body: *Body, t: mir.Type) Error!Value {
        const address = try body.zeroed(t);
        if (body.l.module.hasReferences(t)) try body.counted.append(body.scratch, .{ .address = address, .type = t });
        return address;
    }

    fn instruction(body: *Body, in: *const gsir.Instruction) Error![]const Value {
        if (body.skipped.contains(in)) return &.{};
        switch (in.op) {
            .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot => |o| {
                if (body.l.file.underlying(in.type) == .string) return body.concatenation(o);
                return body.one(try body.arithmetic(in.op, in.type, try body.value(o.x), try body.value(o.y)));
            },
            .shl, .shr => |o| return body.one(try body.shift(in.op, in.type, o)),
            .eql, .neq, .lss, .leq, .gtr, .geq => |o| return body.one(try body.comparison(in.op, o)),
            .not => |x| return body.one(try body.add(.{ .xor = .{ .a = try body.value(x), .b = try body.int(.i1, 1) } }, .i1)),
            .neg => |x| return body.one(try body.negated(in.type, try body.value(x))),
            .com => |x| {
                const t = try body.l.typeOf(in.type);
                return body.one(try body.add(.{ .xor = .{ .a = try body.value(x), .b = try body.int(t, -1) } }, t));
            },
            .changetype => |x| {
                _ = try body.l.typeOf(in.type);
                return body.one(try body.value(x));
            },
            .convert => |x| return body.one(try body.conversion(body.typeOf(x), in.type, try body.value(x))),

            .debugref, .debugaddr => |variable| {
                const by = body.describedBy(in.op);
                if (body.isEmpty(by)) return &.{};
                const memory = body.described.get(by).?;
                // It is a copy that does not count as a reference.
                try body.effect(.{ .store = .{ .value = try body.value(variable.value), .address = memory } });
            },
            .local => return body.one(try body.makeLocal(in)),
            .makeclosure => |o| return body.one(try body.makeClosure(o)),
            .new => {
                const t = body.l.file.typ(in.type).pointer;
                _ = try body.l.typeOf(t);
                return body.one(try body.as(try body.new(t), try body.l.typeOf(in.type)));
            },
            .load => |p| return body.one(try body.load(try body.typeAt(p), try body.checked(p))),
            .store => |o| {
                if (body.swapped == in) return &.{};
                const address = try body.checked(o.address);
                if (body.findSwap(in)) |swap| {
                    const other = try body.checked(swap.other);
                    try body.effect(.{ .ref_swap = .{ .a = address, .b = other, .type = body.typed(try body.value(o.value)).type } });
                    body.swapped = swap.second;
                    return &.{};
                }
                try body.store(try body.value(o.value), address);
            },
            .fieldaddr => |o| {
                const base = try body.checked(o.x);
                const file = body.l.file;
                const fields = file.underlying(file.typ(file.underlying(body.typeOf(o.x))).pointer);
                return body.one(try body.as(try body.offset(base, body.l.layouts.of(fields).offsets[o.index]), try body.l.typeOf(in.type)));
            },
            .field => |o| return body.one(try body.partOf(try body.value(o.x), o.index)),
            .indexaddr => |o| return body.one(try body.as(try body.elementAddress(o), try body.l.typeOf(in.type))),
            .index => |o| return body.one(try body.element(o)),
            .slice => |o| return body.one(try body.slice(in.type, o)),
            .slicetoarray => |x| {
                const file = body.l.file;
                const array = file.typ(file.underlying(file.typ(file.underlying(in.type)).pointer)).array;
                const s = try body.value(x);
                try body.check(
                    try body.knownIndex(array.len),
                    .{ .value = try body.partOf(s, 1) },
                    .array_length,
                );
                return body.one(try body.partOf(s, 0));
            },
            .makeslice => |o| {
                const elem = body.l.file.typ(body.l.file.underlying(in.type)).slice;
                const len = (try body.index(o.len)).value;
                const cap = (try body.index(o.cap)).value;
                const first = (try body.callRuntime(.zgo_make_slice, &.{ try body.descriptor(elem, .memory), len, cap }))[0];
                return body.one(try body.makeSlice(in.type, first, len, cap));
            },
            .makechan => |n| {
                const elem = body.l.file.typ(body.l.file.underlying(in.type)).chan.elem;
                _ = try body.l.typeOf(elem);
                return body.callRuntime(.zgo_make_chan, &.{ try body.descriptor(elem, .memory), (try body.index(n)).value });
            },
            .makemap => |n| return body.callRuntime(.zgo_make_map, &.{
                try body.groupOf(in.type),
                if (n == .none) try body.int(.i64, 0) else (try body.index(n)).value,
            }),
            .lookup => |o| return (try body.lookup(o))[0..1],
            .lookupok => |o| return body.lookup(o),
            .mapupdate => |o| {
                const m = try body.value(o.map);
                const key = try body.value(o.key);
                const v = try body.value(o.value);
                const address = (try body.callRuntime(.zgo_map_put, &.{ m, try body.spill(key) }))[0];
                try body.keep(key);
                try body.store(v, address);
                // The address is one in the map.
                try body.keep(m);
            },
            .send => |o| try body.send(o),
            .recv => |c| return (try body.receive(c))[0..1],
            .recvok => |c| return body.receive(c),
            .select, .trysel => |cases| return body.choose(cases, in.op == .select),
            .range => |x| {
                if (body.l.file.underlying(body.typeOf(x)) != .string) return body.rangeMap(try body.value(x));
                const parts = try body.partsOf(try body.value(x));
                const index_address = try body.stack(.i64);
                try body.effect(.{ .store = .{ .value = try body.int(.i64, 0), .address = index_address } });
                return body.scratch.dupe(Value, &.{ parts[0], parts[1], index_address });
            },
            .next => |iterator| {
                const state = body.locals[iterator.index()];
                return if (state.len == 3) body.nextRune(state[0..3].*) else body.nextEntry(state[0..2].*, body.l.file.typ(in.type).tuple);
            },
            .makeinterface => |x| return body.one(try body.makeInterface(in.type, x)),
            .changeinterface => |x| return body.one(try body.changeInterface(in.type, x)),
            .typeassert, .typeassertok => |o| return body.assertion(o, in.op == .typeassertok),

            // A part that is not used can have any type in GSIR.
            .extract => |o| return body.locals[o.x.index()][o.index..][0..1],
            .call => |call| return body.callFunction(call, in.type),
            .@"defer" => try body.deferCall(in),
            .go => try body.goCall(in),
            .rundefers => try body.runDeferred(null),

            .jump => |to| try body.end(.{ .br = .{ .to = try body.edge(to) } }),
            .@"if" => |branch| try body.end(.{ .cond_br = .{
                .condition = try body.value(branch.cond),
                .then = try body.edge(branch.then),
                .@"else" = try body.edge(branch.@"else"),
            } }),
            .@"return" => |operands| {
                const values = try body.valuesOf(operands);
                try body.clearCounted();
                try body.end(.{ .ret = .{ .values = values } });
            },
            .panicrange => |state| {
                try body.leave(.zgo_panic_range, &.{try body.value(state)});
            },
            .panic => |x| try body.leave(.zgo_panic, &try body.partsOf(try body.value(x))),
            else => unreachable,
        }
        return &.{};
    }

    /// Nothing else releases what the variables have.
    fn clearCounted(body: *Body) Allocator.Error!void {
        for (body.counted.items) |memory| {
            try body.effect(.{ .ref_store = .{ .value = try body.add(.zero, memory.type), .address = memory.address } });
        }
    }

    /// Makes what a panic in the function goes on with: the deferred calls that are left, each
    /// of which can recover the panic or start another one, which begins here again.
    fn handlePanic(body: *Body) Error!void {
        const recover = @backingInt(body.f.recover);
        body.b.block = body.b.handler orelse return;
        if (recover != 0) {
            const state = try body.stack(.i64);
            try body.store(try body.int(.i64, 0), state);
            try body.runDeferred(state);
            const is_recovered = try body.add(.{ .ne = .{ .a = try body.load(.i64, state), .b = try body.int(.i64, 0) } }, .i1);
            body.recover_block = try body.b.addBlock(&.{});
            const left = try body.b.addBlock(&.{});
            try body.end(.{ .cond_br = .{ .condition = is_recovered, .then = .{ .block = body.recover_block }, .@"else" = .{ .block = left } } });
            try body.lowerBlock(recover);
            body.b.block = left;
        }
        try body.clearCounted();
        try body.end(.@"resume");
    }

    // Operands

    fn typeOf(body: *Body, operand: Operand) TypeIndex {
        const file = body.l.file;
        const i = operand.index();
        return switch (operand.kind()) {
            .local => body.types[i],
            .constant => file.constants[i].type,
            .global => file.globals[i].type,
            .function => file.functions[i].type,
        };
    }

    fn value(body: *Body, operand: Operand) Error!Value {
        switch (operand.kind()) {
            .local => {
                const values = body.locals[operand.index()];
                std.debug.assert(values.len == 1);
                return values[0];
            },
            .constant => return body.constant(body.l.file.constants[operand.index()]),
            .global => {
                const g = body.l.file.globals[operand.index()];
                const name = try body.l.variable(&g);
                return body.add(.{ .address = .{ .symbol = .{ .name = name } } }, try body.l.typeOf(g.type));
            },
            .function => return body.add(.{ .address = .{ .symbol = .{ .name = try body.l.functionValue(operand.index()) } } }, .ref),
        }
    }

    fn valuesOf(body: *Body, operands: []const Operand) Error![]const Value {
        const values = try body.l.module.arena.alloc(Value, operands.len);
        for (operands, values) |operand, *v| v.* = try body.value(operand);
        return values;
    }

    fn constant(body: *Body, c: gsir.Constant) Error!Value {
        const t = try body.l.typeOf(c.type);
        return switch (c.value) {
            .zero => body.add(.zero, t),
            .bool => |x| body.int(.i1, @intFromBool(x)),
            .int => |x| body.int(t, x),
            // MIR's integers are signed.
            .uint => |x| body.int(t, switch (t) {
                .i8 => @as(i8, @bitCast(@as(u8, @intCast(x)))),
                .i16 => @as(i16, @bitCast(@as(u16, @intCast(x)))),
                .i32 => @as(i32, @bitCast(@as(u32, @intCast(x)))),
                .i64 => @as(i64, @bitCast(x)),
                // An `unsafe.Pointer`.
                .ref => return if (x == 0) body.add(.zero, t) else body.l.unsupported("an address as a constant", .{}),
                else => unreachable,
            }),
            .float => |x| body.float(t, x),
            .complex => |x| body.make(t, &.{ try body.float(body.partType(t), x[0]), try body.float(body.partType(t), x[1]) }),
            .string => |x| {
                const text = body.l.file.string(x);
                if (text.len == 0) return body.add(.zero, t);
                return body.make(t, &.{ try body.add(.{ .bytes = .{ .content = .{ .text = text } } }, .ref), try body.int(.i64, @intCast(text.len)) });
            },
        };
    }

    /// The block, with the values of its phis for the way from here.
    fn edge(body: *Body, to: gsir.Block) Error!mir.Edge {
        const block = body.f.blocks[@backingInt(to)];
        const args = try body.l.module.arena.alloc(Value, phiCount(block));
        for (args, block[0..args.len]) |*arg, in| {
            const from = for (in.op.phi.edges) |e| {
                if (@backingInt(e.block) == body.block) break e.value;
            } else unreachable;
            arg.* = try body.value(from);
        }
        return .{ .block = body.blockIndex(@backingInt(to)), .args = args };
    }

    // Making operations

    /// The references of the result are those of the operands, which keep
    /// their objects alive.
    fn add(body: *Body, op: mir.Op, t: mir.Type) Allocator.Error!Value {
        const kind: mir.Kind = switch (op) {
            .zero, .address, .bytes, .stack => .unmanaged,
            .load => .borrowed,
            .take => .owned,
            else => kind: {
                var uses: std.ArrayList(Value) = .empty;
                try op.uses(body.scratch, &uses);
                break :kind for (uses.items) |v| switch (body.typed(v).kind) {
                    .owned, .borrowed => break .borrowed,
                    .none, .unmanaged => {},
                } else .unmanaged;
            },
        };
        return body.b.addOne(op, body.l.typed(t, kind));
    }

    fn print(body: *Body, args: []const Operand, line: bool) Error!void {
        const item = try body.l.module.aggregateType(.{ .array = .{ .len = @divExact(@sizeOf(abi.PrintItem), 8), .elem = .i64 } });
        const items = try body.stack(try body.l.module.aggregateType(.{ .array = .{ .len = args.len, .elem = item } }));
        const values = try body.scratch.alloc(Value, args.len);
        for (args, values, 0..) |arg, *v, i| {
            v.* = try body.value(arg);
            const what, const words = try body.printed(arg, v.*);
            const address = try body.offset(items, i * @sizeOf(abi.PrintItem));
            try body.effect(.{ .store = .{ .value = try body.int(.i64, @intCast(@backingInt(what))), .address = address } });
            for (words, 0..) |word, k| {
                try body.effect(.{ .store = .{ .value = word, .address = try body.offset(address, @offsetOf(abi.PrintItem, "words") + 8 * k) } });
            }
        }
        _ = try body.callRuntime(.zgo_print, &.{ items, try body.int(.i64, @intCast(args.len)), try body.int(.i32, @intFromBool(line)) });
        for (values) |v| try body.keep(v);
    }

    /// A value for `print`, each part of which fits into a word.
    fn printed(body: *Body, arg: Operand, v: Value) Error!struct { abi.PrintItem.What, []const Value } {
        const file = body.l.file;
        const t = file.underlying(body.typeOf(arg));
        const m = body.typed(v).type;
        if (t == .bool) return .{ .bool, try body.one(try body.add(.{ .zext = .{ .a = v } }, .i64)) };
        if (t.isInteger()) return .{ if (t.isSigned()) .int else .uint, try body.one(try body.resized(v, m, .i64, t.isSigned())) };
        return switch (t) {
            .float32 => .{ .float32, try body.one(v) },
            .float64 => .{ .float64, try body.one(v) },
            .complex64 => .{ .complex64, try body.scratch.dupe(Value, &try body.partsOf(v)) },
            .complex128 => .{ .complex128, try body.scratch.dupe(Value, &try body.partsOf(v)) },
            .string => .{ .string, try body.scratch.dupe(Value, &try body.partsOf(v)) },
            else => switch (file.typ(t).*) {
                .slice => .{ .slice, try body.scratch.dupe(Value, &.{ try body.partOf(v, 0), try body.partOf(v, 1), try body.partOf(v, 2) }) },
                .interface => .{ .interface, try body.scratch.dupe(Value, &try body.partsOf(v)) },
                else => .{ .pointer, try body.one(v) },
            },
        };
    }

    /// Adds an operation without a result.
    fn effect(body: *Body, op: mir.Op) Allocator.Error!void {
        _ = try body.b.add(op, &.{});
    }

    fn typed(body: *const Body, v: Value) mir.Typed {
        return body.l.module.functionAt(body.b.function).typeOf(v);
    }

    fn end(body: *Body, op: mir.Op) Allocator.Error!void {
        return body.b.end(op);
    }

    fn one(body: *Body, v: Value) Allocator.Error![]const Value {
        return body.scratch.dupe(Value, &.{v});
    }

    fn int(body: *Body, t: mir.Type, x: i64) Allocator.Error!Value {
        return body.add(.{ .int = .{ .value = x } }, t);
    }

    fn float(body: *Body, t: mir.Type, x: f64) Allocator.Error!Value {
        const bits: u64 = if (t == .f32) @as(u32, @bitCast(@as(f32, @floatCast(x)))) else @bitCast(x);
        return body.add(.{ .float = .{ .bits = @fromBackingInt(bits) } }, t);
    }

    fn callRuntime(body: *Body, f: Runtime, args: []const Value) Allocator.Error![]const Value {
        return body.b.call(try body.runtimeCall(f, args), f.signature().results);
    }

    /// Ends the block with a function that does not return.
    fn leave(body: *Body, f: Runtime, args: []const Value) Allocator.Error!void {
        return body.b.leave(try body.runtimeCall(f, args));
    }

    fn runtimeCall(body: *Body, f: Runtime, args: []const Value) Allocator.Error!mir.Op {
        return .{ .call = .{ .function = try body.l.runtimeFunction(f), .args = try body.l.module.arena.dupe(Value, args) } };
    }

    /// Goes on in a new block, unless the condition holds. Then it calls a function of
    /// the runtime that does not return.
    fn failIf(body: *Body, condition: Value, f: Runtime, args: []const Value) Allocator.Error!void {
        return Lowering.leaveIf(&body.b, condition, try body.runtimeCall(f, args));
    }

    // Memory

    /// What a pointer points to.
    fn typeAt(body: *Body, p: Operand) Error!mir.Type {
        const file = body.l.file;
        return body.l.typeOf(file.typ(file.underlying(body.typeOf(p))).pointer);
    }

    /// An address that is not null.
    fn checked(body: *Body, p: Operand) Error!Value {
        const v = try body.value(p);
        const made = body.beforeConversions(p);
        if (made.kind() == .global or made.kind() == .function or (made.kind() == .local and body.not_null.isSet(made.index()))) return v;
        // `unsafe.Add` makes a small address of nil, and gc panics for those below 4096.
        const is_nil = if (body.l.file.underlying(body.typeOf(made)) == .unsafe_pointer)
            try body.add(.{ .ult = .{ .a = try body.add(.{ .ptrtoint = .{ .a = v } }, .i64), .b = try body.int(.i64, 4096) } }, .i1)
        else
            try body.add(.{ .eq = .{ .a = v, .b = try body.add(.zero, body.typed(v).type) } }, .i1);
        try body.failIf(is_nil, .zgo_panic_nil, &.{});
        return v;
    }

    /// The pointer of which conversions have made this one.
    fn beforeConversions(body: *Body, p: Operand) Operand {
        var made = p;
        while (made.kind() == .local) {
            const in = body.definitions[made.index()] orelse break;
            const x = switch (in.op) {
                .changetype, .convert => |x| x,
                else => break,
            };
            const t = body.l.file.underlying(body.typeOf(x));
            if (t != .unsafe_pointer and body.l.file.typ(t).* != .pointer) break;
            made = x;
        }
        return made;
    }

    /// An address of this type. A `ptr` is one outside of the heap, such as a
    /// pointer to a `sys.NotInHeap`. A part of that can have a type whose
    /// pointers are references.
    fn as(body: *Body, address: Value, t: mir.Type) Error!Value {
        if (body.typed(address).type != t) return body.l.unsupported("a pointer into something outside of the heap", .{});
        return address;
    }

    fn stack(body: *Body, t: mir.Type) Allocator.Error!Value {
        return body.add(.{ .stack = .{ .type = t } }, .ref);
    }

    fn makeLocal(body: *Body, in: *const gsir.Instruction) Error!Value {
        const t = try body.l.typeOf(body.l.file.typ(in.type).pointer);
        if (body.variables.get(in)) |variable| {
            if (body.block == 0) return variable;
            try body.effect(.{ .ref_store = .{ .value = try body.add(.zero, t), .address = variable } });
            return variable;
        }
        return body.counting(t);
    }

    /// The address of a new object.
    fn new(body: *Body, t: TypeIndex) Allocator.Error!Value {
        // The type has values in MIR, as something is stored in the object or loaded from it.
        return body.newObject(try body.descriptorOf(t, .memory), body.l.types[@backingInt(t)].?);
    }

    fn newObject(body: *Body, type_descriptor: mir.Symbol, t: mir.Type) Allocator.Error!Value {
        const site = body.l.sites;
        body.l.sites += 1;
        return body.b.addOne(.{ .alloc = .{ .descriptor = type_descriptor, .type = t, .count = try body.int(.i64, 1), .site = site } }, .{ .type = .ref, .kind = .owned });
    }

    /// The address of memory with this value. It does not count the references, so
    /// `keep` has to follow the last use of the memory.
    fn spill(body: *Body, v: Value) Allocator.Error!Value {
        const address = try body.stack(body.typed(v).type);
        try body.effect(.{ .store = .{ .value = v, .address = address } });
        return address;
    }

    // Maps

    fn groupOf(body: *Body, map: TypeIndex) Allocator.Error!Value {
        return body.descriptor(body.l.file.underlying(map), .map_group);
    }

    /// The element for a key, or zero, and whether the map has it.
    fn lookup(body: *Body, o: gsir.Op.Index) Error![]const Value {
        const l = body.l;
        const t = try l.typeOf(l.file.typ(l.file.underlying(body.typeOf(o.x))).map.elem);
        const m = try body.value(o.x);
        const key = try body.value(o.index);
        const address = (try body.callRuntime(.zgo_map_find, &.{ try body.groupOf(body.typeOf(o.x)), m, try body.spill(key) }))[0];
        try body.keep(key);
        const ok = try body.add(.{ .ne = .{ .a = address, .b = try body.add(.zero, .ptr) } }, .i1);
        const v = try body.loadIf(ok, t, address);
        // The element is there only as long as the map.
        try body.keep(m);
        return body.scratch.dupe(Value, &.{ v, ok });
    }

    /// What is at the address, or zero if the condition does not hold.
    fn loadIf(body: *Body, condition: Value, t: mir.Type, address: Value) Allocator.Error!Value {
        const here = body.b.block;
        const found = try body.b.startBlock(&.{});
        const v = try body.load(t, address);
        const next = try body.b.addBlock(&.{body.l.typed(t, .owned)});
        try body.end(.{ .br = .{ .to = try body.edgeWith(next, v) } });
        body.b.block = here;
        const zero = try body.add(.zero, t);
        try body.end(.{ .cond_br = .{ .condition = condition, .then = .{ .block = found }, .@"else" = try body.edgeWith(next, zero) } });
        body.b.block = next;
        return body.b.param(0);
    }

    /// The map and the state of the loop.
    fn rangeMap(body: *Body, m: Value) Error![]const Value {
        const l = body.l;
        const t = try l.module.aggregateType(.{ .@"struct" = &.{ .ref, .i64, .i64, .i64, .i64 } });
        comptime std.debug.assert(@sizeOf(abi.MapIterator) == 5 * abi.word and @offsetOf(abi.MapIterator, "groups") == 0);
        const it = try body.newObject(.{ .name = abi.MapIterator.symbol }, t);
        _ = try body.callRuntime(.zgo_map_range, &.{ m, it });
        return body.scratch.dupe(Value, &.{ m, it });
    }

    /// Whether there is another entry in the map, its key and its element.
    fn nextEntry(body: *Body, state: [2]Value, parts: []const TypeIndex) Error![]const Value {
        const addresses = try body.callRuntime(.zgo_map_next, &state);
        const ok = try body.add(.{ .ne = .{ .a = addresses[0], .b = try body.add(.zero, .ptr) } }, .i1);
        const values = try body.scratch.alloc(Value, 3);
        values[0] = ok;
        for (values[1..], parts[1..], addresses) |*v, part, address| {
            v.* = if (part == .none) ok else try body.loadIf(ok, try body.l.typeOf(part), address);
        }
        // The addresses are in the groups that one of these has.
        for (state) |v| try body.keep(v);
        return values;
    }

    /// The channel takes the value from memory.
    fn send(body: *Body, o: gsir.Op.Send) Error!void {
        const c = try body.value(o.chan);
        const v = try body.value(o.value);
        const address = try body.stack(body.typed(v).type);
        try body.effect(if (body.typed(v).kind == .none) .{ .store = .{ .value = v, .address = address } } else .{ .put = .{ .value = v, .address = address } });
        _ = try body.callRuntime(.zgo_send, &.{ c, address });
    }

    /// The value, and whether something has sent it.
    fn receive(body: *Body, channel: Operand) Error![]const Value {
        const file = body.l.file;
        const t = try body.l.typeOf(file.typ(file.underlying(body.typeOf(channel))).chan.elem);
        const address = try body.stack(t);
        const was_sent = (try body.callRuntime(.zgo_receive, &.{ try body.value(channel), address }))[0];
        return body.scratch.dupe(Value, &.{ try body.received(t, address), try body.add(.{ .trunc = .{ .a = was_sent } }, .i1) });
    }

    /// A value that the runtime has put into memory.
    fn received(body: *Body, t: mir.Type, address: Value) Allocator.Error!Value {
        return body.add(if (body.l.module.hasReferences(t)) .{ .take = .{ .address = address } } else .{ .load = .{ .address = address } }, t);
    }

    /// The index of the case, whether it received a value that was sent, and the values.
    fn choose(body: *Body, cases: []const gsir.Op.Case, waits: bool) Error![]const Value {
        const file = body.l.file;
        const size = @sizeOf(abi.SelectCase);
        const item = try body.l.module.aggregateType(.{ .array = .{ .len = @divExact(size, 8), .elem = .i64 } });
        const all = try body.stack(try body.l.module.aggregateType(.{ .array = .{ .len = cases.len, .elem = item } }));
        var kept: std.ArrayList(Value) = .empty;
        const Place = struct { type: mir.Type, address: Value };
        var places: std.ArrayList(Place) = .empty;
        for (cases, 0..) |case, i| {
            const operand = switch (case) {
                .recv => |c| c,
                .send => |o| o.chan,
            };
            const c = try body.value(operand);
            try kept.append(body.scratch, c);
            const address = switch (case) {
                .recv => address: {
                    const t = try body.l.typeOf(file.typ(file.underlying(body.typeOf(operand))).chan.elem);
                    // That is what the cases have that are not chosen.
                    const address = try body.spill(try body.add(.zero, t));
                    try places.append(body.scratch, .{ .type = t, .address = address });
                    break :address address;
                },
                .send => |o| address: {
                    const v = try body.value(o.value);
                    try kept.append(body.scratch, v);
                    break :address try body.spill(v);
                },
            };
            const to = try body.offset(all, i * size);
            try body.effect(.{ .store = .{ .value = c, .address = try body.offset(to, @offsetOf(abi.SelectCase, "channel")) } });
            try body.effect(.{ .store = .{ .value = address, .address = try body.offset(to, @offsetOf(abi.SelectCase, "value")) } });
            try body.effect(.{ .store = .{ .value = try body.int(.i64, @intFromBool(case == .send)), .address = try body.offset(to, @offsetOf(abi.SelectCase, "sends")) } });
        }
        const chosen = try body.callRuntime(.zgo_select, &.{ all, try body.int(.i64, @intCast(cases.len)), try body.int(.i32, @intFromBool(waits)) });
        for (kept.items) |v| try body.keep(v);
        const results = try body.scratch.alloc(Value, 2 + places.items.len);
        results[0] = chosen[0];
        results[1] = try body.add(.{ .trunc = .{ .a = chosen[1] } }, .i1);
        for (results[2..], places.items) |*result, place| result.* = try body.received(place.type, place.address);
        return results;
    }

    /// Keeps the objects of a value alive until here.
    fn keep(body: *Body, v: Value) Allocator.Error!void {
        switch (body.typed(v).kind) {
            .none, .unmanaged => {},
            .owned, .borrowed => try body.effect(.{ .keep = .{ .a = v } }),
        }
    }

    fn load(body: *Body, t: mir.Type, address: Value) Allocator.Error!Value {
        return body.add(.{ .load = .{ .address = address } }, t);
    }

    fn store(body: *Body, v: Value, address: Value) Allocator.Error!void {
        const has_references = body.typed(v).kind != .none;
        try body.effect(if (has_references) .{ .ref_store = .{ .value = v, .address = address } } else .{ .store = .{ .value = v, .address = address } });
    }

    /// The second store of `*p, *q = *q, *p` and the address `q`, if `in` is the
    /// first one. References that only change their places need no counts. The
    /// addresses are computed again for each use, so they are other values.
    fn findSwap(body: *Body, in: *const gsir.Instruction) ?struct { second: *const gsir.Instruction, other: Operand } {
        const first = in.op.store;
        const loaded = body.loadedBy(first.value) orelse return null;
        if (body.typed(body.locals[first.value.index()][0]).kind == .none) return null;
        const block = body.f.blocks[body.block];
        const i = in - block.ptr;
        // Between the two can be the address of the second one.
        const second = for (block[i + 1 ..]) |*next| {
            if (next.op == .store) break next;
            if (!isPure(next.op)) return null;
        } else return null;
        const previous = body.loadedBy(second.op.store.value) orelse return null;
        // From here on nothing changes memory.
        var start = i;
        while (start > 0 and (isPure(block[start - 1].op) or block[start - 1].op == .load)) start -= 1;
        const quiet = block[start..i];
        if (!isIn(loaded, quiet) or !isIn(previous, quiet)) return null;
        if (!body.areSame(first.address, previous.op.load, quiet, 8) or !body.areSame(second.op.store.address, loaded.op.load, quiet, 8)) return null;
        // The first one stays if the program panics between them, so that must not
        // happen: everything there has to have been done before.
        for (block[i + 1 .. second - block.ptr]) |*between| {
            if (between.op == .debugref or between.op == .debugaddr) continue;
            for (quiet) |*before| {
                if (body.haveSameResult(before, between, quiet, 8)) break;
            } else return null;
        }
        return .{ .second = second, .other = loaded.op.load };
    }

    fn loadedBy(body: *const Body, operand: Operand) ?*const gsir.Instruction {
        if (operand.kind() != .local) return null;
        const in = body.definitions[operand.index()] orelse return null;
        return if (in.op == .load) in else null;
    }

    fn isIn(in: *const gsir.Instruction, instructions: []const gsir.Instruction) bool {
        const address = @intFromPtr(in);
        return address >= @intFromPtr(instructions.ptr) and address < @intFromPtr(instructions.ptr + instructions.len);
    }

    /// Whether the instruction gives the same for the same operands, and changes
    /// nothing.
    fn isPure(op: gsir.Op) bool {
        return switch (op) {
            .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot, .shl, .shr, .neg, .com => true,
            .changetype, .fieldaddr, .field, .indexaddr, .index, .extract, .debugref, .debugaddr => true,
            else => false,
        };
    }

    /// Whether two operands have the same value for sure. Memory does not change
    /// in `quiet`.
    fn areSame(body: *const Body, a: Operand, b: Operand, quiet: []const gsir.Instruction, depth: u32) bool {
        if (a == b) return true;
        if (depth == 0 or a.kind() != .local or b.kind() != .local) return false;
        const x = body.definitions[a.index()] orelse return false;
        const y = body.definitions[b.index()] orelse return false;
        return body.haveSameResult(x, y, quiet, depth - 1);
    }

    fn haveSameResult(body: *const Body, x: *const gsir.Instruction, y: *const gsir.Instruction, quiet: []const gsir.Instruction, depth: u32) bool {
        if (x.op == .load) {
            if (!isIn(x, quiet) or !isIn(y, quiet)) return false;
        } else if (!isPure(x.op)) return false;
        switch (x.op) {
            inline else => |payload, tag| {
                if (y.op != tag) return false;
                const other = @field(y.op, @tagName(tag));
                switch (@TypeOf(payload)) {
                    Operand => return body.areSame(payload, other, quiet, depth),
                    gsir.Op.Binary => return body.areSame(payload.x, other.x, quiet, depth) and body.areSame(payload.y, other.y, quiet, depth),
                    gsir.Op.Index => return body.areSame(payload.x, other.x, quiet, depth) and body.areSame(payload.index, other.index, quiet, depth),
                    gsir.Op.Member => return payload.index == other.index and body.areSame(payload.x, other.x, quiet, depth),
                    else => return false,
                }
            },
        }
    }

    fn offset(body: *Body, base: Value, bytes: u64) Allocator.Error!Value {
        if (bytes == 0) return base;
        return body.offsetBy(base, try body.int(.i64, @bitCast(bytes)));
    }

    fn offsetBy(body: *Body, base: Value, bytes: Value) Allocator.Error!Value {
        return body.add(.{ .offset = .{ .base = base, .bytes = bytes } }, body.typed(base).type);
    }

    /// Part of a struct or an array.
    fn partOf(body: *Body, v: Value, i: u32) Allocator.Error!Value {
        const t: mir.Type = switch (body.l.module.aggregateOf(body.typed(v).type).?) {
            .@"struct" => |parts| parts[i],
            .array => |array| array.elem,
        };
        return body.add(.{ .extract = .{ .aggregate = v, .index = i } }, t);
    }

    fn make(body: *Body, t: mir.Type, parts: []const Value) Allocator.Error!Value {
        return body.add(.{ .make = .{ .parts = try body.l.module.arena.dupe(Value, parts) } }, t);
    }

    // Slices, strings and arrays

    /// An `i64` with an index or a length.
    const Index = struct {
        value: Value,
        /// If it is known here, and not negative.
        known: ?u64 = null,
        signed: bool = true,
    };

    fn index(body: *Body, operand: Operand) Error!Index {
        const t = body.l.file.underlying(body.typeOf(operand));
        const signed = t.isSigned();
        return .{
            .value = try body.resized(try body.value(operand), try body.l.typeOf(t), .i64, signed),
            .known = if (operand.kind() != .constant) null else switch (body.l.file.constants[operand.index()].value) {
                .zero => 0,
                .int => |x| std.math.cast(u64, x),
                .uint => |x| x,
                else => unreachable,
            },
            .signed = signed,
        };
    }

    fn knownIndex(body: *Body, x: u64) Allocator.Error!Index {
        return .{ .value = try body.int(.i64, @bitCast(x)), .known = x };
    }

    /// Panics unless `x` is below the limit, or not above it if it is not the
    /// index of an element. The limit is not negative, so the comparison
    /// without a sign finds a negative `x` too.
    fn check(body: *Body, x: Index, limit: Index, of: @FieldType(abi.BoundsCheck, "of")) Allocator.Error!void {
        if (x.known) |a| {
            if (a == 0 and of != .index) return;
            if (limit.known) |b| if (a < b or (a == b and of != .index)) return;
        }
        const o: mir.Op.Binary = .{ .a = x.value, .b = limit.value };
        const code: u32 = @bitCast(abi.BoundsCheck{ .of = of, .signed = x.signed });
        try body.failIf(
            try body.add(if (of == .index) .{ .uge = o } else .{ .ugt = o }, .i1),
            .zgo_panic_bounds,
            &.{ x.value, limit.value, try body.int(.i32, code) },
        );
    }

    /// The address of the elements of a slice or an array, their number and
    /// type.
    fn elements(body: *Body, x: Operand) Error!struct { address: Value, len: Index, elem: TypeIndex } {
        const file = body.l.file;
        switch (file.typ(file.underlying(body.typeOf(x))).*) {
            .slice => |elem| {
                const s = try body.value(x);
                return .{ .address = try body.partOf(s, 0), .len = .{ .value = try body.partOf(s, 1) }, .elem = elem };
            },
            .pointer => |t| {
                const array = file.typ(file.underlying(t)).array;
                return .{ .address = try body.checked(x), .len = try body.knownIndex(array.len), .elem = array.elem };
            },
            else => unreachable,
        }
    }

    fn elementAddress(body: *Body, o: gsir.Op.Index) Error!Value {
        const all = try body.elements(o.x);
        const i = try body.index(o.index);
        try body.check(i, all.len, .index);
        return body.at(all.address, i, all.elem);
    }

    /// The address of an element.
    fn at(body: *Body, address: Value, i: Index, elem: TypeIndex) Allocator.Error!Value {
        const size = body.l.layouts.of(elem).size;
        if (i.known) |known| return body.offset(address, known *% size);
        return body.offsetBy(address, try body.add(.{ .mul = .{ .a = i.value, .b = try body.int(.i64, @intCast(size)) } }, .i64));
    }

    /// An element of an array, or a byte of a string.
    fn element(body: *Body, o: gsir.Op.Index) Error!Value {
        const file = body.l.file;
        const t = file.underlying(body.typeOf(o.x));
        const x = try body.value(o.x);
        const i = try body.index(o.index);
        if (t == .string) {
            try body.check(i, .{ .value = try body.partOf(x, 1) }, .index);
            return body.load(.i8, try body.offsetBy(try body.partOf(x, 0), i.value));
        }
        const array = file.typ(t).array;
        try body.check(i, try body.knownIndex(array.len), .index);
        // Only memory has parts with a number that is not known here.
        const result = try body.load(try body.l.typeOf(array.elem), try body.at(try body.spill(x), i, array.elem));
        try body.keep(x);
        return result;
    }

    fn slice(body: *Body, result: TypeIndex, o: gsir.Op.Slice) Error!Value {
        const file = body.l.file;
        const m = try body.l.typeOf(result);
        const is_string = file.underlying(body.typeOf(o.x)) == .string;
        const is_slice = !is_string and file.typ(file.underlying(body.typeOf(o.x))).* == .slice;
        var address: Value = undefined;
        var len: Index = undefined;
        var size: u64 = 1;
        if (is_string) {
            const x = try body.value(o.x);
            address = try body.partOf(x, 0);
            len = .{ .value = try body.partOf(x, 1) };
        } else {
            const all = try body.elements(o.x);
            address = all.address;
            len = all.len;
            size = body.l.layouts.of(all.elem).size;
        }
        const cap: Index = if (is_slice) .{ .value = try body.partOf(try body.value(o.x), 2) } else len;

        // In the order of stock Go, so that each limit is in range itself.
        const max = if (o.max == .none) cap else max: {
            const max = try body.index(o.max);
            try body.check(max, cap, if (is_slice) .max_capacity else .max_length);
            break :max max;
        };
        const high = if (o.high == .none) len else high: {
            const high = try body.index(o.high);
            try body.check(high, max, if (o.max != .none) .high_max else if (is_slice) .high_capacity else .high_length);
            break :high high;
        };
        const low = if (o.low == .none) try body.knownIndex(0) else low: {
            const low = try body.index(o.low);
            try body.check(low, high, if (o.max != .none) .low_high else .low);
            break :low low;
        };

        address = try body.as(address, body.l.module.aggregateOf(m).?.@"struct"[0]);
        const from_start = low.known == 0;
        const new_len = if (from_start) high.value else try body.difference(high.value, low.value);
        const new_cap = if (is_string) new_len else if (from_start) max.value else try body.difference(max.value, low.value);
        if (!from_start) {
            // The end of an object can be the start of another one, and the
            // new slice would keep that alive.
            const is_empty = try body.add(.{ .eq = .{ .a = new_cap, .b = try body.int(.i64, 0) } }, .i1);
            const bytes = try body.add(.{ .mul = .{ .a = low.value, .b = try body.int(.i64, @intCast(size)) } }, .i64);
            address = try body.offsetBy(address, try body.add(.{ .select = .{ .condition = is_empty, .then = try body.int(.i64, 0), .@"else" = bytes } }, .i64));
        }
        return body.make(m, if (is_string) &.{ address, new_len } else &.{ address, new_len, new_cap });
    }

    fn difference(body: *Body, x: Value, y: Value) Allocator.Error!Value {
        return body.add(.{ .sub = .{ .a = x, .b = y } }, .i64);
    }

    fn makeSlice(body: *Body, t: TypeIndex, address: Value, len: Value, cap: Value) Error!Value {
        const m = try body.l.typeOf(t);
        return body.make(m, &.{ try body.as(address, body.partType(m)), len, cap });
    }

    const slice_parts = [_]mir.Typed{ .{ .type = .ref, .kind = .owned }, .{ .type = .i64 }, .{ .type = .i64 } };

    /// Whether this is a slice of a new object.
    fn isNew(body: *const Body, operand: Operand) bool {
        if (operand.kind() != .local) return false;
        const in = body.definitions[operand.index()] orelse return false;
        if (in.op != .slice or in.op.slice.x.kind() != .local) return false;
        const from = body.definitions[in.op.slice.x.index()] orelse return false;
        return from.op == .new;
    }

    /// `append(x, y)`. `y` can be a string.
    fn append(body: *Body, t: TypeIndex, x: Value, operand: Operand) Error!Value {
        const elem = body.l.file.typ(body.l.file.underlying(t)).slice;
        // If nothing else uses `x`, its reference moves to the result.
        const old, const len, const cap = (try body.b.add(.{ .unpack = .{ .aggregate = x } }, &slice_parts))[0..3].*;
        const appended = if (operand.kind() == .local) body.appended.get(operand.index()) else null;
        const count = if (appended) |values| try body.int(.i64, @intCast(values.len)) else try body.partOf(try body.value(operand), 1);
        const new_len = try body.add(.{ .add = .{ .a = len, .b = count } }, .i64);

        const here = body.b.block;
        // The sum is negative if it is too large.
        const is_full = try body.add(.{ .ugt = .{ .a = new_len, .b = cap } }, .i1);
        const full = try body.b.startBlock(&.{});
        const grown = try body.callRuntime(.zgo_grow, &.{ try body.descriptor(elem, .memory), old, len, cap, count });
        const next = try body.b.addBlock(&.{ .{ .type = .ref, .kind = .owned }, .{ .type = .i64 } });
        try body.end(.{ .br = .{ .to = .{ .block = next, .args = grown } } });
        body.b.block = here;
        try body.end(.{ .cond_br = .{
            .condition = is_full,
            .then = .{ .block = full },
            .@"else" = .{ .block = next, .args = try body.l.module.arena.dupe(Value, &.{ old, cap }) },
        } });
        body.b.block = next;

        const address = body.b.param(0);
        const new_cap = body.b.param(1);
        const to = try body.at(address, .{ .value = len }, elem);
        if (appended) |values| {
            const size = body.l.layouts.of(elem).size;
            // Behind the old elements can be others.
            for (values, 0..) |v, i| try body.store(try body.value(v), try body.offset(to, i * size));
            return body.makeSlice(t, address, new_len, new_cap);
        }
        const y = try body.value(operand);
        if (body.isNew(operand) and body.l.layouts.of(elem).pointer_bytes > 0) {
            // Such as the array that a call makes for `...`. It has no other use, so
            // its elements move.
            const from = (try body.b.add(.{ .unpack = .{ .aggregate = y } }, &slice_parts))[0];
            _ = try body.callRuntime(.zgo_move, &.{ try body.descriptor(elem, .memory), try body.as(to, .ref), from, count });
        } else try body.copy(elem, to, try body.partOf(y, 0), count);
        return body.makeSlice(t, address, new_len, new_cap);
    }

    /// Copies elements to memory that has such elements.
    fn copy(body: *Body, elem: TypeIndex, to: Value, from: Value, count: Value) Error!void {
        const of = body.l.layouts.of(elem);
        if (of.size == 0) return;
        if (of.pointer_bytes > 0) {
            _ = try body.callRuntime(.zgo_copy, &.{ try body.descriptor(elem, .memory), try body.as(to, .ref), try body.as(from, .ref), count });
        } else {
            try body.effect(.{ .move = .{ .to = to, .from = from, .bytes = try body.bytesOf(count, elem) } });
        }
    }

    fn bytesOf(body: *Body, count: Value, elem: TypeIndex) Allocator.Error!Value {
        const size = body.l.layouts.of(elem).size;
        return body.add(.{ .mul = .{ .a = count, .b = try body.int(.i64, @intCast(size)) } }, .i64);
    }

    /// `clear(x)` of a slice.
    fn clear(body: *Body, elem: TypeIndex, x: Value) Error!void {
        const of = body.l.layouts.of(elem);
        const address = try body.partOf(x, 0);
        const count = try body.partOf(x, 1);
        if (of.pointer_bytes > 0) {
            _ = try body.callRuntime(.zgo_clear, &.{ try body.descriptor(elem, .memory), try body.as(address, .ref), count });
        } else {
            try body.effect(.{ .clear = .{ .address = address, .bytes = try body.bytesOf(count, elem) } });
        }
    }

    // Strings

    /// `x + y`. If only another concatenation uses the result, this gives the
    /// parts.
    fn concatenation(body: *Body, o: gsir.Op.Binary) Error![]const Value {
        // So that a long chain does not have all numbers of parts.
        const max_parts = 64;
        var parts: std.ArrayList(Value) = .empty;
        for ([_]Operand{ o.x, o.y }) |operand| {
            const is_part = operand.kind() == .local and body.concatenated.isSet(operand.index());
            if (is_part) try parts.appendSlice(body.scratch, body.locals[operand.index()]) else try parts.append(body.scratch, try body.value(operand));
        }
        if (body.concatenated.isSet(body.next) and parts.items.len < max_parts) return parts.items;

        const string = body.l.types[@backingInt(TypeIndex.string)].?;
        const all = try body.stack(try body.l.module.aggregateType(.{ .array = .{ .len = parts.items.len, .elem = string } }));
        for (parts.items, 0..) |part, i| {
            try body.effect(.{ .store = .{ .value = part, .address = try body.offset(all, i * @sizeOf(abi.String)) } });
        }
        const result = try body.callRuntime(.zgo_concat, &.{ all, try body.int(.i64, @intCast(parts.items.len)) });
        for (parts.items) |part| try body.keep(part);
        return body.one(try body.make(string, result));
    }

    /// Whether there is another character in a string, its index and itself.
    fn nextRune(body: *Body, iterator: [3]Value) Allocator.Error![]const Value {
        const string, const len, const index_address = iterator;
        const i = try body.load(.i64, index_address);
        const ok = try body.add(.{ .ult = .{ .a = i, .b = len } }, .i1);
        const here = body.b.block;

        const found = try body.b.startBlock(&.{});
        const byte = try body.load(.i8, try body.offsetBy(string, i));
        const is_ascii = try body.add(.{ .sge = .{ .a = byte, .b = try body.int(.i8, 0) } }, .i1);
        const behind = try body.add(.{ .add = .{ .a = i, .b = try body.int(.i64, 1) } }, .i64);
        const ascii = try body.add(.{ .zext = .{ .a = byte } }, .i32);
        const several = try body.b.startBlock(&.{});
        const decoded = try body.callRuntime(.zgo_decode_rune, &.{ string, len, i });
        // The character, and the index of the next one.
        const next = try body.b.addBlock(&.{ .{ .type = .i32 }, .{ .type = .i64 } });
        try body.end(.{ .br = .{ .to = .{ .block = next, .args = decoded } } });
        body.b.block = found;
        try body.end(.{ .cond_br = .{
            .condition = is_ascii,
            .then = .{ .block = next, .args = try body.l.module.arena.dupe(Value, &.{ ascii, behind }) },
            .@"else" = .{ .block = several },
        } });

        body.b.block = here;
        const zero = try body.int(.i32, 0);
        try body.end(.{ .cond_br = .{
            .condition = ok,
            .then = .{ .block = found },
            .@"else" = .{ .block = next, .args = try body.l.module.arena.dupe(Value, &.{ zero, i }) },
        } });
        body.b.block = next;
        try body.effect(.{ .store = .{ .value = body.b.param(1), .address = index_address } });
        return body.scratch.dupe(Value, &.{ ok, i, body.b.param(0) });
    }

    // Interfaces

    /// The address of the descriptor of a type.
    fn descriptor(body: *Body, t: TypeIndex, use: symbols.Descriptor.Use) Allocator.Error!Value {
        return body.add(.{ .address = .{ .symbol = try body.descriptorOf(t, use) } }, .ptr);
    }

    fn descriptorOf(body: *Body, t: TypeIndex, use: symbols.Descriptor.Use) Allocator.Error!mir.Symbol {
        const l = body.l;
        const wanted: symbols.Descriptor = .{ .type = t, .use = use };
        try l.descriptors.put(l.module.arena, wanted, {});
        return .{ .name = try l.symbols.descriptor(l.module.arena, wanted) };
    }

    fn methodsOf(body: *Body, interface: TypeIndex) []const gsir.Type.Method {
        const file = body.l.file;
        return file.typ(file.underlying(interface)).interface;
    }

    fn makeInterface(body: *Body, to: TypeIndex, x: Operand) Error!Value {
        const l = body.l;
        const from = body.typeOf(x);
        const table = if (body.methodsOf(to).len == 0) try body.descriptor(from, .identity) else table: {
            const itab: symbols.Itab = .{ .interface = to, .type = from };
            try l.itabs.put(l.module.arena, itab, {});
            break :table try body.add(.{ .address = .{ .symbol = .{ .name = try l.symbols.itab(l.module.arena, itab) } } }, .ptr);
        };
        return body.make(try l.typeOf(to), &.{ table, try body.toWord(from, x) });
    }

    /// The word that an interface has for a value: the reference in it, or the
    /// address of an object with the value.
    fn toWord(body: *Body, t: TypeIndex, x: Operand) Error!Value {
        const l = body.l;
        if (x.kind() == .constant) {
            if (try l.constantData(l.file.constants[x.index()])) |name| {
                return body.add(.{ .address = .{ .symbol = .{ .name = name } } }, .ref);
            }
        }
        const v = try body.value(x);
        if (l.layouts.of(t).isDirect()) return body.inside(v);
        const object = try body.new(t);
        try body.store(v, object);
        return object;
    }

    /// The value of the type `t` for which an interface has the word `data`.
    fn fromWord(body: *Body, t: TypeIndex, data: Value) Error!Value {
        const m = try body.l.typeOf(t);
        return if (body.l.layouts.of(t).isDirect()) body.around(m, data) else body.load(m, data);
    }

    fn changeInterface(body: *Body, to: TypeIndex, x: Operand) Error!Value {
        const from = body.typeOf(x);
        const v = try body.value(x);
        const dynamic = try body.dynamicType(from, v);
        const table = if (body.methodsOf(to).len == 0) dynamic else try body.findTable(to, dynamic);
        return body.make(try body.l.typeOf(to), &.{ table, try body.partOf(v, 1) });
    }

    /// The `abi.Itab` of a type for an interface with methods. Null if the
    /// type is, or if it does not have the methods.
    fn findTable(body: *Body, interface: TypeIndex, dynamic: Value) Error!Value {
        return (try body.callRuntime(.zgo_itab, &.{ try body.descriptor(interface, .identity), dynamic }))[0];
    }

    fn callMethod(body: *Body, invoke: gsir.Op.Invoke, args: []const Operand) Error![]const Value {
        const l = body.l;
        const method = body.methodsOf(body.typeOf(invoke.value))[invoke.method];
        try body.checkInterface(invoke.value);
        const table, const data = try body.partsOf(try body.value(invoke.value));
        // The function gets the word as other functions get a closure object.
        const signature = try l.closureSignature(l.file.typ(method.type).func);
        const all = try std.mem.concat(l.module.arena, Value, &.{ &.{data}, try body.valuesOf(args) });
        const code = try body.load(.ptr, try body.offset(table, abi.Itab.offset(invoke.method)));
        return body.b.call(.{ .call_indirect = .{ .callee = code, .args = all, .signature = signature } }, signature.results);
    }

    /// Panics if the interface is nil.
    fn checkInterface(body: *Body, x: Operand) Error!void {
        const table = try body.partOf(try body.value(x), 0);
        try body.failIf(try body.add(.{ .eq = .{ .a = table, .b = try body.add(.zero, .ptr) } }, .i1), .zgo_panic_nil, &.{});
    }

    /// The descriptor of the value in an interface, or null.
    fn dynamicType(body: *Body, t: TypeIndex, x: Value) Allocator.Error!Value {
        const table = try body.partOf(x, 0);
        const file = body.l.file;
        if (file.typ(file.underlying(t)).interface.len == 0) return table;
        const here = body.b.block;
        const is_nil = try body.add(.{ .eq = .{ .a = table, .b = try body.add(.zero, .ptr) } }, .i1);
        const found = try body.b.startBlock(&.{});
        const in_table = try body.load(.ptr, try body.offset(table, @offsetOf(abi.Itab, "type")));
        const next = try body.b.addBlock(&.{.{ .type = .ptr }});
        try body.end(.{ .br = .{ .to = try body.edgeWith(next, in_table) } });
        body.b.block = here;
        // The table is null here.
        try body.end(.{ .cond_br = .{ .condition = is_nil, .then = try body.edgeWith(next, table), .@"else" = .{ .block = found } } });
        body.b.block = next;
        return body.b.param(0);
    }

    fn edgeWith(body: *Body, to: mir.BlockIndex, v: Value) Allocator.Error!mir.Edge {
        return .{ .block = to, .args = try body.l.module.arena.dupe(Value, &.{v}) };
    }

    fn assertion(body: *Body, o: gsir.Op.TypeAssert, comma_ok: bool) Error![]const Value {
        const l = body.l;
        const from = body.typeOf(o.x);
        const to_interface = l.file.typ(l.file.underlying(o.type)).* == .interface;
        const t = try l.typeOf(o.type);
        const x = try body.value(o.x);
        const dynamic = try body.dynamicType(from, x);
        // The first word of the result if that is an interface.
        const table = if (to_interface and body.methodsOf(o.type).len > 0) try body.findTable(o.type, dynamic) else dynamic;
        // An assertion to an interface fails if there is no table.
        const compared: mir.Op.Binary = .{ .a = table, .b = if (to_interface) try body.add(.zero, .ptr) else try body.descriptor(o.type, .identity) };
        if (!comma_ok) {
            try body.failIf(
                try body.add(if (to_interface) .{ .eq = compared } else .{ .ne = compared }, .i1),
                .zgo_panic_assertion,
                &.{ try body.descriptor(from, .identity), dynamic, try body.descriptor(o.type, .identity) },
            );
            return body.one(try body.content(o.type, t, table, x));
        }
        const ok = try body.add(if (to_interface) .{ .ne = compared } else .{ .eq = compared }, .i1);
        const here = body.b.block;
        const found = try body.b.startBlock(&.{});
        const v = try body.content(o.type, t, table, x);
        const next = try body.b.addBlock(&.{l.typed(t, .owned)});
        try body.end(.{ .br = .{ .to = try body.edgeWith(next, v) } });
        body.b.block = here;
        const zero = try body.add(.zero, t);
        try body.end(.{ .cond_br = .{ .condition = ok, .then = .{ .block = found }, .@"else" = try body.edgeWith(next, zero) } });
        body.b.block = next;
        return body.scratch.dupe(Value, &.{ body.b.param(0), ok });
    }

    /// The value in the interface `x` as one of the type `t`, which is that of
    /// the value or an interface with this table.
    fn content(body: *Body, t: TypeIndex, m: mir.Type, table: Value, x: Value) Error!Value {
        const data = try body.partOf(x, 1);
        const file = body.l.file;
        if (file.typ(file.underlying(t)).* == .interface) return body.make(m, &.{ table, data });
        return body.fromWord(t, data);
    }

    /// The only reference in a value.
    fn inside(body: *Body, v: Value) Allocator.Error!Value {
        const m = &body.l.module;
        var inner = v;
        while (m.aggregateOf(body.typed(inner).type)) |aggregate| {
            const i: usize = switch (aggregate) {
                .@"struct" => |parts| for (parts, 0..) |part, i| {
                    if (m.hasReferences(part)) break i;
                } else unreachable,
                .array => 0,
            };
            inner = try body.partOf(inner, @intCast(i));
        }
        return inner;
    }

    /// A value whose only reference is `v`, and that has nothing else.
    fn around(body: *Body, t: mir.Type, v: Value) Error!Value {
        const m = &body.l.module;
        // From the outermost type to the innermost.
        var types: std.ArrayList(mir.Type) = .empty;
        var inner = t;
        while (m.aggregateOf(inner)) |aggregate| {
            try types.append(body.scratch, inner);
            inner = switch (aggregate) {
                .@"struct" => |parts| for (parts) |part| {
                    if (m.hasReferences(part)) break part;
                } else unreachable,
                .array => |array| array.elem,
            };
        }
        var result = v;
        while (types.pop()) |outer| {
            const count = switch (m.aggregateOf(outer).?) {
                .@"struct" => |parts| parts.len,
                .array => |array| array.len,
            };
            const parts = try body.scratch.alloc(Value, count);
            for (parts, 0..) |*part, i| {
                const part_type = switch (m.aggregateOf(outer).?) {
                    .@"struct" => |all| all[i],
                    .array => |array| array.elem,
                };
                part.* = if (m.hasReferences(part_type)) result else try body.add(.zero, part_type);
            }
            result = try body.make(outer, parts);
        }
        return result;
    }

    // Complex numbers

    fn partType(body: *Body, t: mir.Type) mir.Type {
        return body.l.module.aggregateOf(t).?.@"struct"[0];
    }

    fn partsOf(body: *Body, v: Value) Allocator.Error![2]Value {
        return .{ try body.partOf(v, 0), try body.partOf(v, 1) };
    }

    fn converted(body: *Body, parts: [2]Value, from: mir.Type, to: mir.Type) Allocator.Error![2]Value {
        if (from == to) return parts;
        var result: [2]Value = undefined;
        for (&result, parts) |*r, part| {
            r.* = try body.add(if (to == .f64) .{ .fpext = .{ .a = part } } else .{ .fptrunc = .{ .a = part } }, to);
        }
        return result;
    }

    fn complexArithmetic(body: *Body, code: Code, t: mir.Type, x: Value, y: Value) Allocator.Error!Value {
        const p = body.partType(t);
        const a = try body.partsOf(x);
        const b = try body.partsOf(y);
        switch (code) {
            .add, .sub => {
                var parts: [2]Value = undefined;
                for (&parts, a, b) |*part, c, d| {
                    part.* = try body.add(if (code == .add) .{ .fadd = .{ .a = c, .b = d } } else .{ .fsub = .{ .a = c, .b = d } }, p);
                }
                return body.make(t, &parts);
            },
            .mul, .quo => {
                // Stock Go too computes these of a complex64 with 64 bits.
                const c = try body.converted(a, p, .f64);
                const d = try body.converted(b, p, .f64);
                var parts: [2]Value = undefined;
                if (code == .mul) {
                    parts[0] = try body.add(.{ .fsub = .{ .a = try body.product(c[0], d[0]), .b = try body.product(c[1], d[1]) } }, .f64);
                    parts[1] = try body.add(.{ .fadd = .{ .a = try body.product(c[0], d[1]), .b = try body.product(c[1], d[0]) } }, .f64);
                } else {
                    const results = try body.b.add(.{ .call = .{
                        .function = try body.l.runtimeFunction(.zgo_complex_div),
                        .args = try body.l.module.arena.dupe(Value, &.{ c[0], c[1], d[0], d[1] }),
                    } }, &.{ .{ .type = .f64 }, .{ .type = .f64 } });
                    parts = results[0..2].*;
                }
                return body.make(t, &try body.converted(parts, .f64, p));
            },
            else => unreachable,
        }
    }

    fn product(body: *Body, x: Value, y: Value) Allocator.Error!Value {
        return body.add(.{ .fmul = .{ .a = x, .b = y } }, .f64);
    }

    // Arithmetic

    fn arithmetic(body: *Body, code: Code, t: TypeIndex, x: Value, y: Value) Error!Value {
        const under = body.l.file.underlying(t);
        const m = try body.l.typeOf(t);
        const o: mir.Op.Binary = .{ .a = x, .b = y };
        if (under.isComplex()) return body.complexArithmetic(code, m, x, y);
        if (under.isFloat()) return body.add(switch (code) {
            .add => .{ .fadd = o },
            .sub => .{ .fsub = o },
            .mul => .{ .fmul = o },
            .quo => .{ .fdiv = o },
            else => unreachable,
        }, m);
        const signed = under.isSigned();
        switch (code) {
            .quo, .rem => try body.failIf(try body.add(.{ .eq = .{ .a = y, .b = try body.int(m, 0) } }, .i1), .zgo_panic_divide, &.{}),
            else => {},
        }
        return body.add(switch (code) {
            .add => .{ .add = o },
            .sub => .{ .sub = o },
            .mul => .{ .mul = o },
            .quo => if (signed) .{ .sdiv = o } else .{ .udiv = o },
            .rem => if (signed) .{ .srem = o } else .{ .urem = o },
            .@"and" => .{ .@"and" = o },
            .@"or" => .{ .@"or" = o },
            .xor => .{ .xor = o },
            .andnot => .{ .@"and" = .{ .a = x, .b = try body.add(.{ .xor = .{ .a = y, .b = try body.int(m, -1) } }, m) } },
            else => unreachable,
        }, m);
    }

    fn negated(body: *Body, t: TypeIndex, x: Value) Error!Value {
        const under = body.l.file.underlying(t);
        const m = try body.l.typeOf(t);
        if (under.isFloat()) return body.add(.{ .fneg = .{ .a = x } }, m);
        if (!under.isComplex()) return body.add(.{ .sub = .{ .a = try body.int(m, 0), .b = x } }, m);
        var parts = try body.partsOf(x);
        for (&parts) |*part| part.* = try body.add(.{ .fneg = .{ .a = part.* } }, body.partType(m));
        return body.make(m, &parts);
    }

    fn shift(body: *Body, code: Code, t: TypeIndex, o: gsir.Op.Binary) Error!Value {
        const file = body.l.file;
        const m = try body.l.typeOf(t);
        const count_type = file.underlying(body.typeOf(o.y));
        const c = try body.l.typeOf(count_type);
        const x = try body.value(o.x);
        const count = try body.value(o.y);
        if (count_type.isSigned() and o.y.kind() != .constant) {
            try body.failIf(try body.add(.{ .slt = .{ .a = count, .b = try body.int(c, 0) } }, .i1), .zgo_panic_shift, &.{});
        }
        // Every count type has room for the number of bits.
        const bits: i64 = m.bits().?;
        const short = try body.add(.{ .ult = .{ .a = count, .b = try body.int(c, bits) } }, .i1);
        // The upper bits do not matter if the count is short.
        const small = try body.resized(count, c, m, false);
        const signed = file.underlying(t).isSigned();
        if (code == .shr and signed) {
            const at_most = try body.add(.{ .select = .{ .condition = short, .then = small, .@"else" = try body.int(m, bits - 1) } }, m);
            return body.add(.{ .ashr = .{ .a = x, .b = at_most } }, m);
        }
        const shifted: mir.Op.Binary = .{ .a = x, .b = small };
        const result = try body.add(if (code == .shl) .{ .shl = shifted } else .{ .lshr = shifted }, m);
        return body.add(.{ .select = .{ .condition = short, .then = result, .@"else" = try body.int(m, 0) } }, m);
    }

    /// An integer with another number of bits.
    fn resized(body: *Body, x: Value, from: mir.Type, to: mir.Type, signed: bool) Allocator.Error!Value {
        if (from == to) return x;
        if (to.bits().? < from.bits().?) return body.add(.{ .trunc = .{ .a = x } }, to);
        return body.add(if (signed) .{ .sext = .{ .a = x } } else .{ .zext = .{ .a = x } }, to);
    }

    fn isZero(body: *const Body, operand: Operand) bool {
        return operand.kind() == .constant and body.l.file.constants[operand.index()].value == .zero;
    }

    fn comparison(body: *Body, code: Code, o: gsir.Op.Binary) Error!Value {
        const t = body.typeOf(o.x);
        const under = body.l.file.underlying(t);
        const m = try body.l.typeOf(t);
        if (!under.isComplex() and body.l.module.aggregateOf(m) != null) {
            // The first word of an interface, a slice or a string is null if
            // it is nil, but a string cannot be compared with nil.
            const word: ?mir.Type = switch (body.l.file.typ(under).*) {
                .interface => .ptr,
                .slice => body.l.module.aggregateOf(m).?.@"struct"[0],
                else => null,
            };
            if (word) |w| if (body.isZero(o.x) or body.isZero(o.y)) {
                const x = try body.value(if (body.isZero(o.x)) o.y else o.x);
                const nil: mir.Op.Binary = .{ .a = try body.partOf(x, 0), .b = try body.add(.zero, w) };
                return body.add(if (code == .eql) .{ .eq = nil } else .{ .ne = nil }, .i1);
            };
            return if (under == .string) body.stringComparison(code, o) else body.equality(code, t, o);
        }
        const v: mir.Op.Binary = .{ .a = try body.value(o.x), .b = try body.value(o.y) };
        if (under.isComplex()) {
            const a = try body.partsOf(v.a);
            const b = try body.partsOf(v.b);
            var parts: [2]Value = undefined;
            for (&parts, a, b) |*part, x, y| {
                part.* = try body.add(if (code == .eql) .{ .feq = .{ .a = x, .b = y } } else .{ .fne = .{ .a = x, .b = y } }, .i1);
            }
            const both: mir.Op.Binary = .{ .a = parts[0], .b = parts[1] };
            return body.add(if (code == .eql) .{ .@"and" = both } else .{ .@"or" = both }, .i1);
        }
        const signed = under.isSigned();
        return body.add(if (under.isFloat()) switch (code) {
            .eql => .{ .feq = v },
            .neq => .{ .fne = v },
            .lss => .{ .flt = v },
            .leq => .{ .fle = v },
            .gtr => .{ .fgt = v },
            .geq => .{ .fge = v },
            else => unreachable,
        } else switch (code) {
            .eql => .{ .eq = v },
            .neq => .{ .ne = v },
            .lss => if (signed) .{ .slt = v } else .{ .ult = v },
            .leq => if (signed) .{ .sle = v } else .{ .ule = v },
            .gtr => if (signed) .{ .sgt = v } else .{ .ugt = v },
            .geq => if (signed) .{ .sge = v } else .{ .uge = v },
            else => unreachable,
        }, .i1);
    }

    fn stringComparison(body: *Body, code: Code, o: gsir.Op.Binary) Error!Value {
        const x = try body.partsOf(try body.value(o.x));
        const y = try body.partsOf(try body.value(o.y));
        const zero = try body.int(.i32, 0);
        if (code != .eql and code != .neq) {
            const order: mir.Op.Binary = .{ .a = (try body.callRuntime(.zgo_compare_strings, &(x ++ y)))[0], .b = zero };
            return body.add(switch (code) {
                .lss => .{ .slt = order },
                .leq => .{ .sle = order },
                .gtr => .{ .sgt = order },
                .geq => .{ .sge = order },
                else => unreachable,
            }, .i1);
        }
        const here = body.b.block;
        const same_len = try body.add(.{ .eq = .{ .a = x[1], .b = y[1] } }, .i1);
        const same = try body.b.startBlock(&.{});
        const different: mir.Op.Binary = .{ .a = (try body.callRuntime(.memcmp, &.{ x[0], y[0], x[1] }))[0], .b = zero };
        const result = try body.add(if (code == .eql) .{ .eq = different } else .{ .ne = different }, .i1);
        const next = try body.b.addBlock(&.{.{ .type = .i1 }});
        try body.end(.{ .br = .{ .to = try body.edgeWith(next, result) } });
        body.b.block = here;
        const otherwise = try body.int(.i1, @intFromBool(code == .neq));
        try body.end(.{ .cond_br = .{ .condition = same_len, .then = .{ .block = same }, .@"else" = try body.edgeWith(next, otherwise) } });
        body.b.block = next;
        return body.b.param(0);
    }

    /// Whether structs, arrays or interfaces are equal, or are not.
    fn equality(body: *Body, code: Code, t: TypeIndex, o: gsir.Op.Binary) Error!Value {
        const values = [_]Value{ try body.value(o.x), try body.value(o.y) };
        const x = try body.spill(values[0]);
        const y = try body.spill(values[1]);
        const of = body.l.layouts.of(t);
        const zero = try body.int(.i32, 0);
        // Not 0 if they are what `code` asks for, or not 0 if they are not.
        const result = switch (of.equality) {
            .bytes => (try body.callRuntime(.memcmp, &.{ x, y, try body.int(.i64, @intCast(of.size)) }))[0],
            .value => (try body.callRuntime(.zgo_equal, &.{ try body.descriptor(t, .memory), x, y }))[0],
            .never => return body.l.unsupported("a comparison of values of type {s}", .{body.l.symbols.text(t)}),
        };
        for (values) |v| try body.keep(v);
        const wants_zero = (of.equality == .bytes) == (code == .eql);
        const both: mir.Op.Binary = .{ .a = result, .b = zero };
        return body.add(if (wants_zero) .{ .eq = both } else .{ .ne = both }, .i1);
    }

    fn conversion(body: *Body, from: TypeIndex, to: TypeIndex, x: Value) Error!Value {
        const a = body.l.file.underlying(from);
        const b = body.l.file.underlying(to);
        const m = try body.l.typeOf(from);
        const n = try body.l.typeOf(to);
        const o: mir.Op.Unary = .{ .a = x };
        if (!a.isNumber() or !b.isNumber()) {
            // Between a pointer and an `unsafe.Pointer`, or that and a `uintptr`.
            if (m == n and m == .ref) return x;
            if (m == .ref and b == .uintptr) return body.add(.{ .ptrtoint = o }, n);
            if (a == .uintptr and n == .ref) return body.b.addOne(.{ .inttoptr = o }, .{ .type = .ref, .kind = .borrowed });
            if (b == .string) return body.toString(a, n, x);
            if (a == .string) return body.fromString(b, n, x);
            return body.l.unsupported("a conversion from {s} to {s}", .{ body.l.symbols.text(from), body.l.symbols.text(to) });
        }
        if (a.isInteger() and b.isInteger()) return body.resized(x, m, n, a.isSigned());
        if (a.isInteger() and b.isFloat()) return body.add(if (a.isSigned()) .{ .sitofp = o } else .{ .uitofp = o }, n);
        if (a.isFloat() and b.isInteger()) return body.add(if (b.isSigned()) .{ .fptosi = o } else .{ .fptoui = o }, n);
        if (a.isFloat() and b.isFloat()) {
            if (m == n) return x;
            return body.add(if (n == .f64) .{ .fpext = o } else .{ .fptrunc = o }, n);
        }
        if (m == n) return x;
        // Only complex numbers are left.
        return body.make(n, &try body.converted(try body.partsOf(x), body.partType(m), body.partType(n)));
    }

    /// `from` is an integer, `[]byte` or `[]rune`.
    fn toString(body: *Body, from: TypeIndex, string: mir.Type, x: Value) Error!Value {
        const file = body.l.file;
        if (from.isInteger()) {
            const number = try body.resized(x, body.typed(x).type, .i64, from.isSigned());
            return body.make(string, try body.callRuntime(.zgo_rune_to_string, &.{number}));
        }
        const address = try body.as(try body.partOf(x, 0), .ref);
        const len = try body.partOf(x, 1);
        if (file.underlying(file.typ(from).slice) == .int32) return body.make(string, try body.callRuntime(.zgo_runes_to_string, &.{ address, len }));
        return body.make(string, &.{ (try body.callRuntime(.zgo_bytes_to_string, &.{ address, len }))[0], len });
    }

    fn fromString(body: *Body, to: TypeIndex, slice_type: mir.Type, x: Value) Error!Value {
        const file = body.l.file;
        const bytes, const len = try body.partsOf(x);
        if (file.underlying(file.typ(to).slice) == .int32) {
            const count = (try body.callRuntime(.zgo_count_runes, &.{ bytes, len }))[0];
            const runes = try body.callRuntime(.zgo_string_to_runes, &.{ bytes, len, count });
            return body.make(slice_type, &.{ runes[0], count, runes[1] });
        }
        const copied = try body.callRuntime(.zgo_string_to_bytes, &.{ bytes, len });
        return body.make(slice_type, &.{ copied[0], len, copied[1] });
    }

    /// The smaller or larger one, like the builtins `min` and `max`.
    fn extreme(body: *Body, builtin: gsir.Builtin, t: TypeIndex, args: []const Operand) Error!Value {
        const under = body.l.file.underlying(t);
        const m = try body.l.typeOf(t);
        var result = try body.value(args[0]);
        for (args[1..]) |arg| {
            const o: mir.Op.Binary = .{ .a = result, .b = try body.value(arg) };
            if (under.isFloat()) {
                result = try body.add(if (builtin == .min) .{ .fmin = o } else .{ .fmax = o }, m);
                continue;
            }
            const order: mir.Op.Binary = if (under == .string) .{
                .a = (try body.callRuntime(.zgo_compare_strings, &(try body.partsOf(o.a) ++ try body.partsOf(o.b))))[0],
                .b = try body.int(.i32, 0),
            } else o;
            const signed = under == .string or under.isSigned();
            const first = try body.add(if (builtin == .min)
                (if (signed) .{ .sle = order } else .{ .ule = order })
            else
                (if (signed) .{ .sge = order } else .{ .uge = order }), .i1);
            result = try body.add(.{ .select = .{ .condition = first, .then = o.a, .@"else" = o.b } }, m);
        }
        return result;
    }

    // Calls

    /// A new closure object with the captured values.
    fn makeClosure(body: *Body, o: gsir.Op.MakeClosure) Error!Value {
        const l = body.l;
        const i = o.function.index();
        const t = l.closures.types[i];
        const offsets = l.layouts.of(t).offsets;
        // An interface as the receiver of a bound method.
        if (l.file.functions[i].flags.wrapper and l.file.typ(l.file.underlying(body.typeOf(o.free[0]))).* == .interface) {
            try body.checkInterface(o.free[0]);
        }
        // SSA has no position for a function literal.
        const pos = body.b.pos;
        defer body.b.pos = pos;
        if (pos.line == 0) body.b.pos = mirPosition(l.file.functions[i].pos);
        const object = try body.new(t);
        try body.store(try body.add(.{ .function = .{ .function = try l.function(i) } }, .ptr), try body.offset(object, offsets[0]));
        for (o.free, offsets[1..]) |captured, bytes| {
            try body.store(try body.value(captured), try body.offset(object, bytes));
        }
        return object;
    }

    fn callValue(body: *Body, callee: Operand, args: []const Operand) Error![]const Value {
        const l = body.l;
        const func = l.file.typ(l.file.underlying(body.typeOf(callee))).func;
        // The arguments come first in Go, but nothing sees the difference:
        // they are only operands here.
        const object = try body.checked(callee);
        const signature = try l.closureSignature(func);
        const all = try std.mem.concat(l.module.arena, Value, &.{ &.{object}, try body.valuesOf(args) });
        const code = try body.load(.ptr, object);
        return body.b.call(.{ .call_indirect = .{ .callee = code, .args = all, .signature = signature } }, signature.results);
    }

    fn deferCall(body: *Body, in: *const gsir.Instruction) Error!void {
        const o = in.op.@"defer";
        if (o.call.callee == .invoke) try body.checkInterface(o.call.callee.invoke.value);
        const captures = try Closures.capturesOf(body.scratch, in);
        if (body.slots.get(in)) |deferred| {
            for (captures, deferred.operands) |operand, address| try body.store(try body.value(operand), address);
            try body.effect(.{ .store = .{ .value = try body.int(.i1, 1), .address = deferred.is_set } });
            return body.deferred.append(body.scratch, deferred);
        }
        const list = if (o.stack == .none) body.records.? else try body.add(.{ .inttoptr = .{ .a = try body.value(o.stack) } }, .ptr);
        const t = body.l.closures.records.get(in).?;
        const offsets = body.l.layouts.of(t).offsets;
        const record = try body.new(t);
        try body.store(try body.add(.{ .function = .{ .function = try body.recordFunction(in, captures, offsets[2..]) } }, .ptr), record);
        try body.store(try body.load(.ref, list), try body.offset(record, offsets[1]));
        for (captures, offsets[2..]) |operand, bytes| try body.store(try body.value(operand), try body.offset(record, bytes));
        try body.store(record, list);
    }

    /// Starts a goroutine. What it needs is in a record, which belongs to it.
    fn goCall(body: *Body, in: *const gsir.Instruction) Error!void {
        switch (in.op.go.callee) {
            .invoke => |invoke| try body.checkInterface(invoke.value),
            // gc wraps all other calls in a function that is not nil, so those fail in the
            // new goroutine.
            .value => |callee| if (callee.kind() == .local and !body.not_null.isSet(callee.index())) check: {
                const func = body.l.file.typ(body.l.file.underlying(body.typeOf(callee))).func;
                if (func.params.len + func.results.len > 0) break :check;
                const is_nil = try body.add(.{ .eq = .{ .a = try body.value(callee), .b = try body.add(.zero, .ref) } }, .i1);
                try body.failIf(is_nil, .zgo_go_of_nil, &.{});
            },
            .builtin => {},
        }
        const captures = try Closures.capturesOf(body.scratch, in);
        const t = body.l.closures.records.get(in).?;
        const offsets = body.l.layouts.of(t).offsets;
        const record = try body.new(t);
        try body.store(try body.add(.{ .function = .{ .function = try body.recordFunction(in, captures, offsets[1..]) } }, .ptr), record);
        for (captures, offsets[1..]) |operand, bytes| try body.store(try body.value(operand), try body.offset(record, bytes));
        _ = try body.callRuntime(.zgo_go, &.{record});
    }

    /// The function that makes the call of a record. It gets the record as other
    /// functions get a closure object, or for good from the runtime.
    fn recordFunction(body: *Body, in: *const gsir.Instruction, captures: []const Operand, offsets: []const u64) Error!mir.FunctionIndex {
        const l = body.l;
        const parent = l.module.functionAt(body.b.function);
        // No other name in a program ends like that.
        const name = try std.fmt.allocPrint(l.module.arena, "{s}${t}{d}", .{ parent.name, in.op, body.record_functions });
        body.record_functions += 1;
        const shared = parent.shared;
        const signature = if (in.op == .go) Runtime.changing(&.{.{ .type = .ref, .kind = .owned }}) else try l.closureSignature(.{ .params = &.{}, .results = &.{}, .variadic = false });
        const code = try l.module.addFunction(name, signature);
        l.module.functionAt(code).shared = shared;

        const caller = body.b;
        defer body.b = caller;
        body.b = .{ .module = &l.module, .function = code, .pos = caller.pos };
        _ = try body.b.startBlock(signature.params);
        const record = body.b.param(0);
        const operands = try body.scratch.alloc(Value, captures.len);
        for (operands, offsets) |*address, bytes| address.* = try body.offset(record, bytes);
        try body.callDeferred(in, operands);
        try body.end(.{ .ret = .{ .values = &.{} } });
        if (in.op != .go) try body.b.finish() else if (body.b.handler) |handler| {
            body.b.block = handler;
            // It ends the program, or the goroutine if that wants it.
            _ = try body.callRuntime(.zgo_end_panic, &.{});
            try body.end(.{ .ret = .{ .values = &.{} } });
        }
        return code;
    }

    /// Makes the call with the values that its local operands have at these
    /// addresses.
    fn callDeferred(body: *Body, in: *const gsir.Instruction, addresses: []const Value) Error!void {
        body.moveOn(in.*);
        const captures = try Closures.capturesOf(body.scratch, in);
        const values = try body.scratch.alloc([]const Value, captures.len);
        for (values, captures, addresses) |*v, operand, address| {
            v.* = try body.one(try body.load(try body.l.typeOf(body.typeOf(operand)), address));
        }
        // An operand can be there twice.
        for (values, captures) |*v, operand| std.mem.swap([]const Value, v, &body.locals[operand.index()]);
        _ = try body.callFunction(Closures.callOf(in), .none);
        var i = values.len;
        while (i > 0) {
            i -= 1;
            body.locals[captures[i].index()] = values[i];
        }
    }

    /// After a panic, `recovered` is where the runtime notes whether one of the calls has
    /// recovered it.
    fn runDeferred(body: *Body, recovered: ?Value) Error!void {
        const pos = body.l.pos;
        defer body.l.pos = pos;
        var i = body.deferred.items.len;
        while (i > 0) {
            i -= 1;
            const deferred = body.deferred.items[i];
            const is_set = try body.load(.i1, deferred.is_set);
            const call = try body.b.addBlock(&.{});
            const next = try body.b.addBlock(&.{});
            try body.end(.{ .cond_br = .{ .condition = is_set, .then = .{ .block = call }, .@"else" = .{ .block = next } } });
            body.b.block = call;
            try body.effect(.{ .store = .{ .value = try body.int(.i1, 0), .address = deferred.is_set } });
            try body.callDeferred(deferred.in, deferred.operands);
            if (recovered) |state| _ = try body.callRuntime(.zgo_recovered, &.{state});
            try body.end(.{ .br = .{ .to = .{ .block = next } } });
            body.b.block = next;
        }

        const list = body.records orelse return;
        const start = try body.b.addBlock(&.{});
        const call = try body.b.addBlock(&.{});
        const next = try body.b.addBlock(&.{});
        try body.end(.{ .br = .{ .to = .{ .block = start } } });
        body.b.block = start;
        const record = try body.load(.ref, list);
        const is_last = try body.add(.{ .eq = .{ .a = record, .b = try body.add(.zero, .ref) } }, .i1);
        try body.end(.{ .cond_br = .{ .condition = is_last, .then = .{ .block = next }, .@"else" = .{ .block = call } } });
        body.b.block = call;
        // It is not in the list when its call panics or defers.
        try body.store(try body.load(.ref, try body.offset(record, abi.word)), list);
        const signature = try body.l.closureSignature(.{ .params = &.{}, .results = &.{}, .variadic = false });
        const args = try body.l.module.arena.dupe(Value, &.{record});
        _ = try body.b.call(.{ .call_indirect = .{ .callee = try body.load(.ptr, record), .args = args, .signature = signature } }, &.{});
        if (recovered) |state| _ = try body.callRuntime(.zgo_recovered, &.{state});
        try body.end(.{ .br = .{ .to = .{ .block = start } } });
        body.b.block = next;
    }

    /// `p`, the receiver of a method that a wrapper calls with the value behind
    /// it. The text for a nil pointer is that of `gc`.
    fn checkReceiver(body: *Body, args: []const Operand) Error!Value {
        const l = body.l;
        const p = try body.value(args[0]);
        const elem = l.file.typ(l.file.underlying(body.typeOf(args[0]))).pointer;
        const named = l.file.typ(elem).named;
        const package = l.file.packages[@backingInt(named.package) - 1];
        const name = l.file.string(package.name);
        const type_name = try std.fmt.allocPrint(l.module.arena, "{s}{s}", .{ l.file.string(named.name), if (named.args.len > 0) "[...]" else "" });
        const text = try std.fmt.allocPrint(l.module.arena, "value method {s}.{s}.{s} called using nil *{s} pointer", .{
            if (std.mem.eql(u8, name, "main")) name else l.file.string(package.path),
            type_name,
            l.file.string(l.file.constants[args[2].index()].value.string),
            type_name,
        });
        const is_nil = try body.add(.{ .eq = .{ .a = p, .b = try body.add(.zero, body.typed(p).type) } }, .i1);
        try body.failIf(is_nil, .zgo_panic_text, &.{
            try body.add(.{ .bytes = .{ .content = .{ .text = text } } }, .ref),
            try body.int(.i64, @intCast(text.len)),
        });
        return p;
    }

    fn callFunction(body: *Body, call: gsir.Op.Call, result: TypeIndex) Error![]const Value {
        switch (call.callee) {
            .value => |callee| {
                if (callee.kind() != .function) return body.callValue(callee, call.args);
                const i = try body.l.function(callee.index());
                const args = try body.valuesOf(call.args);
                if (body.l.takesAddress(callee.index()) and call.args.len > 0) _ = try body.checked(call.args[0]);
                return body.b.call(.{ .call = .{ .function = i, .args = args } }, body.l.module.functionAt(i).signature.results);
            },
            .invoke => |invoke| return body.callMethod(invoke, call.args),
            .builtin => |builtin| switch (builtin) {
                .complex => return body.one(try body.make(
                    try body.l.typeOf(result),
                    &.{ try body.value(call.args[0]), try body.value(call.args[1]) },
                )),
                .real, .imag => {
                    const parts = try body.partsOf(try body.value(call.args[0]));
                    return body.one(parts[@intFromBool(builtin == .imag)]);
                },
                .len, .cap => {
                    const file = body.l.file;
                    const t = file.underlying(body.typeOf(call.args[0]));
                    if (file.typ(t).* == .chan) return body.callRuntime(if (builtin == .len) .zgo_chan_len else .zgo_chan_cap, &.{try body.value(call.args[0])});
                    if (file.typ(t).* == .map) return body.callRuntime(.zgo_map_len, &.{try body.value(call.args[0])});
                    if (t != .string and file.typ(t).* != .slice) return body.l.unsupported("the builtin {t} for a value of type {s}", .{ builtin, body.l.symbols.text(t) });
                    return body.one(try body.partOf(try body.value(call.args[0]), if (builtin == .len) 1 else 2));
                },
                .append => {
                    const x = try body.value(call.args[0]);
                    return body.one(try body.append(result, x, call.args[1]));
                },
                .copy => {
                    const file = body.l.file;
                    const elem = file.typ(file.underlying(body.typeOf(call.args[0]))).slice;
                    const to = try body.value(call.args[0]);
                    const from = try body.value(call.args[1]);
                    const lens: mir.Op.Binary = .{ .a = try body.partOf(to, 1), .b = try body.partOf(from, 1) };
                    const count = try body.add(.{ .select = .{ .condition = try body.add(.{ .ult = lens }, .i1), .then = lens.a, .@"else" = lens.b } }, .i64);
                    try body.copy(elem, try body.partOf(to, 0), try body.partOf(from, 0), count);
                    return body.one(count);
                },
                .clear => {
                    const t = body.typeOf(call.args[0]);
                    switch (body.l.file.typ(body.l.file.underlying(t)).*) {
                        .slice => |elem| try body.clear(elem, try body.value(call.args[0])),
                        .map => _ = try body.callRuntime(.zgo_map_clear, &.{try body.value(call.args[0])}),
                        else => return body.l.unsupported("the builtin clear for a value of type {s}", .{body.l.symbols.text(t)}),
                    }
                    return &.{};
                },
                .delete => {
                    const key = try body.value(call.args[1]);
                    _ = try body.callRuntime(.zgo_map_delete, &.{ try body.groupOf(body.typeOf(call.args[0])), try body.value(call.args[0]), try body.spill(key) });
                    try body.keep(key);
                    return &.{};
                },
                .close => {
                    _ = try body.callRuntime(.zgo_close, &.{try body.value(call.args[0])});
                    return &.{};
                },
                .panic => {
                    // Something follows that the program does not get to.
                    try body.failIf(try body.int(.i1, 1), .zgo_panic, &try body.partsOf(try body.value(call.args[0])));
                    return &.{};
                },
                .recover => {
                    // A deferred function has to call it, so a deferred call of it does nothing.
                    if (result == .none) return &.{};
                    const parts = try body.callRuntime(.zgo_recover, &.{});
                    return body.one(try body.make(try body.l.typeOf(result), parts));
                },
                .print, .println => {
                    try body.print(call.args, builtin == .println);
                    return &.{};
                },
                .min, .max => return body.one(try body.extreme(builtin, result, call.args)),
                .wrapnilchk => return body.one(try body.checkReceiver(call.args)),
                .deferstack => return body.one(try body.add(.{ .ptrtoint = .{ .a = body.records.? } }, .i64)),
                .add => return body.one(try body.offsetBy(try body.value(call.args[0]), (try body.index(call.args[1])).value)),
                .slicedata, .stringdata => return body.one(try body.partOf(try body.value(call.args[0]), 0)),
                .slicefrom, .stringfrom => {
                    const file = body.l.file;
                    const address = try body.value(call.args[0]);
                    const len = (try body.index(call.args[1])).value;
                    const elem = file.typ(file.underlying(body.typeOf(call.args[0]))).pointer;
                    const is_string = builtin == .stringfrom;
                    _ = try body.callRuntime(.zgo_check_unsafe, &.{
                        try body.add(.{ .ptrtoint = .{ .a = address } }, .i64),
                        len,
                        try body.int(.i64, @intCast(body.l.layouts.of(elem).size)),
                        try body.int(.i32, @intFromBool(is_string)),
                    });
                    if (!is_string) return body.one(try body.makeSlice(result, address, len, len));
                    return body.one(try body.make(try body.l.typeOf(result), &.{ try body.as(address, .ref), len }));
                },
            },
        }
    }
};

// src/codegen/llvm/function_test.zig compares lowered functions with stock Go.

const testing = std.testing;

/// Lowers a function `p.f` without parameters, and expects an error.
const test_global: gsir.Global = .{
    .symbol = @fromBackingInt(5),
    .package = .own,
    .type = @fromBackingInt(TypeIndex.first + 1),
    .defined = true,
    .link_name = .empty,
    .embeds = &.{},
    .pos = test_pos,
};

fn expectUnsupported(expected: []const u8, body: []const gsir.Instruction) !void {
    return expectUnsupportedWith(test_global, expected, body);
}

fn expectUnsupportedWith(global: gsir.Global, expected: []const u8, body: []const gsir.Instruction) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file: gsir.File = .{
        .strings = &.{ "", "p.f", "f.go", "", "", "p.variable", "p" },
        .packages = &.{.{ .path = @fromBackingInt(6), .name = @fromBackingInt(6), .direct = false }},
        .files = &.{@fromBackingInt(2)},
        .types = &(@as([TypeIndex.first]gsir.Type, @splat(.predeclared)) ++ [_]gsir.Type{
            .{ .func = .{ .params = &.{}, .results = &.{}, .variadic = false } },
            .{ .pointer = .int },
            .{ .interface = &.{.{ .name = @fromBackingInt(1), .package = .none, .type = @fromBackingInt(TypeIndex.first) }} },
            .{ .map = .{ .key = .int, .elem = .int } },
        }),
        .constants = &.{
            .{ .type = .int, .value = .{ .int = 1 } },
            .{ .type = .string, .value = .{ .string = .empty } },
            .{ .type = .string, .value = .zero },
            .{ .type = @fromBackingInt(TypeIndex.first + 2), .value = .zero },
            .{ .type = @fromBackingInt(TypeIndex.first + 3), .value = .zero },
            .{ .type = .unsafe_pointer, .value = .{ .uint = 1 } },
        },
        .globals = &.{global},
        .functions = &.{testFunction(1, .defined, &.{body})},
    };
    var problem: gsir.Problem = .{};
    try testing.expectError(error.Unsupported, lower(arena.allocator(), testing.allocator, &file, &problem));
    const text = try std.fmt.allocPrint(arena.allocator(), "f.go:7:9: {s} is not supported yet", .{expected});
    try testing.expectEqualStrings(text, problem.text);
}

fn testFunction(name: u32, kind: gsir.Function.Kind, blocks: []const []const gsir.Instruction) gsir.Function {
    return .{
        .symbol = @fromBackingInt(name),
        .package = .none,
        .kind = kind,
        .flags = .{},
        .type = @fromBackingInt(TypeIndex.first),
        .link_name = .empty,
        .pos = .{},
        .params = &.{},
        .free = &.{},
        .parent = .none,
        .blocks = blocks,
    };
}

const test_pos: gsir.Position = .{ .file = @fromBackingInt(1), .line = 7, .column = 9 };

test "a variable that has files is not supported yet" {
    var embedded = test_global;
    embedded.embeds = &.{undefined};
    try expectUnsupportedWith(embedded, "the variable p.variable with embedded files", &.{});
}

test "an instruction that is not supported yet gives an error that names it" {
    inline for (@typeInfo(gsir.Op).@"union".field_names) |name| {
        if (comptime isSupported(@field(Code, name))) continue;
        // `lower` does not look at the operands, only whether a `select` has cases.
        const operands = if (comptime std.mem.eql(u8, name, "select")) &.{undefined} else undefined;
        try expectUnsupported(name, &.{.{ .pos = test_pos, .op = @unionInit(gsir.Op, name, operands) }});
    }
}

test "operands, types and calls that are not supported yet give an error" {
    const Case = struct { []const u8, TypeIndex, gsir.Op };
    const cases: []const Case = &.{
        .{ "an address as a constant", .unsafe_pointer, .{ .changetype = .init(.constant, 5) } },
    };
    for (cases) |case| try expectUnsupported(case[0], &.{.{ .pos = test_pos, .type = case[1], .op = case[2] }});
}
