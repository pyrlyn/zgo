//! MIR, the form of a program between GSIR and LLVM IR. Go's rules are
//! explicit in it, and references are counted in it. docs/mir.md describes
//! every operation.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");

pub const parse = text.parse;
pub const write = text.write;
pub const verify = @import("verify.zig").verify;
pub const Liveness = @import("liveness.zig").Liveness;
pub const ownership = @import("ownership.zig");
pub const borrow = @import("borrow.zig");
pub const escape = @import("escape.zig");
pub const polls = @import("polls.zig");
pub const unwind = @import("unwind.zig");

pub const Error = Allocator.Error || error{BadMir};

/// Of the names of functions that are one atomic instruction, such as `atomic:add.i32`.
pub const atomic_prefix = "atomic:";

/// What is wrong with a module or a text.
pub const Problem = struct {
    text: []const u8 = "",
    /// Of a text, from 1.
    line: ?usize = null,

    pub fn format(problem: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (problem.line) |line| try w.print("line {d}: ", .{line});
        try w.writeAll(problem.text);
    }
};

/// A machine type. The numbers from `first` on are aggregates of the module,
/// and equal ones have one number.
pub const Type = enum(u32) {
    i1,
    i8,
    i16,
    i32,
    i64,
    f32,
    f64,
    /// An address that is never counted, such as that of code or a descriptor.
    ptr,
    /// The address of something in an object that is counted, or null. It can
    /// also be an address on the stack or in static data, which is `unmanaged`.
    ref,
    _,

    pub const first = 9;

    /// Of an integer type.
    pub fn bits(t: Type) ?u7 {
        return switch (t) {
            .i1 => 1,
            .i8 => 8,
            .i16 => 16,
            .i32 => 32,
            .i64 => 64,
            else => null,
        };
    }

    pub fn isFloat(t: Type) bool {
        return t == .f32 or t == .f64;
    }

    pub fn isAddress(t: Type) bool {
        return t == .ptr or t == .ref;
    }
};

pub const Aggregate = union(enum) {
    @"struct": []const Type,
    array: struct { len: u64, elem: Type },
};

/// Who takes care of the references in a value.
pub const Kind = enum {
    /// The value has none.
    none,
    /// The value holds a count of each. An operation has to consume it.
    owned,
    /// Something else keeps the objects alive while the value is in use.
    borrowed,
    /// No reference is to a counted object.
    unmanaged,
};

/// A type, and the kind of its references.
pub const Typed = struct {
    type: Type,
    kind: Kind = .none,
};

pub const Value = enum(u32) { _ };
pub const BlockIndex = enum(u32) { entry, _ };
pub const FunctionIndex = enum(u32) { _ };
/// The name of something in static data that the linker finds.
pub const Symbol = struct { name: []const u8 };
/// The content of static data that nothing changes.
pub const Bytes = struct { text: []const u8 };

pub const Signature = struct {
    params: []const Typed = &.{},
    results: []const Typed = &.{},
    /// No panic leaves the function.
    nounwind: bool = false,
    /// The function does not return to the caller, but it can panic.
    noreturn: bool = false,
    /// It has the calling convention of C, like the functions of the runtime.
    c_abi: bool = false,
    /// It releases nothing that was there before the call. So what the caller has
    /// loaded from memory is still good behind it.
    preserves: bool = false,
};

/// Where to go on, and the values of the parameters of that block.
pub const Edge = struct {
    block: BlockIndex,
    args: []const Value = &.{},
};

/// In the source. The file is an index in `Module.files`; line 0 is unknown.
pub const Position = struct {
    file: u32 = 0,
    line: u32 = 0,
    column: u32 = 0,
};

pub const Instruction = struct {
    op: Op,
    results: []const Value = &.{},
    pos: Position = .{},
};

