const std = @import("std");
const mir = @import("mir.zig");
const graph = @import("../graph.zig");
const ownership = @import("ownership.zig");
const borrow = @import("borrow.zig");
const Liveness = @import("liveness.zig").Liveness;
const Allocator = std.mem.Allocator;
const Error = mir.Error;
const Module = mir.Module;
const Type = mir.Type;
const Typed = mir.Typed;
const Value = mir.Value;
const Op = mir.Op;

/// Checks the rules of docs/mir.md. The text of `problem` is in the module's
/// arena; everything else is freed.
pub fn verify(gpa: Allocator, m: *const Module, problem: *mir.Problem) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(gpa);
    for (m.data.items) |data| {
        if (try wrong(m, &names, gpa, data)) |what| {
            problem.* = .{ .text = try std.fmt.allocPrint(m.arena, "@\"{f}\": {s}", .{ std.zig.fmtString(data.name), what }) };
            return error.BadMir;
        }
    }
    for (m.functions.items) |*f| {
        _ = scratch.reset(.retain_capacity);
        var v: Verifier = .{ .m = m, .f = f, .arena = scratch.allocator(), .problem = problem };
        if ((try names.getOrPut(gpa, f.name)).found_existing) return v.fail("something else has the name", .{});
        try v.signature(f.signature);
        try v.checkPosition(f.pos);
        if (f.blocks.items.len == 0) continue;
        try v.body();
        if (m.counted) try v.counts();
    }
}

fn wrong(m: *const Module, names: *std.StringHashMapUnmanaged(void), gpa: Allocator, data: mir.Data) Allocator.Error!?[]const u8 {
    if ((try names.getOrPut(gpa, data.name)).found_existing) return "something else has the name";
    if (@popCount(data.alignment) != 1) return "the alignment is not a power of two";
    var end: u64 = 0;
    for (data.parts) |part| {
        switch (part.value) {
            .int => |int| {
                const bits = int.type.bits() orelse 0;
                if (bits < 8) return "a part has a wrong type";
                const spare: u6 = @intCast(64 - bits);
                if (int.value << spare >> spare != int.value) return "a part does not fit into its type";
            },
            .address, .bytes => {},
            .function => |function| if (@backingInt(function) >= m.functions.items.len) return "there is no such function",
        }
        if (part.offset < end) return "the parts overlap";
        end = std.math.add(u64, part.offset, part.value.size()) catch return "a part is outside";
        if (end > data.size) return "a part is outside";
    }
    return null;
}

