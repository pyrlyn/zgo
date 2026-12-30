//! Makes MIR from a GSIR file. docs/mir.md describes the result.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const mir = @import("../mir/mir.zig");
const abi = @import("abi");
const Graph = @import("../graph.zig").Graph;
const layout = @import("layout.zig");
const Allocator = std.mem.Allocator;
const Code = gsir.Op.Code;
const Operand = gsir.Operand;
const TypeIndex = gsir.TypeIndex;
const Value = mir.Value;

pub const Error = gsir.Error || error{Unsupported};

pub const Result = struct {
    module: mir.Module,
    /// The types whose descriptors the module needs.
    descriptors: []const TypeIndex,
};

/// Lowers the functions with a body in a verified file. The result refers to
/// the names in the file. If something in it is not supported yet, or a type
/// is too large, `problem` says what and where.
pub fn lower(arena: Allocator, gpa: Allocator, file: *const gsir.File, problem: *gsir.Problem) Error!Result {
    var l: Lowering = .{
        .file = file,
        .module = .{ .arena = arena },
        .layouts = try .init(arena, file, problem),
        .texts = try gsir.typeTexts(arena, file),
        .types = try arena.alloc(?mir.Type, file.types.len),
        .functions = try arena.alloc(?mir.FunctionIndex, file.functions.len),
        .problem = problem,
    };
    @memset(l.functions, null);
    for (l.layouts.order) |t| l.types[@backingInt(t)] = try l.computeType(t);
    for (file.files) |name| try l.module.files.append(arena, file.string(name));

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (file.functions, 0..) |*f, i| {
        if (!f.kind.hasBody()) continue;
        _ = scratch.reset(.retain_capacity);
        l.pos = f.pos;
        var body: Body = .{
            .l = &l,
            .f = f,
            .scratch = scratch.allocator(),
            .b = .{ .module = &l.module, .function = try l.function(@intCast(i)) },
        };
        try body.lower();
    }
    return .{ .module = l.module, .descriptors = l.descriptors.keys() };
}

/// Whether there is code for an instruction, for some types at least.
fn isSupported(code: Code) bool {
    return switch (code) {
        .phi, .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot, .shl, .shr => true,
        .eql, .neq, .lss, .leq, .gtr, .geq, .not, .neg, .com, .changetype, .convert => true,
        .local, .load, .store, .slicetoarray, .slice, .fieldaddr, .field, .indexaddr, .index => true,
        .typeassert, .typeassertok => true,
        .extract, .call, .jump, .@"if", .@"return" => true,
        .new, .changeinterface, .makeinterface => false,
        .makeclosure, .makeslice, .makemap, .makechan => false,
        .lookup, .lookupok, .mapupdate, .range, .next => false,
        .recv, .recvok, .send, .select, .trysel => false,
        .go, .@"defer", .rundefers, .panic => false,
    };
}

/// Functions of the runtime that lowering calls. runtime/arithmetic.zig and
/// runtime/panic.zig have them.
const Runtime = enum {
    zgo_complex_div,
    zgo_panic_divide,
    zgo_panic_shift,
    zgo_panic_nil,
    zgo_panic_bounds,
    zgo_panic_assertion,

    fn signature(f: Runtime) mir.Signature {
        const f64s: []const mir.Typed = &.{ .{ .type = .f64 }, .{ .type = .f64 }, .{ .type = .f64 }, .{ .type = .f64 } };
        return switch (f) {
            .zgo_complex_div => .{ .params = f64s, .results = f64s[0..2], .nounwind = true, .c_abi = true },
            .zgo_panic_divide, .zgo_panic_shift, .zgo_panic_nil => panic(&.{}),
            .zgo_panic_bounds => panic(&.{ .{ .type = .i64 }, .{ .type = .i64 }, .{ .type = .i32 } }),
            .zgo_panic_assertion => panic(&.{ .{ .type = .ptr }, .{ .type = .ptr }, .{ .type = .ptr } }),
        };
    }

    fn panic(params: []const mir.Typed) mir.Signature {
        return .{ .params = params, .nounwind = true, .noreturn = true, .c_abi = true };
    }
};