/// `text.zig` derives the text of an operation from the names and types of the
/// fields, in this order.
pub const Op = union(enum) {
    // Constants
    int: struct { value: i64 },
    float: struct { bits: FloatBits },
    zero,
    address: struct { symbol: Symbol },
    bytes: struct { content: Bytes },
    function: struct { function: FunctionIndex },

    // Integers
    add: Binary,
    sub: Binary,
    mul: Binary,
    sdiv: Binary,
    udiv: Binary,
    srem: Binary,
    urem: Binary,
    @"and": Binary,
    @"or": Binary,
    xor: Binary,
    shl: Binary,
    lshr: Binary,
    ashr: Binary,

    // Floating-point numbers
    fadd: Binary,
    fsub: Binary,
    fmul: Binary,
    fdiv: Binary,
    fneg: Unary,
    fmin: Binary,
    fmax: Binary,

    // Comparisons
    eq: Binary,
    ne: Binary,
    slt: Binary,
    sle: Binary,
    sgt: Binary,
    sge: Binary,
    ult: Binary,
    ule: Binary,
    ugt: Binary,
    uge: Binary,
    feq: Binary,
    fne: Binary,
    flt: Binary,
    fle: Binary,
    fgt: Binary,
    fge: Binary,

    // Conversions
    trunc: Unary,
    zext: Unary,
    sext: Unary,
    fptrunc: Unary,
    fpext: Unary,
    fptosi: Unary,
    fptoui: Unary,
    sitofp: Unary,
    uitofp: Unary,
    ptrtoint: Unary,
    inttoptr: Unary,

    // Values
    select: struct { condition: Value, then: Value, @"else": Value },
    make: struct { parts: []const Value },
    extract: struct { aggregate: Value, index: u32 },
    insert: struct { aggregate: Value, index: u32, part: Value },
    unpack: struct { aggregate: Value },

    // Memory
    stack: struct { type: Type },
    /// Room for an object of the function that has not left it. Only `release` can
    /// consume the address, and releases what the object has.
    local: struct { type: Type },
    alloc: struct { descriptor: Symbol, type: Type, count: Value, site: u32 },
    offset: struct { base: Value, bytes: Value },
    load: struct { address: Value },
    store: struct { value: Value, address: Value },
    ref_store: struct { value: Value, address: Value },
    ref_swap: struct { a: Value, b: Value, type: Type },
    /// For memory outside of objects that a call empties or fills: it has the counts of
    /// its references between the two.
    put: struct { value: Value, address: Value },
    take: struct { address: Value },
    keep: Unary,
    move: struct { to: Value, from: Value, bytes: Value },
    clear: struct { address: Value, bytes: Value },

    // Counts
    retain: Unary,
    retain_n: Unary,
    transfer: struct { to: Value, from: Value },
    release: Unary,

    // Calls
    call: struct { function: FunctionIndex, args: []const Value },
    call_indirect: struct { callee: Value, args: []const Value, signature: Signature },
    yield,

    // The last operation of a block
    br: struct { to: Edge },
    cond_br: struct { condition: Value, then: Edge, @"else": Edge },
    @"switch": struct { value: Value, cases: []const Case, default: Edge },
    ret: struct { values: []const Value },
    @"unreachable",
    @"resume",
    invoke: struct { function: FunctionIndex, args: []const Value, to: Edge, unwind: Edge },
    invoke_indirect: struct { callee: Value, args: []const Value, signature: Signature, to: Edge, unwind: Edge },
    nil_check: struct { address: Value, to: Edge, unwind: Edge },
    bounds_check: struct { index: Value, len: Value, to: Edge, unwind: Edge },

    pub const Unary = struct { a: Value };
    pub const Binary = struct { a: Value, b: Value };
    pub const Case = struct { value: i64, to: Edge };
    /// As in memory. An `f32` has the low half.
    pub const FloatBits = enum(u64) { _ };

    pub fn isTerminator(op: Op) bool {
        return @backingInt(std.meta.activeTag(op)) >= @backingInt(std.meta.Tag(Op).br);
    }

    /// Adds the values that the operation uses, in order.
    pub fn uses(op: Op, gpa: Allocator, list: *std.ArrayList(Value)) Allocator.Error!void {
        switch (op) {
            inline else => |payload| try collect(Value, gpa, list, payload),
        }
    }

    /// Adds the blocks to which the operation can go, in order.
    pub fn edges(op: Op, gpa: Allocator, list: *std.ArrayList(Edge)) Allocator.Error!void {
        switch (op) {
            inline else => |payload| try collect(Edge, gpa, list, payload),
        }
    }

    fn collect(comptime T: type, gpa: Allocator, list: *std.ArrayList(T), payload: anytype) Allocator.Error!void {
        switch (@TypeOf(payload)) {
            T => try list.append(gpa, payload),
            []const Value => if (T == Value) try list.appendSlice(gpa, payload),
            []const Case => for (payload) |case| try collect(T, gpa, list, case.to),
            Signature, Symbol, Bytes => {},
            else => |Payload| if (@typeInfo(Payload) == .@"struct") {
                inline for (@typeInfo(Payload).@"struct".field_names) |name| try collect(T, gpa, list, @field(payload, name));
            },
        }
    }

    /// The operation with others instead of its values or edges, as many as `uses`
    /// or `edges` adds and in the same order.
    pub fn replace(op: Op, comptime T: type, arena: Allocator, items: []const T) Allocator.Error!Op {
        var rest = items;
        switch (op) {
            inline else => |payload, tag| {
                var new = payload;
                try fill(T, arena, &rest, &new);
                std.debug.assert(rest.len == 0);
                return @unionInit(Op, @tagName(tag), new);
            },
        }
    }

    fn fill(comptime T: type, arena: Allocator, rest: *[]const T, place: anytype) Allocator.Error!void {
        switch (@TypeOf(place.*)) {
            T => {
                place.* = rest.*[0];
                rest.* = rest.*[1..];
            },
            []const Value => if (T == Value) {
                const len = place.len;
                place.* = try arena.dupe(Value, rest.*[0..len]);
                rest.* = rest.*[len..];
            },
            []const Case => {
                const cases = try arena.dupe(Case, place.*);
                for (cases) |*case| try fill(T, arena, rest, &case.to);
                place.* = cases;
            },
            Signature, Symbol, Bytes => {},
            else => |Payload| if (@typeInfo(Payload) == .@"struct") {
                inline for (@typeInfo(Payload).@"struct".field_names) |name| try fill(T, arena, rest, &@field(place, name));
            },
        }
    }

    /// Whether the last edge is for a panic.
    pub fn unwinds(op: Op) bool {
        return switch (op) {
            inline else => |payload| @typeInfo(@TypeOf(payload)) == .@"struct" and @hasField(@TypeOf(payload), "unwind"),
        };
    }
};