const Verifier = struct {
    m: *const Module,
    f: *const mir.Function,
    arena: Allocator,
    problem: *mir.Problem,
    block: ?usize = null,
    /// Null in the parameters of the block.
    instruction: ?usize = null,
    graph: graph.Graph = undefined,
    /// By value.
    definitions: []?Place = &.{},
    /// For each value, the owned ones that keep its objects alive.
    needs: ownership.Table = &.{},
    /// The owned values that nothing has consumed.
    held: std.DynamicBitSetUnmanaged = .{},

    /// The parameters of a block are before its instruction 0.
    const Place = struct { block: u32, after: u32 };

    fn fail(v: *Verifier, comptime format: []const u8, args: anytype) Error {
        var out: std.Io.Writer.Allocating = .init(v.m.arena);
        v.message(&out.writer, format, args) catch return error.OutOfMemory;
        v.problem.* = .{ .text = out.written() };
        return error.BadMir;
    }

    fn message(v: *Verifier, w: *std.Io.Writer, comptime format: []const u8, args: anytype) std.Io.Writer.Error!void {
        try w.print("@\"{f}\"", .{std.zig.fmtString(v.f.name)});
        if (v.block) |block| {
            try w.print(", b{d}", .{block});
            if (v.instruction) |i| {
                const all = v.f.blocks.items[block].instructions.items;
                if (i < all.len) try w.print(", operation {d} ({t})", .{ i, all[i].op });
            }
        }
        try w.print(": " ++ format, args);
    }

    fn signature(v: *Verifier, s: mir.Signature) Error!void {
        for (s.params) |typed| try v.kind(typed);
        for (s.results) |typed| {
            try v.kind(typed);
            if (typed.kind == .borrowed) return v.fail("nothing says how long a borrowed result is good", .{});
        }
    }

    fn kind(v: *Verifier, typed: Typed) Error!void {
        const has_kind = typed.kind != .none;
        if (v.m.hasReferences(typed.type) == has_kind) return;
        if (has_kind) return v.fail("a type without references has a kind", .{});
        return v.fail("a type with references has no kind", .{});
    }

    fn body(v: *Verifier) Error!void {
        const blocks = v.f.blocks.items;
        v.definitions = try v.arena.alloc(?Place, v.f.values.items.len);
        @memset(v.definitions, null);
        for (blocks, 0..) |block, i| {
            v.block = i;
            v.instruction = null;
            try v.define(block.params, 0);
            for (block.instructions.items, 0..) |in, j| {
                v.instruction = j;
                try v.define(in.results, j + 1);
                if (in.op.isTerminator() != (j + 1 == block.instructions.items.len)) {
                    return v.fail("only the last operation leaves the block, and it has to", .{});
                }
            }
            v.instruction = null;
            if (block.instructions.items.len == 0) return v.fail("the block is empty", .{});
        }

        v.block = null;
        for (v.f.variables.items) |variable| {
            const i = @backingInt(variable.memory);
            const place = (if (i < v.definitions.len) v.definitions[i] else null) orelse return v.fail("%{d} has no definition", .{i});
            if (place.after == 0 or blocks[place.block].instructions.items[place.after - 1].op != .stack) {
                return v.fail("a variable is not in the stack", .{});
            }
            for ([_]mir.Position{ variable.pos, variable.from, variable.to }) |pos| try v.checkPosition(pos);
        }

        v.block = 0;
        try v.exact(blocks[0].params, v.f.signature.params, "the parameters of the entry are not those of the function");
        try v.edges();

        var uses: std.ArrayList(Value) = .empty;
        for (blocks, 0..) |block, i| {
            v.block = i;
            for (block.instructions.items, 0..) |in, j| {
                v.instruction = j;
                try v.checkPosition(in.pos);
                uses.clearRetainingCapacity();
                try in.op.uses(v.arena, &uses);
                for (uses.items) |value| try v.use(value);
                try v.operation(&in);
            }
        }
    }

    fn checkPosition(v: *Verifier, pos: mir.Position) Error!void {
        if (pos.line != 0 and pos.file >= v.m.files.items.len) return v.fail("there is no file {d}", .{pos.file});
    }

    fn define(v: *Verifier, values: []const Value, after: usize) Error!void {
        for (values) |value| {
            const i = @backingInt(value);
            if (i >= v.definitions.len) return v.fail("%{d} has no type", .{i});
            if (v.definitions[i] != null) return v.fail("%{d} has a second definition", .{i});
            v.definitions[i] = .{ .block = @intCast(v.block.?), .after = @intCast(after) };
            const typed = v.f.typeOf(value);
            try v.kind(typed);
        }
    }

    fn use(v: *Verifier, value: Value) Error!void {
        const i = @backingInt(value);
        const definition = (if (i < v.definitions.len) v.definitions[i] else null) orelse {
            return v.fail("%{d} has no definition", .{i});
        };
        const block: u32 = @intCast(v.block.?);
        const before = if (definition.block == block)
            definition.after <= v.instruction.?
        else
            v.graph.dominates(definition.block, block);
        if (!before) return v.fail("%{d} is not defined on every way here", .{i});
    }

    fn edges(v: *Verifier) Error!void {
        const blocks = v.f.blocks.items;
        const Entered = enum { no, normally, by_unwinding };
        const entered = try v.arena.alloc(Entered, blocks.len);
        @memset(entered, .no);
        var list: std.ArrayList(mir.Edge) = .empty;
        for (blocks, 0..) |block, i| {
            v.block = i;
            v.instruction = block.instructions.items.len - 1;
            const op = block.terminator().op;
            list.clearRetainingCapacity();
            try op.edges(v.arena, &list);
            for (list.items, 0..) |edge, j| {
                const to = @backingInt(edge.block);
                if (to == 0 or to >= blocks.len) return v.fail("nothing can go to b{d}", .{to});
                const how: Entered = if (op.unwinds() and j == list.items.len - 1) .by_unwinding else .normally;
                if (entered[to] != .no and entered[to] != how) return v.fail("b{d} is entered both normally and by unwinding", .{to});
                entered[to] = how;
                for (list.items[0..j]) |other| {
                    if (other.block == edge.block and !std.mem.eql(Value, other.args, edge.args)) {
                        return v.fail("two ways to b{d} have different values", .{to});
                    }
                }
            }
        }

        const successors = try v.f.successors(v.arena);
        v.graph = try .init(v.arena, successors);
        v.instruction = null;
        for (v.graph.position, 0..) |position, i| {
            v.block = i;
            if (position == graph.Graph.unreached) return v.fail("nothing leads to the block", .{});
        }

        // A block that the entry reaches without unwinding must not resume it.
        const reached = try v.arena.alloc(bool, blocks.len);
        @memset(reached, false);
        reached[0] = true;
        var stack: std.ArrayList(u32) = .empty;
        try stack.append(v.arena, 0);
        while (stack.pop()) |i| {
            if (blocks[i].terminator().op == .@"resume") {
                v.block = i;
                v.instruction = blocks[i].instructions.items.len - 1;
                return v.fail("nothing is unwinding on a way here", .{});
            }
            for (successors[i]) |to| {
                if (reached[to] or entered[to] == .by_unwinding) continue;
                reached[to] = true;
                try stack.append(v.arena, to);
            }
        }
    }

    /// Checks that values have the types, and that they can be used as the
    /// kinds.
    fn same(v: *Verifier, values: []const Value, expected: []const Typed, comptime text: []const u8) Error!void {
        if (values.len != expected.len) return v.fail(text, .{});
        for (values, expected) |value, to| {
            const from = v.f.typeOf(value);
            if (from.type != to.type) return v.fail(text, .{});
            if (to.kind == .unmanaged and from.kind != .unmanaged) return v.fail("%{d} can have counted objects, which is not expected here", .{@backingInt(value)});
        }
    }

    fn checkEdge(v: *Verifier, to: mir.Edge) Error!void {
        const params = v.f.blocks.items[@backingInt(to.block)].params;
        try v.same(to.args, try v.types(params), "the values are not those that the block expects");
    }

    fn types(v: *Verifier, values: []const Value) Error![]const Typed {
        const result = try v.arena.alloc(Typed, values.len);
        for (values, result) |value, *typed| typed.* = v.f.typeOf(value);
        return result;
    }

    const results_differ = "the results are not those of the function";

    /// Checks a call. An invoke gives the results to a block.
    fn call(v: *Verifier, s: mir.Signature, args: []const Value, results: []const Value, to: ?mir.Edge) Error!void {
        try v.same(args, s.params, "the arguments are not those that the function expects");
        const edge_to = to orelse {
            if (!s.nounwind) return v.fail("the function can panic, so it needs an invoke", .{});
            return v.exact(results, s.results, results_differ);
        };
        const params = v.f.blocks.items[@backingInt(edge_to.block)].params;
        if (params.len < s.results.len) return v.fail("the block has no parameters for the results", .{});
        try v.exact(params[0..s.results.len], s.results, results_differ);
        try v.same(edge_to.args, try v.types(params[s.results.len..]), "the values are not those that the block expects");
    }

    fn exact(v: *Verifier, values: []const Value, expected: []const Typed, comptime text: []const u8) Error!void {
        if (values.len != expected.len) return v.fail(text, .{});
        for (values, expected) |value, typed| if (!std.meta.eql(v.f.typeOf(value), typed)) return v.fail(text, .{});
    }

    fn operation(v: *Verifier, in: *const mir.Instruction) Error!void {
        const single = switch (in.op) {
            .unpack, .retain_n, .call, .call_indirect => null,
            .store, .ref_store, .ref_swap, .put, .keep, .move, .clear, .release, .yield => false,
            else => |op| !op.isTerminator(),
        };
        if (single) |one| if (in.results.len != @intFromBool(one)) {
            return v.fail("the operation has {d} results", .{@intFromBool(one)});
        };
        const result: Typed = if (in.results.len > 0) v.f.typeOf(in.results[0]) else .{ .type = .i1 };

        switch (in.op) {
            .int => |c| {
                if (!fits(c.value, result.type)) return v.fail("the result is not an integer with room for the value", .{});
            },
            .float => |c| {
                const wide = @backingInt(c.bits) > std.math.maxInt(u32);
                if (!result.type.isFloat() or (wide and result.type == .f32)) return v.fail("the result is not a floating-point number of this size", .{});
            },
            .zero => {},
            .address, .bytes => {
                if (!result.type.isAddress() or result.kind == .owned or result.kind == .borrowed) return v.fail("the result is not a ptr or ref unmanaged", .{});
            },
            .function => |o| {
                try v.function(o.function);
                try v.haveType(&.{result.type}, .ptr);
            },

            .add, .sub, .mul, .sdiv, .udiv, .srem, .urem, .@"and", .@"or", .xor, .shl, .lshr, .ashr => |o| {
                if (v.of(o.a).bits() == null) return v.fail("the operand is not an integer", .{});
                try v.haveType(&.{ v.of(o.b), result.type }, v.of(o.a));
            },
            .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax => |o| {
                if (!v.of(o.a).isFloat()) return v.fail("the operand is not a floating-point number", .{});
                try v.haveType(&.{ v.of(o.b), result.type }, v.of(o.a));
            },
            .fneg => |o| {
                if (!v.of(o.a).isFloat()) return v.fail("the operand is not a floating-point number", .{});
                try v.haveType(&.{result.type}, v.of(o.a));
            },
            .eq, .ne => |o| {
                if (v.of(o.a).bits() == null and !v.of(o.a).isAddress()) return v.fail("the operand is not an integer or an address", .{});
                try v.haveType(&.{v.of(o.b)}, v.of(o.a));
                try v.haveType(&.{result.type}, .i1);
            },
            .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => |o| {
                if (v.of(o.a).bits() == null) return v.fail("the operand is not an integer", .{});
                try v.haveType(&.{v.of(o.b)}, v.of(o.a));
                try v.haveType(&.{result.type}, .i1);
            },
            .feq, .fne, .flt, .fle, .fgt, .fge => |o| {
                if (!v.of(o.a).isFloat()) return v.fail("the operand is not a floating-point number", .{});
                try v.haveType(&.{v.of(o.b)}, v.of(o.a));
                try v.haveType(&.{result.type}, .i1);
            },

            .trunc, .zext, .sext, .fptrunc, .fpext, .fptosi, .fptoui, .sitofp, .uitofp, .ptrtoint, .inttoptr => |o| {
                const from = v.of(o.a);
                const to = result.type;
                const wider = (to.bits() orelse 0) > (from.bits() orelse 64);
                const good = switch (in.op) {
                    .trunc => (from.bits() orelse 0) > (to.bits() orelse 64),
                    .zext, .sext => wider,
                    .fptrunc => from == .f64 and to == .f32,
                    .fpext => from == .f32 and to == .f64,
                    .fptosi, .fptoui => from.isFloat() and to.bits() != null,
                    .sitofp, .uitofp => from.bits() != null and to.isFloat(),
                    .ptrtoint => from.isAddress() and to == .i64,
                    .inttoptr => from == .i64 and to.isAddress() and result.kind != .owned,
                    else => unreachable,
                };
                if (!good) return v.fail("the operation does not convert between these types", .{});
            },

            .select => |o| {
                try v.haveType(&.{v.of(o.condition)}, .i1);
                try v.haveType(&.{ v.of(o.@"else"), result.type }, v.of(o.then));
                try v.view(result, &.{ o.then, o.@"else" });
            },
            .make => |o| {
                const count = v.partCount(result.type) orelse return v.fail("the result is not an aggregate", .{});
                if (count != o.parts.len) return v.fail("the aggregate has {d} parts", .{count});
                for (o.parts, 0..) |part, i| {
                    try v.haveType(&.{v.of(part)}, v.partType(result.type, i));
                    try v.flows(part, result.kind);
                }
            },
            .extract => |o| {
                try v.haveType(&.{result.type}, try v.partAt(o.aggregate, o.index));
                try v.view(result, &.{o.aggregate});
            },
            .insert => |o| {
                const replaced = try v.partAt(o.aggregate, o.index);
                try v.haveType(&.{v.of(o.part)}, replaced);
                try v.haveType(&.{result.type}, v.of(o.aggregate));
                try v.flows(o.aggregate, result.kind);
                try v.flows(o.part, result.kind);
                if (result.kind == .owned and v.m.hasReferences(replaced)) return v.fail("the replaced part of an owned value has references", .{});
            },
            .unpack => |o| {
                const from = v.f.typeOf(o.aggregate);
                const count = v.partCount(from.type) orelse return v.fail("the operand is not an aggregate", .{});
                if (count != in.results.len) return v.fail("the aggregate has {d} parts", .{count});
                var owned: usize = 0;
                var others: usize = 0;
                for (in.results, 0..) |value, i| {
                    const to = v.f.typeOf(value);
                    try v.haveType(&.{to.type}, v.partType(from.type, i));
                    try v.flows(o.aggregate, to.kind);
                    if (to.kind == .owned) owned += 1 else others += @intFromBool(to.kind != .none);
                }
                if (owned > 0 and others > 0) return v.fail("some of the parts are owned, but not all", .{});
            },

            .stack => {
                if (!std.meta.eql(result, .{ .type = .ref, .kind = .unmanaged })) return v.fail("the result is not a ref unmanaged", .{});
            },
            .local => {
                if (!std.meta.eql(result, .{ .type = .ref, .kind = .owned })) return v.fail("the result is not a ref owned", .{});
            },
            .alloc => |o| {
                try v.haveType(&.{v.of(o.count)}, .i64);
                if (!std.meta.eql(result, .{ .type = .ref, .kind = .owned })) return v.fail("the result is not a ref owned", .{});
            },
            .offset => |o| {
                try v.address(o.base);
                try v.haveType(&.{v.of(o.bytes)}, .i64);
                try v.haveType(&.{result.type}, v.of(o.base));
                try v.view(result, &.{o.base});
            },
            .load => |o| {
                try v.address(o.address);
                if (result.kind == .owned) return v.fail("the result of a load is not owned", .{});
            },
            .store => |o| {
                try v.address(o.address);
                // Memory of counted objects releases what it has.
                if (canCount(v.f.typeOf(o.address).kind) and canCount(v.f.typeOf(o.value).kind)) {
                    return v.fail("a store in an object does not count its references", .{});
                }
            },
            .move => |o| {
                try v.address(o.to);
                try v.address(o.from);
                try v.haveType(&.{v.of(o.bytes)}, .i64);
            },
            .clear => |o| {
                try v.address(o.address);
                try v.haveType(&.{v.of(o.bytes)}, .i64);
            },
            .ref_swap => |o| {
                try v.address(o.a);
                try v.address(o.b);
                if (!v.m.hasReferences(o.type)) return v.fail("the type has no references", .{});
            },
            .put => |o| {
                try v.address(o.address);
                if (!v.m.hasReferences(v.of(o.value))) return v.fail("the value has no references", .{});
                if (canCount(v.f.typeOf(o.address).kind)) return v.fail("the memory is in an object", .{});
            },
            .take => |o| {
                try v.address(o.address);
                if (result.kind != .owned) return v.fail("the result is not owned", .{});
                if (canCount(v.f.typeOf(o.address).kind)) return v.fail("the memory is in an object", .{});
            },
            .ref_store => |o| {
                try v.address(o.address);
                if (!v.m.hasReferences(v.of(o.value))) return v.fail("the value has no references", .{});
            },

            .transfer => |o| {
                if (v.f.typeOf(o.from).kind != .owned) return v.fail("only an owned value has a count", .{});
                if (!std.meta.eql(result, .{ .type = v.of(o.to), .kind = .owned })) return v.fail("the result is not an owned value of the same type", .{});
            },
            .keep => |o| if (!canCount(v.f.typeOf(o.a).kind)) return v.fail("the value has no counted objects", .{}),
            .retain, .retain_n, .release => |o| {
                const from = v.f.typeOf(o.a);
                if (from.kind == .none or from.kind == .unmanaged) return v.fail("the value has no counted objects", .{});
                if (in.op == .retain_n and in.results.len < 2) return v.fail("the operation has several results", .{});
                for (in.results) |value| {
                    if (!std.meta.eql(v.f.typeOf(value), .{ .type = from.type, .kind = .owned })) return v.fail("the result is not an owned value of the same type", .{});
                }
            },

            .call => |o| {
                try v.function(o.function);
                try v.call(v.m.functionAt(o.function).signature, o.args, in.results, null);
            },
            .call_indirect => |o| {
                try v.haveType(&.{v.of(o.callee)}, .ptr);
                try v.signature(o.signature);
                try v.call(o.signature, o.args, in.results, null);
            },
            .yield => {},

            .br => |o| try v.checkEdge(o.to),
            .cond_br => |o| {
                try v.haveType(&.{v.of(o.condition)}, .i1);
                try v.checkEdge(o.then);
                try v.checkEdge(o.@"else");
            },
            .@"switch" => |o| {
                var seen: std.AutoHashMapUnmanaged(i64, void) = .empty;
                for (o.cases) |case| {
                    if (!fits(case.value, v.of(o.value))) return v.fail("the operand is not an integer with room for {d}", .{case.value});
                    if ((try seen.getOrPut(v.arena, case.value)).found_existing) return v.fail("{d} has two cases", .{case.value});
                    try v.checkEdge(case.to);
                }
                if (v.of(o.value).bits() == null) return v.fail("the operand is not an integer", .{});
                try v.checkEdge(o.default);
            },
            .ret => |o| {
                if (v.f.signature.noreturn) return v.fail("the function does not return", .{});
                try v.same(o.values, v.f.signature.results, "the values are not the results of the function");
            },
            .@"unreachable" => {},
            .@"resume" => if (v.f.signature.nounwind) return v.fail("no panic leaves the function", .{}),
            .invoke => |o| {
                try v.function(o.function);
                try v.call(v.m.functionAt(o.function).signature, o.args, &.{}, o.to);
                try v.checkEdge(o.unwind);
            },
            .invoke_indirect => |o| {
                try v.haveType(&.{v.of(o.callee)}, .ptr);
                try v.signature(o.signature);
                try v.call(o.signature, o.args, &.{}, o.to);
                try v.checkEdge(o.unwind);
            },
            .nil_check => |o| {
                try v.address(o.address);
                try v.checkEdge(o.to);
                try v.checkEdge(o.unwind);
            },
            .bounds_check => |o| {
                try v.haveType(&.{ v.of(o.index), v.of(o.len) }, .i64);
                try v.checkEdge(o.to);
                try v.checkEdge(o.unwind);
            },
        }
    }

    /// Checks that every owned value is consumed exactly once on every way, and that
    /// the objects of all others live as long as something uses them.
    fn counts(v: *Verifier) Error!void {
        const count = v.f.values.items.len;
        const from = try ownership.origins(v.arena, v.f, v.graph);
        v.block = null;
        v.instruction = null;
        const expired = try ownership.findExpired(v.arena, v.m, v.f, v.graph, from);
        if (expired.findFirstSet()) |i| return v.fail("%{d} is used after its memory can have changed", .{i});
        v.needs = try ownership.owners(v.arena, v.f, v.graph, from, try .initEmpty(v.arena, count));
        const places = try borrow.placesOf(v.arena, v.f);
        const unkept = try borrow.findUnkept(v.arena, v.f, v.graph, places, v.needs);
        if (unkept.findFirstSet()) |i| return v.fail("nothing keeps the objects of %{d} on every way", .{i});
        if (v.f.signature.preserves and !try borrow.preserves(v.arena, v.m, v.f)) return v.fail("the function can release what was there before", .{});
        v.held = try .initEmpty(v.arena, count);
        const live: Liveness = try .init(v.arena, v.f, v.graph, v.needs);
        const doomed = try ownership.findDoomed(v.arena, v.f, v.graph);
        const definitions = try ownership.definitionsOf(v.arena, v.f);

        var uses: std.ArrayList(Value) = .empty;
        var list: std.ArrayList(mir.Edge) = .empty;
        for (v.f.blocks.items, 0..) |block, i| {
            v.block = i;
            // To consume a value is a use. So a block has exactly these from the ones
            // before, which is checked at the end of those.
            v.held.unsetAll();
            for (live.in[i].items) |value| v.held.set(@backingInt(value));
            v.hold(block.params);
            for (block.instructions.items, 0..) |*in, j| {
                v.instruction = j;
                uses.clearRetainingCapacity();
                try in.op.uses(v.arena, &uses);
                list.clearRetainingCapacity();
                try in.op.edges(v.arena, &list);
                var own = uses.items;
                for (list.items) |edge| own.len -= edge.args.len;
                // The result keeps the object of the first value from here on.
                if (in.op == .transfer) {
                    if (!ownership.haveSameObject(v.m, v.f, definitions, own[0], own[1])) return v.fail("%{d} and %{d} are not references to one object", .{ @backingInt(own[0]), @backingInt(own[1]) });
                    try v.checkHeld(own[0]);
                }
                const skipped: usize = @intFromBool(in.op == .transfer);
                const modes = try ownership.consumed(v.arena, v.m, v.f, in, own);
                for (own, modes) |value, mode| {
                    const definition = definitions[@backingInt(value)] orelse continue;
                    if (mode and definition.* == .local and in.op != .release) return v.fail("%{d} is in the frame, so only release can consume it", .{@backingInt(value)});
                }
                try v.consume(own[skipped..], modes[skipped..]);
                v.hold(in.results);
            }
            const before = v.held;
            for (list.items) |edge| {
                const to = @backingInt(edge.block);
                v.held = try before.clone(v.arena);
                const params = v.f.blocks.items[to].params;
                const modes = try v.arena.alloc(bool, edge.args.len);
                for (modes, params[params.len - modes.len ..]) |*mode, param| mode.* = v.f.typeOf(param).kind == .owned;
                // What the block does not use may be gone. Otherwise its owners are
                // in `live`.
                for (edge.args, modes) |arg, mode| if (mode) try v.consume(&.{arg}, &.{true});
                for (live.in[to].items) |value| {
                    if (!v.held.isSet(@backingInt(value))) return v.fail("%{d} is consumed, but b{d} uses it", .{ @backingInt(value), to });
                    v.held.unset(@backingInt(value));
                }
                if (v.held.findFirstSet()) |left| if (!doomed[to]) return v.fail("%{d} is not consumed on the way to b{d}", .{ left, to });
            }
            v.held = before;
            if (list.items.len > 0 or doomed[i]) continue;
            if (v.held.findFirstSet()) |left| return v.fail("%{d} is never consumed", .{left});
        }
    }

    fn hold(v: *Verifier, values: []const Value) void {
        for (values) |value| if (v.f.typeOf(value).kind == .owned) v.held.set(@backingInt(value));
    }

    fn consume(v: *Verifier, values: []const Value, modes: []const bool) Error!void {
        for (values) |value| try v.checkHeld(value);
        for (values, modes) |value, mode| if (mode) switch (v.f.typeOf(value).kind) {
            .none, .unmanaged => {},
            .borrowed => return v.fail("%{d} is borrowed, so nothing can consume it", .{@backingInt(value)}),
            .owned => {
                try v.checkHeld(value);
                v.held.unset(@backingInt(value));
            },
        };
        for (values, modes) |value, mode| if (!mode) try v.checkHeld(value);
    }

    /// Checks that the owned values are there that keep the objects of a value alive.
    fn checkHeld(v: *Verifier, value: Value) Error!void {
        for (v.needs[@backingInt(value)]) |owner| if (!v.held.isSet(@backingInt(owner))) {
            return v.fail("%{d} is used, but %{d} is consumed", .{ @backingInt(value), @backingInt(owner) });
        };
    }

    fn canCount(typed: mir.Kind) bool {
        return typed == .owned or typed == .borrowed;
    }

    fn of(v: *Verifier, value: Value) Type {
        return v.f.typeOf(value).type;
    }

    fn haveType(v: *Verifier, actual: []const Type, expected: Type) Error!void {
        for (actual) |t| if (t != expected) {
            var out: std.Io.Writer.Allocating = .init(v.arena);
            @import("text.zig").writeType(v.m, t, &out.writer) catch return error.OutOfMemory;
            out.writer.writeAll(" instead of ") catch return error.OutOfMemory;
            @import("text.zig").writeType(v.m, expected, &out.writer) catch return error.OutOfMemory;
            return v.fail("a value has the type {s}", .{out.written()});
        };
    }

    fn address(v: *Verifier, value: Value) Error!void {
        if (!v.of(value).isAddress()) return v.fail("%{d} is not an address", .{@backingInt(value)});
    }

    fn function(v: *Verifier, i: mir.FunctionIndex) Error!void {
        if (@backingInt(i) >= v.m.functions.items.len) return v.fail("there is no function {d}", .{@backingInt(i)});
    }

    /// Checks the kind of a value that lives as long as others.
    fn view(v: *Verifier, result: Typed, from: []const Value) Error!void {
        if (result.kind == .owned) return v.fail("the operation does not make an owned value", .{});
        for (from) |value| try v.flows(value, result.kind);
    }

    fn flows(v: *Verifier, value: Value, to: mir.Kind) Error!void {
        const from = v.f.typeOf(value).kind;
        if (to == .unmanaged and from != .none and from != .unmanaged) return v.fail("the result is unmanaged, but %{d} is not", .{@backingInt(value)});
    }

    fn partCount(v: *Verifier, t: Type) ?u64 {
        return switch (v.m.aggregateOf(t) orelse return null) {
            .@"struct" => |parts| parts.len,
            .array => |array| array.len,
        };
    }

    fn partType(v: *Verifier, t: Type, i: usize) Type {
        return switch (v.m.aggregateOf(t).?) {
            .@"struct" => |parts| parts[i],
            .array => |array| array.elem,
        };
    }

    fn partAt(v: *Verifier, aggregate: Value, i: u32) Error!Type {
        const count = v.partCount(v.of(aggregate)) orelse return v.fail("the operand is not an aggregate", .{});
        if (i >= count) return v.fail("the aggregate has {d} parts", .{count});
        return v.partType(v.of(aggregate), i);
    }
};

/// Integers are signed here, except that an `i1` is 0 or 1.
fn fits(value: i64, t: Type) bool {
    const bits = t.bits() orelse return false;
    if (bits == 1) return value == 0 or value == 1;
    const rest = value >> @intCast(bits - 1);
    return rest == 0 or rest == -1;
}
