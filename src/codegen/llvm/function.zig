//! Makes LLVM IR from MIR. docs/abi.md describes how functions call each
//! other, and docs/mir.md what the operations mean.

const std = @import("std");
const abi = @import("abi");
const c = @import("c.zig");
const llvm = @import("llvm.zig");
const Debug = @import("debug.zig").Debug;
const Scope = @import("debug.zig").Scope;
const mir = @import("../../mir/mir.zig");
const Graph = @import("../../graph.zig").Graph;
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{Unsupported};

/// Adds the functions and data of a verified MIR module to `module`, which has none of
/// them yet. If something is not supported yet, `problem` says what. Its text
/// is in the arena of `m`.
pub fn generate(module: llvm.Module, gpa: Allocator, m: *const mir.Module, debug: ?*Debug, checks: bool, problem: *mir.Problem) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var g: Generator = .{
        .module = module,
        .context = module.context,
        .m = m,
        .debug = debug,
        .checks = checks,
        .problem = problem,
        .gpa = gpa,
        .aggregates = try gpa.alloc(*llvm.Type, m.aggregates.items.len),
        .sizes = &.{},
        .functions = &.{},
    };
    defer g.bytes.deinit(gpa);
    defer gpa.free(g.aggregates);
    g.sizes = try gpa.alloc(u64, m.aggregates.items.len);
    defer gpa.free(g.sizes);
    // An aggregate comes after the types of its parts.
    for (m.aggregates.items, g.aggregates, g.sizes) |info, *t, *size| {
        _ = scratch.reset(.retain_capacity);
        t.* = switch (info.aggregate) {
            .@"struct" => |parts| g.context.structType(try g.typesOf(scratch.allocator(), parts)),
            .array => |array| llvm.arrayType(g.typeOf(array.elem), array.len),
        };
        size.* = switch (info.aggregate) {
            .@"struct" => |parts| sum: {
                var sum: u64 = 0;
                for (parts) |part| sum +|= g.scalars(part);
                break :sum sum;
            },
            .array => |array| array.len *| g.scalars(array.elem),
        };
    }
    _ = scratch.reset(.retain_capacity);
    g.functions = try gpa.alloc(*llvm.Value, m.functions.items.len);
    defer gpa.free(g.functions);
    for (m.functions.items, g.functions) |*f, *function| {
        _ = scratch.reset(.retain_capacity);
        function.* = try g.declare(scratch.allocator(), f);
    }
    _ = scratch.reset(.retain_capacity);
    // One can have the address of another.
    const variables = try scratch.allocator().alloc(*llvm.Value, m.data.items.len);
    for (m.data.items, variables) |data, *variable| variable.* = try g.addData(scratch.allocator(), data);
    for (m.data.items, variables) |data, variable| try g.fill(scratch.allocator(), data, variable);
    for (m.functions.items, g.functions, 0..) |*f, function, i| {
        if (f.blocks.items.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        try g.define(scratch.allocator(), @fromBackingInt(@intCast(i)), function);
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
        .address, .bytes, .function, .stack, .local, .alloc, .offset, .load, .store, .move, .clear => true,
        .retain, .retain_n, .transfer, .release, .ref_store, .ref_swap, .put, .take, .keep => true,
        .yield, .@"resume", .invoke, .invoke_indirect => true,
        // Every call at an address can panic, so lowering makes none of these.
        .call_indirect => false,
        .nil_check, .bounds_check => false,
    };
}