pub const Block = struct {
    params: []const Value = &.{},
    instructions: std.ArrayList(Instruction) = .empty,

    /// Of a verified block.
    pub fn terminator(block: Block) *const Instruction {
        return &block.instructions.items[block.instructions.items.len - 1];
    }
};

pub const Function = struct {
    name: []const u8,
    signature: Signature,
    /// The name for debuggers and stack traces. Empty for a function that is
    /// not in the source.
    title: []const u8 = "",
    pos: Position = .{},
    /// The function always has a frame of its own, which the runtime looks for.
    framed: bool = false,
    /// Those of the source that debuggers show.
    variables: std.ArrayList(Variable) = .empty,
    /// Other modules can have the function too, and the linker keeps one.
    shared: bool = false,
    /// Empty if the function is somewhere else.
    blocks: std.ArrayList(Block) = .empty,
    /// By `Value`. Those that nothing defines have no meaning.
    values: std.ArrayList(Typed) = .empty,

    pub fn typeOf(f: *const Function, value: Value) Typed {
        return f.values.items[@backingInt(value)];
    }

    /// The blocks to which each block can go.
    pub fn successors(f: *const Function, arena: Allocator) Allocator.Error![]const []const u32 {
        const result = try arena.alloc([]const u32, f.blocks.items.len);
        var edges: std.ArrayList(Edge) = .empty;
        for (f.blocks.items, result) |block, *all| {
            edges.clearRetainingCapacity();
            try block.terminator().op.edges(arena, &edges);
            const list = try arena.alloc(u32, edges.items.len);
            for (edges.items, list) |edge, *to| to.* = @backingInt(edge.block);
            all.* = list;
        }
        return result;
    }
};