const Lowering = struct {
    file: *const gsir.File,
    module: mir.Module,
    layouts: layout.Layouts,
    /// The following are for each type. Null for those without values in MIR.
    texts: []const []const u8,
    types: []?mir.Type,
    descriptors: std.AutoArrayHashMapUnmanaged(TypeIndex, void) = .empty,
    /// By the number in the file. Null for those that nothing has used yet.
    functions: []?mir.FunctionIndex,
    /// The same by name. A program can have two names for one function.
    names: std.StringHashMapUnmanaged(mir.FunctionIndex) = .empty,
    problem: *gsir.Problem,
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
        return l.types[@backingInt(t)] orelse l.unsupported("a value of type {s}", .{l.texts[@backingInt(t)]});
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
            .tuple, .range_iterator, .defer_stack => null,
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
        if (f.kind == .external) return l.unsupported("{s}, a function without a body,", .{name});
        if (f.free.len > 0) return l.unsupported("the closure {s}", .{name});
        const func = l.file.typ(f.type).func;
        const signature: mir.Signature = .{
            .params = try l.typesOf(func.params, .borrowed),
            .results = try l.typesOf(func.results, .owned),
            // A panic ends the program until T34.
            .nounwind = true,
        };
        const entry = try l.names.getOrPut(l.module.arena, name);
        if (!entry.found_existing) {
            entry.value_ptr.* = try l.module.addFunction(name, signature);
            l.module.functionAt(entry.value_ptr.*).shared = f.kind == .shared;
        } else {
            const other = l.module.functionAt(entry.value_ptr.*).signature;
            if (!eqlTypes(other.params, signature.params) or !eqlTypes(other.results, signature.results)) {
                return l.unsupported("{s} with two types", .{name});
            }
        }
        l.functions[i] = entry.value_ptr.*;
        return entry.value_ptr.*;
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
    scratch: Allocator,
    b: mir.Builder,
    /// By the number of the local value. A tuple has several values.
    locals: []([]const Value) = &.{},
    types: []TypeIndex = &.{},
    /// Whether a local value is an address that cannot be null.
    not_null: std.DynamicBitSetUnmanaged = .{},
    /// The variables with references that `local` makes in a block after the
    /// entry, by the instruction. The entry has set them to zero.
    variables: std.AutoHashMapUnmanaged(*const gsir.Instruction, Value) = .empty,
    /// The number of the first value that each block defines.
    firsts: []u32 = &.{},
    /// The block that is lowered now.
    block: u32 = 0,

    fn lower(body: *Body) Error!void {
        const f = body.f;
        const func = body.l.file.typ(f.type).func;
        for (f.blocks) |block| for (block) |in| {
            body.l.pos = in.pos;
            if (!isSupported(in.op)) return body.l.unsupported("{t}", .{in.op});
        };
        body.firsts = try body.scratch.alloc(u32, f.blocks.len);
        var types: std.ArrayList(TypeIndex) = .empty;
        try types.appendSlice(body.scratch, func.params);
        for (f.blocks, body.firsts) |block, *first| {
            first.* = @intCast(types.items.len);
            for (block) |in| if (in.type != .none) try types.append(body.scratch, in.type);
        }
        body.types = types.items;
        body.locals = try body.scratch.alloc([]const Value, body.types.len);
        body.not_null = try .initEmpty(body.scratch, body.types.len);

        // The blocks of MIR have the same numbers, and those that lowering
        // adds come after them.
        const functions = &body.l.module.functions;
        for (f.blocks, 0..) |block, i| {
            var params: []const mir.Typed = functions.items[@backingInt(body.b.function)].signature.params;
            if (i > 0) {
                const count = phiCount(block);
                const phis = try body.scratch.alloc(TypeIndex, count);
                for (phis, block[0..count]) |*t, in| t.* = in.type;
                if (count > 0) body.l.pos = block[0].pos;
                params = try body.l.typesOf(phis, .owned);
            }
            _ = try body.b.addBlock(params);
        }

        // A block that dominates another comes first, so that its values are
        // there. Only a function with `defer` has a block that is not in the
        // order, the recover block.
        const graph: Graph = try .init(body.scratch, try f.successors(body.scratch));
        for (graph.order) |i| try body.lowerBlock(i);
    }

    fn phiCount(block: []const gsir.Instruction) usize {
        return for (block, 0..) |in, i| {
            if (in.op != .phi) break i;
        } else unreachable;
    }

    fn lowerBlock(body: *Body, i: u32) Error!void {
        body.block = i;
        body.b.block = @fromBackingInt(i);
        const block = body.f.blocks[i];
        const params = body.l.module.functionAt(body.b.function).blocks.items[i].params;
        var next = body.firsts[i];
        if (i == 0) {
            for (params, body.locals[0..params.len]) |*param, *local| local.* = param[0..1];
        } else {
            for (params, body.locals[next..][0..params.len]) |*param, *local| local.* = param[0..1];
            next += @intCast(params.len);
        }
        if (i == 0) try body.addVariables();
        for (block[phiCount(block)..]) |*in| {
            body.l.pos = in.pos;
            body.b.pos = .{
                .file = if (in.pos.file == .none) 0 else @backingInt(in.pos.file) - 1,
                .line = if (in.pos.file == .none) 0 else in.pos.line,
                .column = if (in.pos.file == .none) 0 else in.pos.column,
            };
            const values = try body.instruction(in);
            if (in.type == .none) continue;
            body.locals[next] = values;
            if (isNotNull(in.op)) body.not_null.set(next);
            next += 1;
        }
    }

    /// Whether the instruction gives an address that is not null. If it has an
    /// operand that could be null, it panics.
    fn isNotNull(op: gsir.Op) bool {
        return switch (op) {
            .local, .new, .fieldaddr, .indexaddr => true,
            else => false,
        };
    }

    /// `local` in a loop makes a variable again, and then its old references
    /// have to be released. So there have to be some the first time.
    fn addVariables(body: *Body) Error!void {
        for (body.f.blocks[1..]) |block| for (block) |*in| {
            if (in.op != .local) continue;
            const t = try body.l.typeOf(body.l.file.typ(in.type).pointer);
            if (!body.l.module.hasReferences(t)) continue;
            const variable = try body.stack(t);
            try body.effect(.{ .store = .{ .value = try body.add(.zero, t), .address = variable } });
            try body.variables.put(body.scratch, in, variable);
        };
    }

    fn instruction(body: *Body, in: *const gsir.Instruction) Error![]const Value {
        switch (in.op) {
            .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot => |o| {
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

            .local => return body.one(try body.makeLocal(in)),
            .load => |p| return body.one(try body.load(try body.typeAt(p), try body.checked(p))),
            .store => |o| {
                const address = try body.checked(o.address);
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
            .typeassert, .typeassertok => |o| return body.assertion(o, in.op == .typeassertok),

            // A part that is not used can have any type in GSIR.
            .extract => |o| return body.locals[o.x.index()][o.index..][0..1],
            .call => |call| return body.callFunction(call, in.type),

            .jump => |to| try body.end(.{ .br = .{ .to = try body.edge(to) } }),
            .@"if" => |branch| try body.end(.{ .cond_br = .{
                .condition = try body.value(branch.cond),
                .then = try body.edge(branch.then),
                .@"else" = try body.edge(branch.@"else"),
            } }),
            .@"return" => |operands| try body.end(.{ .ret = .{ .values = try body.valuesOf(operands) } }),
            else => unreachable,
        }
        return &.{};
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
            .global => return body.l.unsupported("a package-level variable", .{}),
            .function => return body.l.unsupported("a function as a value", .{}),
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
            .string => body.l.unsupported("a string constant", .{}),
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
        return .{ .block = @fromBackingInt(@backingInt(to)), .args = args };
    }

    // Making operations

    /// The references of the result are those of the operands, which keep
    /// their objects alive.
    fn add(body: *Body, op: mir.Op, t: mir.Type) Allocator.Error!Value {
        const kind: mir.Kind = switch (op) {
            .zero, .address, .stack => .unmanaged,
            .load => .borrowed,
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

    /// Goes on in a new block, unless the condition holds. Then the program
    /// ends in a function of the runtime.
    fn failIf(body: *Body, condition: Value, f: Runtime, args: []const Value) Allocator.Error!void {
        const here = body.b.block;
        const bad = try body.b.startBlock(&.{});
        try body.effect(.{ .call = .{ .function = try body.l.runtimeFunction(f), .args = try body.l.module.arena.dupe(Value, args) } });
        try body.end(.@"unreachable");
        const good = try body.b.addBlock(&.{});
        body.b.block = here;
        try body.end(.{ .cond_br = .{ .condition = condition, .then = .{ .block = bad }, .@"else" = .{ .block = good } } });
        body.b.block = good;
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
        if (p.kind() == .local and body.not_null.isSet(p.index())) return v;
        try body.failIf(try body.add(.{ .eq = .{ .a = v, .b = try body.add(.zero, body.typed(v).type) } }, .i1), .zgo_panic_nil, &.{});
        return v;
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
        const zero = try body.add(.zero, t);
        if (body.variables.get(in)) |variable| {
            try body.effect(.{ .ref_store = .{ .value = zero, .address = variable } });
            return variable;
        }
        const variable = try body.stack(t);
        try body.effect(.{ .store = .{ .value = zero, .address = variable } });
        return variable;
    }

    fn load(body: *Body, t: mir.Type, address: Value) Allocator.Error!Value {
        return body.add(.{ .load = .{ .address = address } }, t);
    }

    fn store(body: *Body, v: Value, address: Value) Allocator.Error!void {
        const has_references = body.typed(v).kind != .none;
        try body.effect(if (has_references) .{ .ref_store = .{ .value = v, .address = address } } else .{ .store = .{ .value = v, .address = address } });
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
        const m = try body.l.typeOf(t);
        const copy = try body.stack(m);
        try body.effect(.{ .store = .{ .value = x, .address = copy } });
        return body.load(try body.l.typeOf(array.elem), try body.at(copy, i, array.elem));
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

    // Interfaces

    /// The address of the descriptor of a type.
    fn descriptor(body: *Body, t: TypeIndex) Allocator.Error!Value {
        const l = body.l;
        try l.descriptors.put(l.module.arena, t, {});
        const symbol = try layout.descriptorSymbol(l.module.arena, l.texts[@backingInt(t)]);
        return body.add(.{ .address = .{ .symbol = .{ .name = symbol } } }, .ptr);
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
        const target = l.file.typ(l.file.underlying(o.type)).*;
        if (target == .interface and target.interface.len > 0) return l.unsupported("an assertion to an interface with methods", .{});
        const t = try l.typeOf(o.type);
        const x = try body.value(o.x);
        const dynamic = try body.dynamicType(from, x);
        const wanted: mir.Op.Binary = .{ .a = dynamic, .b = if (target == .interface) try body.add(.zero, .ptr) else try body.descriptor(o.type) };
        const is_nil_interface = target == .interface;
        if (!comma_ok) {
            try body.failIf(
                try body.add(if (is_nil_interface) .{ .eq = wanted } else .{ .ne = wanted }, .i1),
                .zgo_panic_assertion,
                &.{ try body.descriptor(from), dynamic, try body.descriptor(o.type) },
            );
            return body.one(try body.content(o.type, t, dynamic, x));
        }
        const ok = try body.add(if (is_nil_interface) .{ .ne = wanted } else .{ .eq = wanted }, .i1);
        const here = body.b.block;
        const found = try body.b.startBlock(&.{});
        const v = try body.content(o.type, t, dynamic, x);
        const next = try body.b.addBlock(&.{l.typed(t, .owned)});
        try body.end(.{ .br = .{ .to = try body.edgeWith(next, v) } });
        body.b.block = here;
        const zero = try body.add(.zero, t);
        try body.end(.{ .cond_br = .{ .condition = ok, .then = .{ .block = found }, .@"else" = try body.edgeWith(next, zero) } });
        body.b.block = next;
        return body.scratch.dupe(Value, &.{ body.b.param(0), ok });
    }

    /// The value in the interface `x` as one of the type `t`, which is that of
    /// the value or an interface without methods.
    fn content(body: *Body, t: TypeIndex, m: mir.Type, dynamic: Value, x: Value) Error!Value {
        const data = try body.partOf(x, 1);
        const file = body.l.file;
        if (file.typ(file.underlying(t)).* == .interface) return body.make(m, &.{ dynamic, data });
        if (body.l.layouts.of(t).isDirect()) return body.around(m, data);
        return body.load(m, data);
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
        if (under == .string) return body.l.unsupported("the concatenation of strings", .{});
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
            return body.l.unsupported("a comparison of values of type {s}", .{body.l.texts[@backingInt(t)]});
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

    fn conversion(body: *Body, from: TypeIndex, to: TypeIndex, x: Value) Error!Value {
        const a = body.l.file.underlying(from);
        const b = body.l.file.underlying(to);
        const m = try body.l.typeOf(from);
        const n = try body.l.typeOf(to);
        const o: mir.Op.Unary = .{ .a = x };
        if (!a.isNumber() or !b.isNumber()) {
            // Between a pointer and an `unsafe.Pointer`.
            if (m == n and m == .ref) return x;
            return body.l.unsupported("a conversion from {s} to {s}", .{ body.l.texts[@backingInt(from)], body.l.texts[@backingInt(to)] });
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

    // Calls

    fn callFunction(body: *Body, call: gsir.Op.Call, result: TypeIndex) Error![]const Value {
        switch (call.callee) {
            .value => |callee| {
                if (callee.kind() != .function) return body.l.unsupported("a call of a function value", .{});
                const i = try body.l.function(callee.index());
                const args = try body.valuesOf(call.args);
                return body.b.add(.{ .call = .{ .function = i, .args = args } }, body.l.module.functionAt(i).signature.results);
            },
            .invoke => return body.l.unsupported("a call of an interface method", .{}),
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
                    if (t != .string and file.typ(t).* != .slice) return body.l.unsupported("the builtin {t} for a value of type {s}", .{ builtin, body.l.texts[@backingInt(t)] });
                    return body.one(try body.partOf(try body.value(call.args[0]), if (builtin == .len) 1 else 2));
                },
                else => return body.l.unsupported("the builtin {t}", .{builtin}),
            },
        }
    }
};

// src/codegen/llvm/function_test.zig compares lowered functions with stock Go.

const testing = std.testing;

/// Lowers a function `p.f` without parameters, and expects an error.
fn expectUnsupported(expected: []const u8, body: []const gsir.Instruction) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file: gsir.File = .{
        .strings = &.{ "", "p.f", "f.go", "p.external", "p.closure", "p.variable" },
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
        .globals = &.{.{
            .symbol = @fromBackingInt(5),
            .package = .own,
            .type = @fromBackingInt(TypeIndex.first + 1),
            .defined = true,
            .link_name = .empty,
            .embeds = &.{},
            .pos = .{},
        }},
        .functions = &.{ testFunction(1, .defined, &.{}, &.{body}), testFunction(3, .external, &.{}, &.{}), testFunction(4, .defined, &.{
            .{ .name = .empty, .type = .int },
        }, &.{}) },
    };
    var problem: gsir.Problem = .{};
    try testing.expectError(error.Unsupported, lower(arena.allocator(), testing.allocator, &file, &problem));
    const text = try std.fmt.allocPrint(arena.allocator(), "f.go:7:9: {s} is not supported yet", .{expected});
    try testing.expectEqualStrings(text, problem.text);
}

fn testFunction(name: u32, kind: gsir.Function.Kind, free: []const gsir.Function.Variable, blocks: []const []const gsir.Instruction) gsir.Function {
    return .{
        .symbol = @fromBackingInt(name),
        .package = .none,
        .kind = kind,
        .flags = .{},
        .type = @fromBackingInt(TypeIndex.first),
        .link_name = .empty,
        .pos = .{},
        .params = &.{},
        .free = free,
        .parent = .none,
        .blocks = blocks,
    };
}

const test_pos: gsir.Position = .{ .file = @fromBackingInt(1), .line = 7, .column = 9 };

test "an instruction that is not supported yet gives an error that names it" {
    inline for (@typeInfo(gsir.Op).@"union".field_names) |name| {
        if (comptime isSupported(@field(Code, name))) continue;
        // `lower` does not look at the operands.
        try expectUnsupported(name, &.{.{ .pos = test_pos, .op = @unionInit(gsir.Op, name, undefined) }});
    }
}

test "operands, types and calls that are not supported yet give an error" {
    const int: Operand = .init(.constant, 0);
    const string: Operand = .init(.constant, 1);
    const no_string: Operand = .init(.constant, 2);
    const no_shape: Operand = .init(.constant, 3);
    const shape: TypeIndex = @fromBackingInt(TypeIndex.first + 2);
    const function: Operand = .init(.function, 0);
    const Case = struct { []const u8, TypeIndex, gsir.Op };
    const cases: []const Case = &.{
        .{ "an address as a constant", .unsafe_pointer, .{ .changetype = .init(.constant, 5) } },
        .{ "a string constant", .string, .{ .changetype = string } },
        .{ "a comparison of values of type string", .bool, .{ .eql = .{ .x = no_string, .y = no_string } } },
        .{ "the concatenation of strings", .string, .{ .add = .{ .x = no_string, .y = no_string } } },
        .{ "the builtin len for a value of type map[int]int", .int, .{ .call = .{ .callee = .{ .builtin = .len }, .args = &.{.init(.constant, 4)} } } },
        .{ "a conversion from int to string", .string, .{ .convert = int } },
        .{ "an assertion to an interface with methods", shape, .{ .typeassert = .{ .x = no_shape, .type = shape } } },
        .{ "a package-level variable", .int, .{ .neg = .init(.global, 0) } },
        .{ "a function as a value", .int, .{ .neg = function } },
        .{ "a call of a function value", .none, .{ .call = .{ .callee = .{ .value = int }, .args = &.{} } } },
        .{ "a call of an interface method", .none, .{ .call = .{ .callee = .{ .invoke = .{ .value = int, .method = 0 } }, .args = &.{} } } },
        .{ "p.external, a function without a body,", .none, .{ .call = .{ .callee = .{ .value = .init(.function, 1) }, .args = &.{} } } },
        .{ "the closure p.closure", .none, .{ .call = .{ .callee = .{ .value = .init(.function, 2) }, .args = &.{} } } },
    };
    for (cases) |case| try expectUnsupported(case[0], &.{.{ .pos = test_pos, .type = case[1], .op = case[2] }});

    for (std.enums.values(gsir.Builtin)) |builtin| switch (builtin) {
        .complex, .real, .imag, .len, .cap => {},
        else => {
            var buffer: [64]u8 = undefined;
            try expectUnsupported(try std.fmt.bufPrint(&buffer, "the builtin {t}", .{builtin}), &.{.{
                .pos = test_pos,
                .op = .{ .call = .{ .callee = .{ .builtin = builtin }, .args = &.{} } },
            }});
        },
    };
}