const Generator = struct {
    module: llvm.Module,
    context: *llvm.Context,
    m: *const mir.Module,
    debug: ?*Debug,
    /// Whether the code calls the runtime before each access to memory.
    checks: bool,
    problem: *mir.Problem,
    /// By the number of the type from `mir.Type.first` on.
    aggregates: []*llvm.Type,
    /// How many scalars each aggregate has.
    sizes: []u64,
    /// By `mir.FunctionIndex`.
    functions: []*llvm.Value,
    gpa: Allocator,
    /// The constant bytes of the module.
    bytes: std.StringHashMapUnmanaged(*llvm.Value) = .empty,

    /// Equal constants have one address, also without optimizations. A test of package
    /// strings relies on that, as `gc` does the same.
    fn addressOf(g: *Generator, text: []const u8) Allocator.Error!*llvm.Value {
        const entry = try g.bytes.getOrPut(g.gpa, text);
        if (!entry.found_existing) entry.value_ptr.* = g.module.addBytes(text);
        return entry.value_ptr.*;
    }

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

    /// Not 0 for an empty aggregate, since LLVM looks at each of them.
    fn scalars(g: *const Generator, t: mir.Type) u64 {
        return if (@backingInt(t) < mir.Type.first) 1 else @max(1, g.sizes[@backingInt(t) - mir.Type.first]);
    }

    /// Whether a value is the address of memory with it, which does not change
    /// as long as something uses the value. LLVM splits its own aggregates into
    /// scalars, which gets slow for many of them, and then crashes.
    fn isLarge(g: *const Generator, t: mir.Type) bool {
        return g.scalars(t) > 16;
    }

    /// How functions pass and keep a value.
    fn valueType(g: *const Generator, t: mir.Type) *llvm.Type {
        return if (g.isLarge(t)) g.context.pointerType() else g.typeOf(t);
    }

    fn typesOf(g: *const Generator, arena: Allocator, types: []const mir.Type) Allocator.Error![]const *llvm.Type {
        const result = try arena.alloc(*llvm.Type, types.len);
        for (types, result) |t, *r| r.* = g.typeOf(t);
        return result;
    }

    /// A function of the runtime for objects or goroutines.
    fn runtimeFunction(g: *Generator, which: enum { zgo_alloc, zgo_retain, zgo_release, zgo_check, zgo_yield }) *llvm.Value {
        const pointer = g.context.pointerType();
        const size = g.context.intType(64);
        const name = @tagName(which);
        const function = g.module.findFunction(name) orelse g.module.addFunction(name, switch (which) {
            .zgo_alloc => llvm.functionType(pointer, &.{ pointer, size }),
            .zgo_retain, .zgo_check => llvm.functionType(g.context.voidType(), &.{ pointer, size }),
            .zgo_release => llvm.functionType(g.context.voidType(), &.{pointer}),
            .zgo_yield => llvm.functionType(g.context.voidType(), &.{}),
        });
        // `zgo_alloc` ends the program if there is no memory, and none of them
        // calls a function of the program. What runs in other goroutines meanwhile
        // has its own stack.
        g.context.promise(function, .nounwind);
        // At most some calls in 10 ms, so the way around it has to be the fast one.
        if (which == .zgo_yield) g.context.promise(function, .cold);
        return function;
    }

    /// The bytes before `end` that no part has.
    fn gap(g: *const Generator, before: ?mir.Data.Part, end: u64) *llvm.Type {
        return llvm.arrayType(g.context.intType(8), end - if (before) |part| part.end() else 0);
    }

    /// Adds a variable that has a gap and a part for each part, and a last gap.
    fn addData(g: *Generator, arena: Allocator, data: mir.Data) Allocator.Error!*llvm.Value {
        const types = try arena.alloc(*llvm.Type, 2 * data.parts.len + 1);
        var last: ?mir.Data.Part = null;
        for (data.parts, 0..) |part, i| {
            types[2 * i] = g.gap(last, part.offset);
            types[2 * i + 1] = switch (part.value) {
                .int => |int| g.typeOf(int.type),
                .address, .bytes, .function => g.context.pointerType(),
            };
            last = part;
        }
        types[2 * data.parts.len] = g.gap(last, data.size);
        const name = try arena.dupeSentinel(u8, data.name, 0);
        const value_type = g.context.packedType(types);
        return if (data.shared) g.module.addShared(name, value_type, data.alignment) else g.module.addVariable(name, value_type, data.alignment);
    }

    fn fill(g: *Generator, arena: Allocator, data: mir.Data, variable: *llvm.Value) Allocator.Error!void {
        const values = try arena.alloc(*llvm.Value, 2 * data.parts.len + 1);
        var last: ?mir.Data.Part = null;
        for (data.parts, 0..) |part, i| {
            values[2 * i] = llvm.constZero(g.gap(last, part.offset));
            values[2 * i + 1] = switch (part.value) {
                .int => |int| llvm.constInt(g.typeOf(int.type), @bitCast(int.value)),
                .address => |address| g.context.constOffset(
                    g.module.external(try arena.dupeSentinel(u8, address.symbol.name, 0)),
                    address.offset,
                ),
                .bytes => |bytes| try g.addressOf(bytes.text),
                .function => |function| g.functions[@backingInt(function)],
            };
            last = part;
        }
        values[2 * data.parts.len] = llvm.constZero(g.gap(last, data.size));
        llvm.setInitializer(variable, g.context.constPacked(values));
    }

    fn declare(g: *Generator, arena: Allocator, f: *const mir.Function) Error!*llvm.Value {
        const signature = f.signature;
        if (f.blocks.items.len == 0 and std.mem.startsWith(u8, f.name, mir.atomic_prefix)) return g.addAtomic(arena, f);
        if (signature.c_abi) {
            // LLVM leaves the rest of C's convention to the frontend.
            if (signature.results.len > 2) return g.unsupported(f, "a C function with {d} results", .{signature.results.len});
            for ([_][]const mir.Typed{ signature.params, signature.results }) |list| for (list) |v| switch (v.type) {
                .i32, .i64, .f32, .f64, .ptr, .ref => {},
                else => return g.unsupported(f, "a C function with a small integer or an aggregate", .{}),
            };
        }
        const name = try arena.dupeSentinel(u8, f.name, 0);
        const function = g.module.addFunction(name, try g.functionType(arena, signature));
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

    /// Makes a function such as `atomic:add.i32`, which package sync/atomic calls. It is
    /// one instruction that LLVM puts in place of the call.
    fn addAtomic(g: *Generator, arena: Allocator, f: *const mir.Function) Error!*llvm.Value {
        const signature = f.signature;
        const Atomic = enum { load, store, swap, cas, add, @"and", @"or" };
        var parts = std.mem.splitScalar(u8, f.name[mir.atomic_prefix.len..], '.');
        const op = std.meta.stringToEnum(Atomic, parts.first()) orelse return g.unsupported(f, "the name", .{});
        const t = std.meta.stringToEnum(enum { i32, i64 }, parts.rest()) orelse return g.unsupported(f, "the name", .{});
        const word: mir.Type = switch (t) {
            inline else => |tag| @field(mir.Type, @tagName(tag)),
        };
        const params: []const mir.Type = switch (op) {
            .load => &.{.ref},
            .cas => &.{ .ref, word, word },
            else => &.{ .ref, word },
        };
        const result: ?mir.Type = switch (op) {
            .store => null,
            .cas => .i1,
            else => word,
        };
        const fits = !signature.c_abi and signature.params.len == params.len and
            signature.results.len == @intFromBool(result != null) and
            (result == null or signature.results[0].type == result.?) and
            for (signature.params, params) |have, want| {
                if (have.type != want) break false;
            } else true;
        if (!fits) return g.unsupported(f, "the type", .{});

        const function = g.module.addFunction(try arena.dupeSentinel(u8, f.name, 0), try g.functionType(arena, signature));
        llvm.setConvention(function, .fast);
        llvm.makeInternal(function);
        g.context.promise(function, .alwaysinline);
        // There is no call in it.
        g.context.promise(function, .nounwind);
        var b: llvm.Builder = .init(g.context);
        defer b.deinit();
        b.moveTo(b.addBlock(function, ""));
        const address = llvm.param(function, 0);
        switch (op) {
            .load => b.ret(b.loadAtomic(g.typeOf(word), address, .seq_cst)),
            .store => {
                b.storeAtomic(llvm.param(function, 1), address);
                b.retVoid();
            },
            .swap => b.ret(b.change(.xchg, address, llvm.param(function, 1))),
            .cas => b.ret(b.compareAndSwap(address, llvm.param(function, 1), llvm.param(function, 2))),
            // The new value.
            .add => b.ret(b.binary(.add, b.change(.add, address, llvm.param(function, 1)), llvm.param(function, 1))),
            .@"and" => b.ret(b.change(.@"and", address, llvm.param(function, 1))),
            .@"or" => b.ret(b.change(.@"or", address, llvm.param(function, 1))),
        }
        return function;
    }

    fn functionType(g: *const Generator, arena: Allocator, signature: mir.Signature) Allocator.Error!*llvm.Type {
        var params: std.ArrayList(*llvm.Type) = .empty;
        for (signature.results) |r| if (g.isLarge(r.type)) try params.append(arena, g.context.pointerType());
        for (signature.params) |p| try params.append(arena, g.valueType(p.type));
        return llvm.functionType(try g.resultType(arena, signature), params.items);
    }

    /// Large results are not in it. The function writes them to memory of the
    /// caller, whose addresses are its first parameters.
    fn resultType(g: *const Generator, arena: Allocator, signature: mir.Signature) Allocator.Error!*llvm.Type {
        var types: std.ArrayList(*llvm.Type) = .empty;
        for (signature.results) |r| if (!g.isLarge(r.type)) try types.append(arena, g.typeOf(r.type));
        return switch (types.items.len) {
            0 => g.context.voidType(),
            1 => types.items[0],
            else => g.context.structType(types.items),
        };
    }

    /// What a landing pad gives, for `resume`.
    fn exceptionType(g: *const Generator) *llvm.Type {
        return g.context.structType(&.{ g.context.pointerType(), g.context.intType(32) });
    }

    fn define(g: *Generator, arena: Allocator, index: mir.FunctionIndex, function: *llvm.Value) Error!void {
        const f = g.m.functionAt(index);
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
            .pads = try arena.alloc(Body.Pad, f.blocks.items.len),
            .is_usual = try mir.unwind.reachedBlocks(arena, f, .usual),
        };
        defer body.b.deinit();

        var results: usize = 0;
        for (f.signature.results) |r| results += @intFromBool(g.isLarge(r.type));
        // In this order, a value is defined before its uses in other blocks.
        const graph: Graph = try .init(arena, try f.successors(arena));
        try body.findPads();
        for (graph.order) |i| {
            if (body.pads[i] == .skipped) continue;
            body.blocks[i] = body.b.startBlock(function, "");
            for (f.blocks.items[i].params, 0..) |param, p| {
                const t = f.typeOf(param).type;
                if (i == 0) {
                    body.values[@backingInt(param)] = llvm.param(function, results + p);
                } else if (!g.isLarge(t)) {
                    body.values[@backingInt(param)] = body.b.phi(g.typeOf(t));
                }
            }
        }
        // In the entry block, so that a loop does not make room again.
        body.b.moveTo(body.blocks[0]);
        for (graph.order) |i| {
            const block = f.blocks.items[i];
            if (i != 0) {
                var large: usize = 0;
                for (block.params) |param| {
                    body.makeRoom(param);
                    large += @intFromBool(body.isLarge(param));
                }
                if (large > 1) for (block.params) |param| if (body.isLarge(param)) {
                    try body.temporaries.put(arena, param, body.b.alloca(body.typeOf(param), ""));
                };
            }
            for (block.instructions.items) |*in| switch (in.op) {
                .stack => |o| body.values[@backingInt(in.results[0])] = body.b.alloca(g.typeOf(o.type), ""),
                .local => |o| {
                    body.values[@backingInt(in.results[0])] = body.b.alloca(g.typeOf(o.type), "");
                    try body.locals.put(arena, in.results[0], o.type);
                },
                .load, .take, .zero, .make, .insert, .call => for (in.results) |r| body.makeRoom(r),
                .invoke, .invoke_indirect => try body.makeRoomForResults(in),
                .ref_store => |o| if (body.isLarge(o.value)) try body.replaced.put(arena, in, body.b.alloca(body.typeOf(o.value), "")),
                .ref_swap => |o| if (g.isLarge(o.type)) try body.replaced.put(arena, in, body.b.alloca(g.typeOf(o.type), "")),
                else => {},
            };
        }
        if (std.mem.findAny(Body.Pad, body.pads, &.{ .here, .before }) != null) {
            llvm.setPersonality(function, g.module.externalFunction("__gcc_personality_v0"));
            body.exception = body.b.alloca(g.exceptionType(), "");
        }
        // For stack traces, which follow the frame pointers. A function that
        // calls nothing is in none.
        g.context.setOption(function, "frame-pointer", "non-leaf");
        // No frame can pass the guard below a stack without using it. LLVM takes a page as
        // the size otherwise.
        g.context.setOption(function, "probe-stack", "inline-asm");
        g.context.setOption(function, "stack-probe-size", std.fmt.comptimePrint("{d}", .{abi.stack_guard / 2}));
        // A function that ends with a call has to be in them too.
        if (f.title.len > 0) g.context.setOption(function, "disable-tail-calls", "true");
        // Not a promise either.
        if (f.framed) g.context.promise(function, .@"noinline");
        var scope: ?Scope = if (g.debug) |debug| try debug.function(index, function) else null;
        if (scope) |*s| try s.addVariables(body.values, body.blocks[0]);
        for (graph.order) |i| {
            if (body.pads[i] == .skipped) continue;
            body.b.moveTo(body.blocks[i]);
            body.number = i;
            if (body.pads[i] == .here) body.land();
            for (f.blocks.items[i].instructions.items) |*in| {
                if (scope) |*s| try s.setLocation(body.b, in.pos);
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
    /// More memory for the large parameters of blocks that have several.
    temporaries: std.AutoHashMapUnmanaged(mir.Value, *llvm.Value) = .empty,
    /// What the objects of the frame have.
    locals: std.AutoHashMapUnmanaged(mir.Value, mir.Type) = .empty,
    /// The same as `temporaries` for the large values that operations take out of memory.
    replaced: std.AutoHashMapUnmanaged(*const mir.Instruction, *llvm.Value) = .empty,
    /// The same for the large results of an invoke.
    results: std.AutoHashMapUnmanaged(*const mir.Instruction, []const *llvm.Value) = .empty,
    /// By the number of the block.
    pads: []Pad,
    /// By the number of the block, whether the function gets there without a panic.
    is_usual: []const bool,
    /// Of the block for which there is code now.
    number: u32 = 0,
    /// Memory for what the last landing pad gave.
    exception: *llvm.Value = undefined,

    /// Where the landing pad for a block is.
    const Pad = enum {
        /// No panic gets there.
        none,
        here,
        /// In a block before it for each way, which copies large values.
        before,
        /// There is no code, as the block only goes on with unwinding.
        skipped,
    };

    fn findPads(body: *Body) Allocator.Error!void {
        @memset(body.pads, .none);
        const blocks = body.f.blocks.items;
        for (blocks) |block| {
            const op = block.terminator().op;
            const to = switch (op) {
                inline .invoke, .invoke_indirect => |o| @backingInt(o.unwind.block),
                else => continue,
            };
            body.pads[to] = if (blocks[to].instructions.items.len == 1 and blocks[to].terminator().op == .@"resume")
                .skipped
            else for (blocks[to].params) |param| {
                if (body.isLarge(param)) break .before;
            } else .here;
        }
    }

    fn land(body: *Body) void {
        body.b.store(body.b.landingPad(body.g.exceptionType()), body.exception);
    }

    /// The results of an invoke are the first parameters of the block behind it.
    fn resultsOf(body: *const Body, in: *const mir.Instruction) []const mir.Value {
        const to, const count_of = switch (in.op) {
            .invoke => |o| .{ o.to, body.g.m.functionAt(o.function).signature.results.len },
            .invoke_indirect => |o| .{ o.to, o.signature.results.len },
            else => unreachable,
        };
        return body.f.blocks.items[@backingInt(to.block)].params[0..count_of];
    }

    /// The memory of a parameter can still have a value that the function gets.
    fn makeRoomForResults(body: *Body, in: *const mir.Instruction) Allocator.Error!void {
        var all: std.ArrayList(*llvm.Value) = .empty;
        for (body.resultsOf(in)) |r| if (body.isLarge(r)) try all.append(body.arena, body.b.alloca(body.typeOf(r), ""));
        try body.results.put(body.arena, in, all.items);
    }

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

    fn isLarge(body: *const Body, v: mir.Value) bool {
        return body.g.isLarge(body.f.typeOf(v).type);
    }

    /// Makes the memory of a value if it is large. When a loop defines the value
    /// again, only parameters of blocks can still have the old one, and those
    /// have their own memory.
    fn makeRoom(body: *Body, v: mir.Value) void {
        if (body.isLarge(v)) body.values[@backingInt(v)] = body.b.alloca(body.typeOf(v), "");
    }

    /// Writes a value to memory.
    fn store(body: *Body, v: mir.Value, address: *llvm.Value) void {
        if (!body.isLarge(v)) return body.b.store(body.value(v), address);
        const layout = body.g.module.layoutOf(body.typeOf(v));
        body.b.copy(address, body.value(v), layout, llvm.constInt(body.g.context.intType(64), layout.size));
    }

    /// Reads a value from memory that does not change as long as it is used.
    fn read(body: *Body, v: mir.Value, address: *llvm.Value) *llvm.Value {
        return if (body.isLarge(v)) address else body.b.load(body.typeOf(v), address, "");
    }

    fn partAddress(body: *Body, aggregate: mir.Value, index: u32) *llvm.Value {
        return body.b.partAddress(body.g.context.intType(32), body.typeOf(aggregate), body.value(aggregate), index);
    }

    /// `v` is part `index` of the aggregate.
    fn extract(body: *Body, v: mir.Value, aggregate: mir.Value, index: u32) *llvm.Value {
        if (!body.isLarge(aggregate)) return body.b.extract(body.value(aggregate), index);
        return body.read(v, body.partAddress(aggregate, index));
    }

    /// How many references each one in a value becomes. Null releases it.
    fn count(body: *Body, t: mir.Type, v: *llvm.Value, n: ?*llvm.Value) void {
        const g = body.g;
        if (!g.m.hasReferences(t)) return;
        if (g.isLarge(t)) return body.countMemory(t, v, n);
        const parts = g.m.aggregateOf(t) orelse {
            _ = if (n) |more| body.b.call(g.runtimeFunction(.zgo_retain), &.{ v, more }) else body.b.call(g.runtimeFunction(.zgo_release), &.{v});
            return;
        };
        switch (parts) {
            .@"struct" => |types| for (types, 0..) |part, i| {
                if (g.m.hasReferences(part)) body.count(part, body.b.extract(v, @intCast(i)), n);
            },
            .array => |array| for (0..array.len) |i| body.count(array.elem, body.b.extract(v, @intCast(i)), n),
        }
    }

    /// The same for a value in memory.
    fn countMemory(body: *Body, t: mir.Type, address: *llvm.Value, n: ?*llvm.Value) void {
        const g = body.g;
        const b = body.b;
        if (!g.m.hasReferences(t)) return;
        if (!g.isLarge(t)) return body.count(t, b.load(g.typeOf(t), address, ""), n);
        const array = switch (g.m.aggregateOf(t).?) {
            .@"struct" => |types| {
                for (types, 0..) |part, i| body.countMemory(part, b.partAddress(g.context.intType(32), g.typeOf(t), address, @intCast(i)), n);
                return;
            },
            .array => |array| array,
        };
        const word = g.context.intType(64);
        const before = b.currentBlock();
        const loop = b.addBlock(body.function, "");
        const after = b.addBlock(body.function, "");
        b.br(loop);
        b.moveTo(loop);
        const i = b.phi(word);
        const size = g.module.layoutOf(g.typeOf(array.elem)).size;
        body.countMemory(array.elem, b.offset(g.context.intType(8), address, b.binary(.mul, i, llvm.constInt(word, size))), n);
        const next = b.binary(.add, i, llvm.constInt(word, 1));
        llvm.addIncoming(i, llvm.constInt(word, 0), before);
        llvm.addIncoming(i, next, b.currentBlock());
        b.condBr(b.icmp(.eq, next, llvm.constInt(word, array.len)), after, loop);
        b.moveTo(after);
    }

    /// Calls the scheduler if it wants that of some goroutine.
    fn yield(body: *Body) void {
        const b = body.b;
        const word = body.g.context.intType(32);
        const name = "zgo_late_processors";
        const late = b.loadAtomic(word, body.g.module.find(name) orelse body.g.module.addVariable(name, word, 4), .monotonic);
        const call = b.addBlock(body.function, "");
        const after = b.addBlock(body.function, "");
        b.condBr(b.icmp(.ne, late, llvm.constInt(word, 0)), call, after);
        b.moveTo(call);
        _ = b.call(body.g.runtimeFunction(.zgo_yield), &.{});
        b.br(after);
        b.moveTo(after);
    }

    /// Writes a value to memory, and releases the one that was there.
    fn replace(body: *Body, in: *const mir.Instruction, v: mir.Value, address: *llvm.Value) void {
        const t = body.f.typeOf(v).type;
        const old = if (body.isLarge(v)) old: {
            const layout = body.g.module.layoutOf(body.typeOf(v));
            const temporary = body.replaced.get(in).?;
            body.b.copy(temporary, address, layout, llvm.constInt(body.g.context.intType(64), layout.size));
            break :old temporary;
        } else body.b.load(body.typeOf(v), address, "");
        body.store(v, address);
        body.count(t, old, null);
    }

    /// Both can be the same address.
    fn swap(body: *Body, in: *const mir.Instruction, t: mir.Type, first: *llvm.Value, second: *llvm.Value) void {
        const b = body.b;
        const of = body.g.typeOf(t);
        if (!body.g.isLarge(t)) {
            const values = .{ b.load(of, first, ""), b.load(of, second, "") };
            b.store(values[1], first);
            b.store(values[0], second);
            return;
        }
        const layout = body.g.module.layoutOf(of);
        const size = llvm.constInt(body.g.context.intType(64), layout.size);
        const temporary = body.replaced.get(in).?;
        b.copy(temporary, first, layout, size);
        b.copy(first, second, layout, size);
        b.copy(second, temporary, layout, size);
    }

    fn clear(body: *Body, address: *llvm.Value, address_type: *llvm.Type, bytes: *llvm.Value) void {
        const g = body.g;
        const set = g.module.intrinsic("llvm.memset", &.{ address_type, g.context.intType(64) });
        _ = body.b.call(set, &.{ address, llvm.constInt(g.context.intType(8), 0), bytes, llvm.constInt(g.context.intType(1), 0) });
    }

    /// An operation whose result has memory.
    fn largeInstruction(body: *Body, in: *const mir.Instruction) void {
        const result = in.results[0];
        const memory = body.value(result);
        const layout = body.g.module.layoutOf(body.typeOf(result));
        const size = llvm.constInt(body.g.context.intType(64), layout.size);
        switch (in.op) {
            .zero => body.clear(memory, body.g.context.pointerType(), size),
            inline .load, .take => |o| body.b.copy(memory, body.value(o.address), layout, size),
            .make => |o| for (o.parts, 0..) |part, i| body.store(part, body.partAddress(result, @intCast(i))),
            .insert => |o| {
                body.store(o.aggregate, memory);
                body.store(o.part, body.partAddress(result, o.index));
            },
            else => unreachable,
        }
    }

    /// The arguments of a call, with the addresses for the large results first.
    fn arguments(body: *Body, results: []const mir.Value, args: []const mir.Value) Error![]const *llvm.Value {
        var all: std.ArrayList(*llvm.Value) = .empty;
        for (results) |r| if (body.isLarge(r)) try all.append(body.arena, body.value(r));
        try all.appendSlice(body.arena, try body.valuesOf(args));
        return all.items;
    }

    /// The value of a result that is not large. `call` gives all of them.
    fn resultOf(body: *Body, results: []const mir.Value, call: *llvm.Value, index: usize) *llvm.Value {
        var small: u32 = 0;
        for (results) |r| small += @intFromBool(!body.isLarge(r));
        if (small == 1) return call;
        var before: u32 = 0;
        for (results[0..index]) |r| before += @intFromBool(!body.isLarge(r));
        return body.b.extract(call, before);
    }

    fn restrict(body: *const Body, call: *llvm.Value) void {
        // A stack trace shows the line of each call.
        body.g.context.restrict(call, .nomerge);
        // The attribute of the function is not enough when LLVM inlines that into a wrapper.
        if (body.f.title.len > 0) llvm.setNoTail(call);
        // `recover` looks for the frame of the deferred function, and this code is rare.
        if (!body.is_usual[body.number]) body.g.context.restrict(call, .@"noinline");
    }

    fn setCall(body: *Body, results: []const mir.Value, call: *llvm.Value) void {
        body.restrict(call);
        for (results, 0..) |r, i| if (!body.isLarge(r)) {
            body.values[@backingInt(r)] = body.resultOf(results, call, i);
        };
    }

    /// Ends the block with a call. `to` and `unwind` are where it goes on. The first one is a
    /// block for the results if there are some.
    fn invoke(body: *Body, in: *const mir.Instruction, to: *llvm.BasicBlock, unwind: ?*llvm.BasicBlock) Error!void {
        const b = body.b;
        const args = switch (in.op) {
            inline .invoke, .invoke_indirect => |o| o.args,
            else => unreachable,
        };
        const large = body.results.get(in).?;
        const all = try std.mem.concat(body.arena, *llvm.Value, &.{ large, try body.valuesOf(args) });
        const callee: llvm.Builder.Callee = switch (in.op) {
            .invoke => |o| .of(body.g.functions[@backingInt(o.function)]),
            .invoke_indirect => |o| callee: {
                if (o.signature.c_abi) return body.g.unsupported(body.f, "a call of a C function at an address", .{});
                break :callee .{ .type = try body.g.functionType(body.arena, o.signature), .address = body.value(o.callee), .convention = .fast };
            },
            else => unreachable,
        };
        const call = if (unwind) |pad| b.invoke(callee, all, to, pad) else call: {
            const call = b.callAddress(callee, all);
            b.br(to);
            break :call call;
        };
        body.restrict(call);

        const results = body.resultsOf(in);
        if (results.len == 0) return;
        b.moveTo(to);
        var i: usize = 0;
        for (results, 0..) |r, k| {
            if (!body.isLarge(r)) {
                llvm.addIncoming(body.value(r), body.resultOf(results, call, k), to);
                continue;
            }
            const layout = body.g.module.layoutOf(body.typeOf(r));
            b.copy(body.value(r), large[i], layout, llvm.constInt(body.g.context.intType(64), layout.size));
            i += 1;
        }
        const next = switch (in.op) {
            inline .invoke, .invoke_indirect => |o| o.to.block,
            else => unreachable,
        };
        b.br(body.blocks[@backingInt(next)]);
    }

    /// Calls the check of `-rcdebug` for what the operation reads and writes.
    fn checkAccess(body: *Body, in: *const mir.Instruction) void {
        const g = body.g;
        const word = g.context.intType(64);
        const addresses: [2]?mir.Value, const size = switch (in.op) {
            .load => |o| .{ .{ o.address, null }, llvm.constInt(word, g.module.layoutOf(body.typeOf(in.results[0])).size) },
            inline .store, .ref_store => |o| .{ .{ o.address, null }, llvm.constInt(word, g.module.layoutOf(body.typeOf(o.value)).size) },
            .ref_swap => |o| .{ .{ o.a, o.b }, llvm.constInt(word, g.module.layoutOf(g.typeOf(o.type)).size) },
            .move => |o| .{ .{ o.to, o.from }, body.value(o.bytes) },
            .clear => |o| .{ .{ o.address, null }, body.value(o.bytes) },
            else => return,
        };
        const function = g.runtimeFunction(.zgo_check);
        for (addresses) |address| if (address) |a| {
            _ = body.b.call(function, &.{ body.value(a), size });
        };
    }

    fn instruction(body: *Body, in: *const mir.Instruction) Error!void {
        const b = body.b;
        if (body.g.checks) body.checkAccess(in);
        switch (in.op) {
            .unpack => |o| {
                for (in.results, 0..) |r, i| body.values[@backingInt(r)] = body.extract(r, o.aggregate, @intCast(i));
                return;
            },
            .call => |o| {
                const args = try body.arguments(in.results, o.args);
                return body.setCall(in.results, b.call(body.g.functions[@backingInt(o.function)], args));
            },
            .zero, .load, .take, .make, .insert => if (body.isLarge(in.results[0])) return body.largeInstruction(in),
            inline .store, .put => |o| return body.store(o.value, body.value(o.address)),
            .ref_store => |o| return body.replace(in, o.value, body.value(o.address)),
            .ref_swap => |o| return body.swap(in, o.type, body.value(o.a), body.value(o.b)),
            // Each new reference is the same value.
            .retain, .retain_n => |o| {
                for (in.results) |r| body.values[@backingInt(r)] = body.value(o.a);
                return body.count(body.f.typeOf(o.a).type, body.value(o.a), llvm.constInt(body.g.context.intType(64), in.results.len));
            },
            .transfer => |o| {
                body.values[@backingInt(in.results[0])] = body.value(o.to);
                return;
            },
            .release => |o| {
                if (body.locals.get(o.a)) |t| return body.countMemory(t, body.value(o.a), null);
                return body.count(body.f.typeOf(o.a).type, body.value(o.a), null);
            },
            // Only for the passes on MIR.
            .keep => return,
            .yield => return body.yield(),
            // Already in the entry block.
            .stack => return,
            .local => |o| {
                const g = body.g;
                const size = g.module.layoutOf(g.typeOf(o.type)).size;
                return body.clear(body.value(in.results[0]), g.context.pointerType(), llvm.constInt(g.context.intType(64), size));
            },
            // The two pieces of memory can overlap.
            .move => |o| {
                const move = body.g.module.intrinsic("llvm.memmove", &.{ body.typeOf(o.to), body.typeOf(o.from), body.typeOf(o.bytes) });
                _ = b.call(move, &.{ body.value(o.to), body.value(o.from), body.value(o.bytes), llvm.constInt(body.g.context.intType(1), 0) });
                return;
            },
            .clear => |o| return body.clear(body.value(o.address), body.typeOf(o.address), body.value(o.bytes)),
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
            .bytes => |o| try body.g.addressOf(o.content.text),
            .function => |o| body.g.functions[@backingInt(o.function)],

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
            .extract => |o| body.extract(in.results[0], o.aggregate, o.index),
            .insert => |o| b.insert(body.value(o.aggregate), body.value(o.part), o.index),

            .alloc => |o| b.call(body.g.runtimeFunction(.zgo_alloc), &.{
                body.g.module.external(try body.arena.dupeSentinel(u8, o.descriptor.name, 0)),
                body.value(o.count),
            }),
            .offset => |o| b.offset(body.g.context.intType(8), body.value(o.base), body.value(o.bytes)),
            inline .load, .take => |o| b.load(t, body.value(o.address), ""),
            else => unreachable,
        };
    }

    /// Copies large values to the parameters of a block.
    fn passLarge(body: *Body, params: []const mir.Value, args: []const mir.Value) void {
        // An argument can be in the memory of another parameter.
        for (params, args) |param, arg| if (body.temporaries.get(param)) |temporary| body.store(arg, temporary);
        for (params, args) |param, arg| {
            if (!body.isLarge(param)) continue;
            if (body.temporaries.get(param)) |temporary| {
                const layout = body.g.module.layoutOf(body.typeOf(param));
                body.b.copy(body.value(param), temporary, layout, llvm.constInt(body.g.context.intType(64), layout.size));
            } else body.store(arg, body.value(param));
        }
    }

    fn terminator(body: *Body, in: *const mir.Instruction) Error!void {
        const b = body.b;
        var edges: std.ArrayList(mir.Edge) = .empty;
        try in.op.edges(body.arena, &edges);
        const targets = try body.arena.alloc(*llvm.BasicBlock, edges.items.len);
        // Two edges to one block have the same arguments. A phi has a value for
        // each of them.
        const from = b.currentBlock();
        var skips = false;
        for (edges.items, targets, 0..) |edge, *target, i| {
            const unwinds = in.op.unwinds() and i == edges.items.len - 1;
            const pad = body.pads[@backingInt(edge.block)];
            if (unwinds and pad == .skipped) {
                skips = true;
                continue;
            }
            const all = body.f.blocks.items[@backingInt(edge.block)].params;
            // The results of an invoke come first. `invoke` ends the block for them.
            const params = all[all.len - edge.args.len ..];
            const has_results = params.len < all.len;
            target.* = body.blocks[@backingInt(edge.block)];
            var last = from;
            if (has_results or for (params) |param| {
                if (body.isLarge(param)) break true;
            } else false) {
                // In a block that only this edge uses, as the old values of the
                // parameters can still be in use behind the others.
                last = b.startBlock(body.function, "");
                if (unwinds) body.land();
                body.passLarge(params, edge.args);
                if (!has_results) b.br(target.*);
                target.* = last;
            }
            for (params, edge.args) |param, arg| {
                if (!body.isLarge(param)) llvm.addIncoming(body.value(param), body.value(arg), last);
            }
        }
        b.moveTo(from);
        switch (in.op) {
            .br => b.br(targets[0]),
            .cond_br => |o| b.condBr(body.value(o.condition), targets[0], targets[1]),
            .@"switch" => |o| {
                const values = try body.arena.alloc(*llvm.Value, o.cases.len);
                for (o.cases, values) |case, *v| v.* = llvm.constInt(body.typeOf(o.value), @bitCast(case.value));
                b.@"switch"(body.value(o.value), targets[o.cases.len], values, targets[0..o.cases.len]);
            },
            .ret => |o| {
                var small: std.ArrayList(*llvm.Value) = .empty;
                var large: usize = 0;
                for (o.values) |v| {
                    if (!body.isLarge(v)) {
                        try small.append(body.arena, body.value(v));
                        continue;
                    }
                    body.store(v, llvm.param(body.function, large));
                    large += 1;
                }
                switch (small.items.len) {
                    0 => b.retVoid(),
                    1 => b.ret(small.items[0]),
                    else => b.ret(b.make(try body.g.resultType(body.arena, body.f.signature), small.items)),
                }
            },
            .@"unreachable" => b.@"unreachable"(),
            .invoke, .invoke_indirect => try body.invoke(in, targets[0], if (skips) null else targets[1]),
            .@"resume" => b.@"resume"(b.load(body.g.exceptionType(), body.exception, "")),
            else => unreachable,
        }
    }
};
