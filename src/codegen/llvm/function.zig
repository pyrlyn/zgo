//! Makes LLVM IR from MIR. docs/abi.md describes how functions call each
//! other, and docs/mir.md what the operations mean.

const std = @import("std");
const c = @import("c.zig");
const llvm = @import("llvm.zig");
const mir = @import("../../mir/mir.zig");
const Graph = @import("../../graph.zig").Graph;
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{Unsupported};

/// Adds the functions of a verified MIR module to `module`, which has none of
/// them yet. If something is not supported yet, `problem` says what. Its text
/// is in the arena of `m`.
pub fn generate(module: llvm.Module, gpa: Allocator, m: *const mir.Module, problem: *mir.Problem) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var g: Generator = .{
        .module = module,
        .context = module.context,
        .m = m,
        .problem = problem,
        .aggregates = try gpa.alloc(*llvm.Type, m.aggregates.items.len),
        .functions = &.{},
    };
    defer gpa.free(g.aggregates);
    // An aggregate comes after the types of its parts.
    for (m.aggregates.items, g.aggregates) |info, *t| {
        _ = scratch.reset(.retain_capacity);
        t.* = switch (info.aggregate) {
            .@"struct" => |parts| g.context.structType(try g.typesOf(scratch.allocator(), parts)),
            .array => |array| llvm.arrayType(g.typeOf(array.elem), array.len),
        };
    }
    g.functions = try gpa.alloc(*llvm.Value, m.functions.items.len);
    defer gpa.free(g.functions);
    for (m.functions.items, g.functions) |*f, *function| {
        _ = scratch.reset(.retain_capacity);
        function.* = try g.declare(scratch.allocator(), f);
    }
    for (m.functions.items, g.functions) |*f, function| {
        if (f.blocks.items.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        try g.define(scratch.allocator(), f, function);
    }
}

/// Whether there is code for an operation.
pub fn isSupported(op: std.meta.Tag(mir.Op)) bool {
    return switch (op) {
        .int, .float, .zero => true,
        .add, .sub, .mul, .sdiv, .udiv, .srem, .urem, .@"and", .@"or", .xor, .shl, .lshr, .ashr => true,
        .fadd, .fsub, .fmul, .fdiv, .fneg, .fmin, .fmax => true,
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => true,
        .feq, .fne, .flt, .fle, .fgt, .fge => true,
        .trunc, .zext, .sext, .fptrunc, .fpext, .fptosi, .fptoui, .sitofp, .uitofp, .ptrtoint, .inttoptr => true,
        .select, .make, .extract, .insert, .unpack => true,
        .call, .br, .cond_br, .@"switch", .ret, .@"unreachable" => true,
        .address, .bytes, .stack, .alloc, .offset, .load, .store, .ref_store, .move, .clear => true,
        .function => false,
        .retain, .retain_n, .release => false,
        .call_indirect, .defer_push, .yield => false,
        .@"resume", .invoke, .invoke_indirect, .nil_check, .bounds_check, .defer_run => false,
    };
}