/// A variable for debuggers. No code reads its memory.
pub const Variable = struct {
    name: []const u8,
    /// Where it is declared.
    pos: Position,
    /// Where it can be seen, if not in the whole function.
    from: Position = .{},
    to: Position = .{},
    /// The number that the type has in the source's table.
    type: u32,
    /// The number of the parameter that it is, from 1 on, or 0.
    parameter: u32 = 0,
    /// The result of a `stack` that has the value, or the address of it.
    memory: Value,
    is_address: bool = false,
};

/// Static data, such as a package-level variable.
pub const Data = struct {
    name: []const u8,
    /// Nothing changes it, and other modules can have it too.
    shared: bool = false,
    size: u64,
    alignment: u32,
    /// In order and without overlaps. All other bytes are zero.
    parts: []const Part = &.{},

    pub const Part = struct {
        offset: u64,
        value: Content,

        pub fn end(part: Part) u64 {
            return part.offset + part.value.size();
        }
    };

    pub const Content = union(enum) {
        int: Int,
        address: Address,
        /// The address of these bytes, which nothing changes.
        bytes: Bytes,
        /// The address of the code.
        function: FunctionIndex,

        pub const Int = struct { type: Type, value: i64 };
        pub const Address = struct { symbol: Symbol, offset: u64 = 0 };

        pub fn size(content: Content) u64 {
            return switch (content) {
                .int => |int| @divExact(int.type.bits().?, 8),
                .address, .bytes, .function => 8,
            };
        }
    };
};

