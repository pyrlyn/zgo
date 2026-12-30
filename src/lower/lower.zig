//! Makes MIR from a GSIR file. docs/mir.md describes the result.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const mir = @import("../mir/mir.zig");
const Graph = @import("../graph.zig").Graph;
const Allocator = std.mem.Allocator;
const Code = gsir.Op.Code;
const Operand = gsir.Operand;
const TypeIndex = gsir.TypeIndex;
const Value = mir.Value;

pub const Error = Allocator.Error || error{Unsupported};

/// Lowers the functions with a body in a verified file. The result refers to
/// the names in the file. If something in it is not supported yet, `problem`
/// says what and where.
pub fn lower(arena: Allocator, gpa: Allocator, file: *const gsir.File, problem: *gsir.Problem) Error!mir.Module {
    var l: Lowering = .{
        .file = file,
        .module = .{ .arena = arena },
        .functions = try arena.alloc(?mir.FunctionIndex, file.functions.len),
        .problem = problem,
    };
    @memset(l.functions, null);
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
    return l.module;
}

/// Whether there is code for an instruction, for some types at least.
fn isSupported(code: Code) bool {
    return switch (code) {
        .phi, .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot, .shl, .shr => true,
        .eql, .neq, .lss, .leq, .gtr, .geq, .not, .neg, .com, .changetype, .convert => true,
        .extract, .call, .jump, .@"if", .@"return" => true,
        .local, .new, .load, .store => false,
        .changeinterface, .slicetoarray, .makeinterface, .typeassert, .typeassertok => false,
        .makeclosure, .makeslice, .makemap, .makechan, .slice => false,
        .fieldaddr, .field, .indexaddr, .index => false,
        .lookup, .lookupok, .mapupdate, .range, .next => false,
        .recv, .recvok, .send, .select, .trysel => false,
        .go, .@"defer", .rundefers, .panic => false,
    };
}

/// Functions of the runtime that lowering calls. runtime/arithmetic.zig has
/// them.
const Runtime = enum {
    zgo_complex_div,
    zgo_panic_divide,
    zgo_panic_shift,

    fn signature(f: Runtime) mir.Signature {
        const f64s: []const mir.Typed = &.{ .{ .type = .f64 }, .{ .type = .f64 }, .{ .type = .f64 }, .{ .type = .f64 } };
        return switch (f) {
            .zgo_complex_div => .{ .params = f64s, .results = f64s[0..2], .nounwind = true, .c_abi = true },
            .zgo_panic_divide, .zgo_panic_shift => .{ .nounwind = true, .noreturn = true, .c_abi = true },
        };
    }
};