const Generator = struct {
    module: llvm.Module,
    context: *llvm.Context,
    m: *const mir.Module,
    problem: *mir.Problem,
    /// By the number of the type from `mir.Type.first` on.
    aggregates: []*llvm.Type,
    /// By `mir.FunctionIndex`.
    functions: []*llvm.Value,

    fn unsupported(g: *Generator, f: *const mir.Function, comptime format: []const u8, args: anytype) Error {
        g.problem.* = .{ .text = try std.fmt.allocPrint(g.m.arena, "{s}: " ++ format ++ " is not supported yet", .{f.name} ++ args) };
        return error.Unsupported;
    }

    fn typeOf(g: *const Generator, t: mir.Type) *llvm.Type {
        return switch (t) {
            .i1, .i8, .i16, .i32, .i64 => g.context.intType(t.bits().?),
            .f32 => g.context.floatType(),
            .f64 => g.context.doubleType(),
            .ptr, .ref => g.context.pointerType(),
            _ => g.aggregates[@backingInt(t) - mir.Type.first],
        };
    }

    fn typesOf(g: *const Generator, arena: Allocator, types: []const mir.Type) Allocator.Error![]const *llvm.Type {
        const result = try arena.alloc(*llvm.Type, types.len);
        for (types, result) |t, *r| r.* = g.typeOf(t);
        return result;
    }

    /// The function of the runtime for new objects.
    fn alloc(g: *Generator) *llvm.Value {
        const pointer = g.context.pointerType();
        const function = g.module.findFunction("zgo_alloc") orelse g.module.addFunction("zgo_alloc", llvm.functionType(pointer, &.{ pointer, g.context.intType(64) }));
        // It ends the program if there is no memory.
        g.context.promise(function, .nounwind);
        return function;
    }

    fn declare(g: *Generator, arena: Allocator, f: *const mir.Function) Error!*llvm.Value {
        const signature = f.signature;
        const params = try arena.alloc(*llvm.Type, signature.params.len);
        for (signature.params, params) |p, *t| t.* = g.typeOf(p.type);
        if (signature.c_abi) {
            // LLVM leaves the rest of C's convention to the frontend.
            if (signature.results.len > 2) return g.unsupported(f, "a C function with {d} results", .{signature.results.len});
            for ([_][]const mir.Typed{ signature.params, signature.results }) |list| for (list) |v| switch (v.type) {
                .i32, .i64, .f32, .f64, .ptr, .ref => {},
                else => return g.unsupported(f, "a C function with a small integer or an aggregate", .{}),
            };
        }
        const name = try arena.dupeSentinel(u8, f.name, 0);
        const function = g.module.addFunction(name, llvm.functionType(try g.resultType(arena, f), params));
        if (!signature.c_abi) {
            llvm.setConvention(function, .fast);
            llvm.hide(function);
        }
        if (f.shared) g.module.share(function, name);
        // The verifier of MIR allows no way for a panic to leave such a
        // function: only functions like it are called without `invoke`.
        if (signature.nounwind) g.context.promise(function, .nounwind);
        // The verifier rejects a `ret` in such a function.
        if (signature.noreturn) {
            g.context.promise(function, .noreturn);
            // Not a promise: the program calls it once at most.
            g.context.promise(function, .cold);
        }
        return function;
    }

    fn resultType(g: *const Generator, arena: Allocator, f: *const mir.Function) Allocator.Error!*llvm.Type {
        const results = f.signature.results;
        if (results.len == 0) return g.context.voidType();
        if (results.len == 1) return g.typeOf(results[0].type);
        const types = try arena.alloc(*llvm.Type, results.len);
        for (results, types) |r, *t| t.* = g.typeOf(r.type);
        return g.context.structType(types);
    }

    fn define(g: *Generator, arena: Allocator, f: *const mir.Function, function: *llvm.Value) Error!void {
        for (f.blocks.items) |block| for (block.instructions.items) |in| {
            if (!isSupported(in.op)) return g.unsupported(f, "{t}", .{in.op});
        };
        var body: Body = .{
            .g = g,
            .arena = arena,
            .f = f,
            .function = function,
            .b = .init(g.context),
            .values = try arena.alloc(*llvm.Value, f.values.items.len),
            .blocks = try arena.alloc(*llvm.BasicBlock, f.blocks.items.len),
        };
        defer body.b.deinit();

        // In this order, a value is defined before its uses in other blocks.
        const graph: Graph = try .init(arena, try f.successors(arena));
        for (graph.order) |i| {
            body.blocks[i] = body.b.startBlock(function, "");
            for (f.blocks.items[i].params, 0..) |param, p| {
                body.values[@backingInt(param)] = if (i == 0) llvm.param(function, p) else body.b.phi(g.typeOf(f.typeOf(param).type));
            }
        }
        // In the entry block, so that a loop does not make room again.
        for (graph.order) |i| for (f.blocks.items[i].instructions.items) |in| if (in.op == .stack) {
            body.b.moveTo(body.blocks[0]);
            body.values[@backingInt(in.results[0])] = body.b.alloca(g.typeOf(in.op.stack.type), "");
        };
        for (graph.order) |i| {
            body.b.moveTo(body.blocks[i]);
            for (f.blocks.items[i].instructions.items) |*in| {
                if (in.op.isTerminator()) try body.terminator(in) else try body.instruction(in);
            }
        }
    }
};