pub const Module = struct {
    /// Has everything of the module.
    arena: Allocator,
    /// By the number of the type from `Type.first` on.
    aggregates: std.ArrayList(AggregateInfo) = .empty,
    aggregate_types: std.HashMapUnmanaged(Aggregate, Type, AggregateContext, 80) = .empty,
    files: std.ArrayList([]const u8) = .empty,
    data: std.ArrayList(Data) = .empty,
    functions: std.ArrayList(Function) = .empty,
    /// Whether the counts of references are in it. The verifier checks them then.
    counted: bool = false,

    const AggregateInfo = struct { aggregate: Aggregate, has_references: bool, layout: Layout };

    /// Of a value in memory, as LLVM and C have it.
    pub const Layout = struct { size: u64, alignment: u32 };
    /// Of a part, from the start of the aggregate.
    pub const Place = struct { offset: u64, layout: Layout };

    const AggregateContext = struct {
        pub fn hash(_: AggregateContext, a: Aggregate) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHashStrat(&hasher, a, .Deep);
            return hasher.final();
        }
        pub fn eql(_: AggregateContext, a: Aggregate, b: Aggregate) bool {
            return switch (a) {
                .@"struct" => |parts| b == .@"struct" and std.mem.eql(Type, parts, b.@"struct"),
                .array => b == .array and std.meta.eql(a.array, b.array),
            };
        }
    };

    pub fn aggregateType(m: *Module, aggregate: Aggregate) Allocator.Error!Type {
        const entry = try m.aggregate_types.getOrPut(m.arena, aggregate);
        if (!entry.found_existing) {
            const own: Aggregate = switch (aggregate) {
                .@"struct" => |parts| .{ .@"struct" = try m.arena.dupe(Type, parts) },
                .array => aggregate,
            };
            entry.key_ptr.* = own;
            entry.value_ptr.* = @fromBackingInt(@intCast(Type.first + m.aggregates.items.len));
            const has_references = switch (own) {
                .@"struct" => |parts| for (parts) |part| {
                    if (m.hasReferences(part)) break true;
                } else false,
                .array => |array| array.len > 0 and m.hasReferences(array.elem),
            };
            try m.aggregates.append(m.arena, .{ .aggregate = own, .has_references = has_references, .layout = m.aggregateLayout(own) });
        }
        return entry.value_ptr.*;
    }

    pub fn aggregateOf(m: *const Module, t: Type) ?Aggregate {
        return if (@backingInt(t) < Type.first) null else m.aggregates.items[@backingInt(t) - Type.first].aggregate;
    }

    fn aggregateLayout(m: *const Module, aggregate: Aggregate) Layout {
        switch (aggregate) {
            .array => |array| {
                const elem = m.layoutOf(array.elem);
                return .{ .size = array.len *| elem.size, .alignment = elem.alignment };
            },
            .@"struct" => {
                var result: Layout = .{ .size = 0, .alignment = 1 };
                var all: Places = .{ .module = m, .aggregate = aggregate };
                while (all.next()) |part| result = .{
                    .size = part.offset +| part.layout.size,
                    .alignment = @max(result.alignment, part.layout.alignment),
                };
                result.size = alignUp(result.size, result.alignment);
                return result;
            },
        }
    }

    pub fn layoutOf(m: *const Module, t: Type) Layout {
        const size: u32 = switch (t) {
            .i1, .i8 => 1,
            .i16 => 2,
            .i32, .f32 => 4,
            .i64, .f64, .ptr, .ref => 8,
            _ => return m.aggregates.items[@backingInt(t) - Type.first].layout,
        };
        return .{ .size = size, .alignment = size };
    }

    /// The places of the parts of an aggregate, in order.
    pub fn places(m: *const Module, t: Type) Places {
        return .{ .module = m, .aggregate = m.aggregateOf(t).? };
    }

    pub const Places = struct {
        module: *const Module,
        aggregate: Aggregate,
        index: u64 = 0,
        end: u64 = 0,

        pub fn next(p: *Places) ?Place {
            const part = switch (p.aggregate) {
                .@"struct" => |parts| if (p.index < parts.len) parts[p.index] else return null,
                .array => |array| if (p.index < array.len) array.elem else return null,
            };
            const layout = p.module.layoutOf(part);
            const offset = alignUp(p.end, layout.alignment);
            p.index += 1;
            p.end = offset +| layout.size;
            return .{ .offset = offset, .layout = layout };
        }
    };

    fn alignUp(offset: u64, alignment: u32) u64 {
        return (offset +| (alignment - 1)) & ~@as(u64, alignment - 1);
    }

    /// Whether values of the type have references, and so a kind.
    pub fn hasReferences(m: *const Module, t: Type) bool {
        if (@backingInt(t) < Type.first) return t == .ref;
        return m.aggregates.items[@backingInt(t) - Type.first].has_references;
    }

    pub fn addFunction(m: *Module, name: []const u8, signature: Signature) Allocator.Error!FunctionIndex {
        try m.functions.append(m.arena, .{ .name = name, .signature = signature });
        return @fromBackingInt(@intCast(m.functions.items.len - 1));
    }

    pub fn functionAt(m: *const Module, i: FunctionIndex) *Function {
        return &m.functions.items[@backingInt(i)];
    }
};