const Lowering = struct {
    file: *const gsir.File,
    module: mir.Module,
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

    fn typeText(l: *Lowering, t: TypeIndex) Allocator.Error![]const u8 {
        return (try gsir.typeTexts(l.module.arena, l.file))[@backingInt(t)];
    }

    /// The type of a value in MIR.
    fn typeOf(l: *Lowering, t: TypeIndex) Error!mir.Type {
        return switch (l.file.underlying(t)) {
            .bool => .i1,
            .int8, .uint8 => .i8,
            .int16, .uint16 => .i16,
            .int32, .uint32 => .i32,
            // Every target has 64 bits.
            .int, .int64, .uint, .uint64, .uintptr => .i64,
            .float32 => .f32,
            .float64 => .f64,
            .complex64 => l.module.aggregateType(.{ .@"struct" = &.{ .f32, .f32 } }),
            .complex128 => l.module.aggregateType(.{ .@"struct" = &.{ .f64, .f64 } }),
            else => l.unsupported("a value of type {s}", .{try l.typeText(t)}),
        };
    }

    fn typesOf(l: *Lowering, types: []const TypeIndex) Error![]const mir.Typed {
        const result = try l.module.arena.alloc(mir.Typed, types.len);
        for (types, result) |t, *typed| typed.* = .{ .type = try l.typeOf(t) };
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
            .params = try l.typesOf(func.params),
            .results = try l.typesOf(func.results),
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
                params = try body.l.typesOf(phis);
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
            next += 1;
        }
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
                else => unreachable,
            }),
            .float => |x| body.float(t, x),
            .complex => |x| body.complex(t, .{ try body.float(body.partType(t), x[0]), try body.float(body.partType(t), x[1]) }),
            .string => unreachable,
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

    fn add(body: *Body, op: mir.Op, t: mir.Type) Allocator.Error!Value {
        return body.b.addOne(op, .{ .type = t });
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
    fn failIf(body: *Body, condition: Value, f: Runtime) Allocator.Error!void {
        const here = body.b.block;
        const bad = try body.b.startBlock(&.{});
        _ = try body.b.add(.{ .call = .{ .function = try body.l.runtimeFunction(f), .args = &.{} } }, &.{});
        try body.end(.@"unreachable");
        const good = try body.b.addBlock(&.{});
        body.b.block = here;
        try body.end(.{ .cond_br = .{ .condition = condition, .then = .{ .block = bad }, .@"else" = .{ .block = good } } });
        body.b.block = good;
    }

    // Complex numbers

    fn partType(body: *Body, t: mir.Type) mir.Type {
        return body.l.module.aggregateOf(t).?.@"struct"[0];
    }

    fn partsOf(body: *Body, t: mir.Type, v: Value) Allocator.Error![2]Value {
        var result: [2]Value = undefined;
        for (&result, 0..) |*part, i| {
            part.* = try body.add(.{ .extract = .{ .aggregate = v, .index = @intCast(i) } }, body.partType(t));
        }
        return result;
    }

    fn complex(body: *Body, t: mir.Type, parts: [2]Value) Allocator.Error!Value {
        return body.add(.{ .make = .{ .parts = try body.l.module.arena.dupe(Value, &parts) } }, t);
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
        const a = try body.partsOf(t, x);
        const b = try body.partsOf(t, y);
        switch (code) {
            .add, .sub => {
                var parts: [2]Value = undefined;
                for (&parts, a, b) |*part, c, d| {
                    part.* = try body.add(if (code == .add) .{ .fadd = .{ .a = c, .b = d } } else .{ .fsub = .{ .a = c, .b = d } }, p);
                }
                return body.complex(t, parts);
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
                return body.complex(t, try body.converted(parts, .f64, p));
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
            .quo, .rem => try body.failIf(try body.add(.{ .eq = .{ .a = y, .b = try body.int(m, 0) } }, .i1), .zgo_panic_divide),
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
        var parts = try body.partsOf(m, x);
        for (&parts) |*part| part.* = try body.add(.{ .fneg = .{ .a = part.* } }, body.partType(m));
        return body.complex(m, parts);
    }

    fn shift(body: *Body, code: Code, t: TypeIndex, o: gsir.Op.Binary) Error!Value {
        const file = body.l.file;
        const m = try body.l.typeOf(t);
        const count_type = file.underlying(body.typeOf(o.y));
        const c = try body.l.typeOf(count_type);
        const x = try body.value(o.x);
        const count = try body.value(o.y);
        if (count_type.isSigned() and o.y.kind() != .constant) {
            try body.failIf(try body.add(.{ .slt = .{ .a = count, .b = try body.int(c, 0) } }, .i1), .zgo_panic_shift);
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

    fn comparison(body: *Body, code: Code, o: gsir.Op.Binary) Error!Value {
        const t = body.typeOf(o.x);
        const under = body.l.file.underlying(t);
        const m = try body.l.typeOf(t);
        const v: mir.Op.Binary = .{ .a = try body.value(o.x), .b = try body.value(o.y) };
        if (under.isComplex()) {
            const a = try body.partsOf(m, v.a);
            const b = try body.partsOf(m, v.b);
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
        if (a.isInteger() and b.isInteger()) return body.resized(x, m, n, a.isSigned());
        if (a.isInteger() and b.isFloat()) return body.add(if (a.isSigned()) .{ .sitofp = o } else .{ .uitofp = o }, n);
        if (a.isFloat() and b.isInteger()) return body.add(if (b.isSigned()) .{ .fptosi = o } else .{ .fptoui = o }, n);
        if (a.isFloat() and b.isFloat()) {
            if (m == n) return x;
            return body.add(if (n == .f64) .{ .fpext = o } else .{ .fptrunc = o }, n);
        }
        if (m == n) return x;
        // Only complex numbers are left.
        return body.complex(n, try body.converted(try body.partsOf(m, x), body.partType(m), body.partType(n)));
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
                .complex => return body.one(try body.complex(
                    try body.l.typeOf(result),
                    .{ try body.value(call.args[0]), try body.value(call.args[1]) },
                )),
                .real, .imag => {
                    const m = try body.l.typeOf(body.typeOf(call.args[0]));
                    const parts = try body.partsOf(m, try body.value(call.args[0]));
                    return body.one(parts[@intFromBool(builtin == .imag)]);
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
        }),
        .constants = &.{
            .{ .type = .int, .value = .{ .int = 1 } },
            .{ .type = .string, .value = .{ .string = .empty } },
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
    const function: Operand = .init(.function, 0);
    const Case = struct { []const u8, TypeIndex, gsir.Op };
    const cases: []const Case = &.{
        .{ "a value of type string", .bool, .{ .eql = .{ .x = string, .y = string } } },
        .{ "a value of type string", .string, .{ .convert = int } },
        .{ "a value of type *int", @fromBackingInt(TypeIndex.first + 1), .{ .changetype = int } },
        .{ "a package-level variable", .int, .{ .neg = .init(.global, 0) } },
        .{ "a function as a value", .int, .{ .neg = function } },
        .{ "a call of a function value", .none, .{ .call = .{ .callee = .{ .value = int }, .args = &.{} } } },
        .{ "a call of an interface method", .none, .{ .call = .{ .callee = .{ .invoke = .{ .value = int, .method = 0 } }, .args = &.{} } } },
        .{ "p.external, a function without a body,", .none, .{ .call = .{ .callee = .{ .value = .init(.function, 1) }, .args = &.{} } } },
        .{ "the closure p.closure", .none, .{ .call = .{ .callee = .{ .value = .init(.function, 2) }, .args = &.{} } } },
    };
    for (cases) |case| try expectUnsupported(case[0], &.{.{ .pos = test_pos, .type = case[1], .op = case[2] }});

    for (std.enums.values(gsir.Builtin)) |builtin| switch (builtin) {
        .complex, .real, .imag => {},
        else => {
            var buffer: [64]u8 = undefined;
            try expectUnsupported(try std.fmt.bufPrint(&buffer, "the builtin {t}", .{builtin}), &.{.{
                .pos = test_pos,
                .op = .{ .call = .{ .callee = .{ .builtin = builtin }, .args = &.{} } },
            }});
        },
    };
}