/// Makes the code of one function.
const Body = struct {
    g: *Generator,
    arena: Allocator,
    f: *const mir.Function,
    function: *llvm.Value,
    b: llvm.Builder,
    values: []*llvm.Value,
    blocks: []*llvm.BasicBlock,

    fn value(body: *const Body, v: mir.Value) *llvm.Value {
        return body.values[@backingInt(v)];
    }

    fn valuesOf(body: *const Body, list: []const mir.Value) Allocator.Error![]const *llvm.Value {
        const result = try body.arena.alloc(*llvm.Value, list.len);
        for (list, result) |v, *r| r.* = body.value(v);
        return result;
    }

    fn typeOf(body: *const Body, v: mir.Value) *llvm.Type {
        return body.g.typeOf(body.f.typeOf(v).type);
    }

    fn instruction(body: *Body, in: *const mir.Instruction) Error!void {
        const b = body.b;
        switch (in.op) {
            .unpack => |o| {
                for (in.results, 0..) |r, i| body.values[@backingInt(r)] = b.extract(body.value(o.aggregate), @intCast(i));
                return;
            },
            .call => |o| {
                const result = b.call(body.g.functions[@backingInt(o.function)], try body.valuesOf(o.args));
                if (in.results.len == 1) body.values[@backingInt(in.results[0])] = result;
                if (in.results.len > 1) for (in.results, 0..) |r, i| {
                    body.values[@backingInt(r)] = b.extract(result, @intCast(i));
                };
                return;
            },
            // Nothing counts references yet, so there is nothing to release.
            inline .store, .ref_store => |o| return b.store(body.value(o.value), body.value(o.address)),
            // Already in the entry block.
            .stack => return,
            // The two pieces of memory can overlap.
            .move => |o| {
                const move = body.g.module.intrinsic("llvm.memmove", &.{ body.typeOf(o.to), body.typeOf(o.from), body.typeOf(o.bytes) });
                _ = b.call(move, &.{ body.value(o.to), body.value(o.from), body.value(o.bytes), llvm.constInt(body.g.context.intType(1), 0) });
                return;
            },
            .clear => |o| {
                const set = body.g.module.intrinsic("llvm.memset", &.{ body.typeOf(o.address), body.typeOf(o.bytes) });
                const zero = llvm.constInt(body.g.context.intType(8), 0);
                _ = b.call(set, &.{ body.value(o.address), zero, body.value(o.bytes), llvm.constInt(body.g.context.intType(1), 0) });
                return;
            },
            else => {},
        }
        const t = body.typeOf(in.results[0]);
        body.values[@backingInt(in.results[0])] = switch (in.op) {
            .int => |o| llvm.constInt(t, @bitCast(o.value)),
            .float => |o| llvm.constBits(t, llvm.constInt(
                body.g.context.intType(if (body.f.typeOf(in.results[0]).type == .f32) 32 else 64),
                @backingInt(o.bits),
            )),
            .zero => llvm.constZero(t),
            .address => |o| body.g.module.external(try body.arena.dupeSentinel(u8, o.symbol.name, 0)),
            .bytes => |o| body.g.module.addBytes(o.content.text),

            // Without `nsw` or `nuw`, because integers wrap in Go.
            inline .add,
            .sub,
            .mul,
            .udiv,
            .urem,
            .@"and",
            .@"or",
            .xor,
            .fadd,
            .fsub,
            .fmul,
            .fdiv,
            => |o, op| b.binary(@field(c.Opcode, @tagName(op)), body.value(o.a), body.value(o.b)),
            // Undefined in LLVM if the count is too large. Processors have
            // this rule as well.
            inline .shl, .lshr, .ashr => |o, op| b.binary(
                @field(c.Opcode, @tagName(op)),
                body.value(o.a),
                b.binary(.@"and", body.value(o.b), llvm.constInt(t, body.f.typeOf(o.b).type.bits().? - 1)),
            ),
            // The smallest number divided by -1 is undefined in LLVM.
            .sdiv => |o| divided: {
                const is_minus_one = b.icmp(.eq, body.value(o.b), llvm.constInt(t, std.math.maxInt(u64)));
                const quotient = b.binary(.sdiv, body.value(o.a), b.select(is_minus_one, llvm.constInt(t, 1), body.value(o.b)));
                break :divided b.select(is_minus_one, b.binary(.sub, llvm.constInt(t, 0), body.value(o.a)), quotient);
            },
            .srem => |o| remainder: {
                // The remainder is 0 for both.
                const is_minus_one = b.icmp(.eq, body.value(o.b), llvm.constInt(t, std.math.maxInt(u64)));
                break :remainder b.binary(.srem, body.value(o.a), b.select(is_minus_one, llvm.constInt(t, 1), body.value(o.b)));
            },
            .fneg => |o| b.fneg(body.value(o.a)),

            inline .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => |o, op| b.icmp(
                @field(c.IntPredicate, @tagName(op)),
                body.value(o.a),
                body.value(o.b),
            ),
            .feq => |o| b.fcmp(.oeq, body.value(o.a), body.value(o.b)),
            .fne => |o| b.fcmp(.une, body.value(o.a), body.value(o.b)),
            .flt => |o| b.fcmp(.olt, body.value(o.a), body.value(o.b)),
            .fle => |o| b.fcmp(.ole, body.value(o.a), body.value(o.b)),
            .fgt => |o| b.fcmp(.ogt, body.value(o.a), body.value(o.b)),
            .fge => |o| b.fcmp(.oge, body.value(o.a), body.value(o.b)),

            inline .trunc, .zext, .sext, .fptrunc, .fpext, .sitofp, .uitofp, .ptrtoint, .inttoptr => |o, op| b.cast(
                @field(c.Opcode, @tagName(op)),
                body.value(o.a),
                t,
            ),
            // LLVM's instructions are undefined for a number out of range.
            inline .fptosi, .fptoui => |o, op| b.call(
                body.g.module.intrinsic("llvm." ++ @tagName(op) ++ ".sat", &.{ t, body.typeOf(o.a) }),
                &.{body.value(o.a)},
            ),

            // With Go's rules: a NaN wins, and -0 is smaller than 0.
            inline .fmin, .fmax => |o, op| b.call(
                body.g.module.intrinsic(if (op == .fmin) "llvm.minimum" else "llvm.maximum", &.{t}),
                &.{ body.value(o.a), body.value(o.b) },
            ),

            .select => |o| b.select(body.value(o.condition), body.value(o.then), body.value(o.@"else")),
            .make => |o| b.make(t, try body.valuesOf(o.parts)),
            .extract => |o| b.extract(body.value(o.aggregate), o.index),
            .insert => |o| b.insert(body.value(o.aggregate), body.value(o.part), o.index),

            .alloc => |o| b.call(body.g.alloc(), &.{
                body.g.module.external(try body.arena.dupeSentinel(u8, o.descriptor.name, 0)),
                body.value(o.count),
            }),
            .offset => |o| b.offset(body.g.context.intType(8), body.value(o.base), body.value(o.bytes)),
            .load => |o| b.load(t, body.value(o.address), ""),
            else => unreachable,
        };
    }

    fn terminator(body: *Body, in: *const mir.Instruction) Error!void {
        const b = body.b;
        var edges: std.ArrayList(mir.Edge) = .empty;
        try in.op.edges(body.arena, &edges);
        const targets = try body.arena.alloc(*llvm.BasicBlock, edges.items.len);
        // Two edges to one block have the same arguments. A phi has a value for
        // each of them.
        for (edges.items, targets) |edge, *target| {
            target.* = body.blocks[@backingInt(edge.block)];
            for (body.f.blocks.items[@backingInt(edge.block)].params, edge.args) |param, arg| {
                llvm.addIncoming(body.value(param), body.value(arg), b.currentBlock());
            }
        }
        switch (in.op) {
            .br => b.br(targets[0]),
            .cond_br => |o| b.condBr(body.value(o.condition), targets[0], targets[1]),
            .@"switch" => |o| {
                const values = try body.arena.alloc(*llvm.Value, o.cases.len);
                for (o.cases, values) |case, *v| v.* = llvm.constInt(body.typeOf(o.value), @bitCast(case.value));
                b.@"switch"(body.value(o.value), targets[o.cases.len], values, targets[0..o.cases.len]);
            },
            .ret => |o| switch (o.values.len) {
                0 => b.retVoid(),
                1 => b.ret(body.value(o.values[0])),
                else => b.ret(b.make(try body.g.resultType(body.arena, body.f), try body.valuesOf(o.values))),
            },
            .@"unreachable" => b.@"unreachable"(),
            else => unreachable,
        }
    }
};