/// Adds blocks and operations to a function. It does not check anything.
pub const Builder = struct {
    module: *Module,
    function: FunctionIndex,
    block: BlockIndex = .entry,
    /// For the operations that follow.
    pos: Position = .{},
    /// Where panics go on. `call` makes the block when it needs one, and whoever builds the
    /// function has to end it then.
    handler: ?BlockIndex = null,
    /// Behind calls that do not return.
    nowhere: ?BlockIndex = null,

    /// Adds a block, and goes on at its end.
    pub fn startBlock(b: *Builder, params: []const Typed) Allocator.Error!BlockIndex {
        b.block = try b.addBlock(params);
        return b.block;
    }

    /// The entry block has the parameters of the function.
    pub fn addBlock(b: *Builder, params: []const Typed) Allocator.Error!BlockIndex {
        const f = b.module.functionAt(b.function);
        try f.blocks.append(b.module.arena, .{ .params = try b.addValues(params) });
        return @fromBackingInt(@intCast(f.blocks.items.len - 1));
    }

    pub fn param(b: *const Builder, i: usize) Value {
        return b.module.functionAt(b.function).blocks.items[@backingInt(b.block)].params[i];
    }

    /// Adds an operation and returns its results.
    pub fn add(b: *Builder, op: Op, results: []const Typed) Allocator.Error![]const Value {
        const values = try b.addValues(results);
        const block = &b.module.functionAt(b.function).blocks.items[@backingInt(b.block)];
        try block.instructions.append(b.module.arena, .{ .op = op, .results = values, .pos = b.pos });
        return values;
    }

    pub fn addOne(b: *Builder, op: Op, result: Typed) Allocator.Error!Value {
        return (try b.add(op, &.{result}))[0];
    }

    /// Adds a `call` or `call_indirect`. If it can panic it ends the block, and the next
    /// operation is in a new one.
    pub fn call(b: *Builder, op: Op, results: []const Typed) Allocator.Error![]const Value {
        if (ownership.signatureOf(b.module, op).?.nounwind) return b.add(op, results);
        const next = try b.addBlock(results);
        try b.invoke(op, next);
        b.block = next;
        return b.module.functionAt(b.function).blocks.items[@backingInt(next)].params;
    }

    /// Ends the block with such an operation whose function does not return.
    pub fn leave(b: *Builder, op: Op) Allocator.Error!void {
        if (ownership.signatureOf(b.module, op).?.nounwind) {
            _ = try b.add(op, &.{});
            return b.end(.@"unreachable");
        }
        const nowhere = b.nowhere orelse new: {
            const here = b.block;
            const new = try b.startBlock(&.{});
            try b.end(.@"unreachable");
            b.block = here;
            b.nowhere = new;
            break :new new;
        };
        return b.invoke(op, nowhere);
    }

    fn invoke(b: *Builder, op: Op, next: BlockIndex) Allocator.Error!void {
        const handler = b.handler orelse try b.addBlock(&.{});
        b.handler = handler;
        const to: Edge = .{ .block = next };
        const unwinding: Edge = .{ .block = handler };
        return b.end(switch (op) {
            .call => |o| .{ .invoke = .{ .function = o.function, .args = o.args, .to = to, .unwind = unwinding } },
            .call_indirect => |o| .{ .invoke_indirect = .{ .callee = o.callee, .args = o.args, .signature = o.signature, .to = to, .unwind = unwinding } },
            else => unreachable,
        });
    }

    /// Ends the function, if panics do nothing else in it than to leave it.
    pub fn finish(b: *Builder) Allocator.Error!void {
        b.block = b.handler orelse return;
        return b.end(.@"resume");
    }

    pub fn end(b: *Builder, terminator: Op) Allocator.Error!void {
        _ = try b.add(terminator, &.{});
    }

    fn addValues(b: *Builder, types: []const Typed) Allocator.Error![]const Value {
        const f = b.module.functionAt(b.function);
        const values = try b.module.arena.alloc(Value, types.len);
        for (values, f.values.items.len..) |*value, i| value.* = @fromBackingInt(@intCast(i));
        try f.values.appendSlice(b.module.arena, types);
        return values;
    }
};

pub const Pass = struct {
    name: []const u8,
    run: *const fn (gpa: Allocator, module: *Module) Allocator.Error!void,
};

/// Runs the passes in order. A debug build of zgo verifies the module before
/// the first one and after each. The text of `problem` is in the module's arena.
pub fn runPasses(gpa: Allocator, module: *Module, passes: []const Pass, problem: *Problem) Error!void {
    const check = builtin.mode == .debug;
    if (check) try verify(gpa, module, problem);
    for (passes) |pass| {
        try pass.run(gpa, module);
        if (check) verify(gpa, module, problem) catch |err| {
            if (err == error.BadMir) problem.text = try std.fmt.allocPrint(module.arena, "after {s}: {s}", .{ pass.name, problem.text });
            return err;
        };
    }
}
