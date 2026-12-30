const std = @import("std");
const gsir = @import("gsir.zig");
const Allocator = std.mem.Allocator;
const Error = gsir.Error;
const File = gsir.File;
const Op = gsir.Op;
const Operand = gsir.Operand;
const TypeIndex = gsir.TypeIndex;

/// Checks the rules of docs/gsir.md that `decode` does not. The text of
/// `problem` is in `arena`; everything else is freed.
pub fn verify(arena: Allocator, gpa: Allocator, file: *const File, problem: *gsir.Problem) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var body: std.heap.ArenaAllocator = .init(gpa);
    defer body.deinit();
    var v: Verifier = .{ .text = arena, .arena = scratch.allocator(), .file = file, .problem = problem };
    try v.packages();
    try v.types();
    try v.constants();
    try v.globals();
    try v.functions();
    try v.methodSets();
    for (file.functions, 0..) |*f, i| {
        if (!f.kind.hasBody()) continue;
        _ = body.reset(.retain_capacity);
        v.place = .{ .table = "function", .index = i };
        var b: Body = .{ .v = &v, .file = file, .arena = body.allocator(), .f = f };
        try b.check();
    }
}

/// As in Go's own compiler, which gives up at about the same depth.
const max_nesting = 1000;

const Verifier = struct {
    /// For the text of the problem.
    text: Allocator,
    arena: Allocator,
    file: *const File,
    problem: *gsir.Problem,
    place: Place = .{ .table = "package", .index = 0 },
    /// Whether `==` works on a type.
    comparable: std.DynamicBitSetUnmanaged = .{},
    /// Equal for types that `changetype` converts into each other.
    shapes: []u32 = &.{},

    const Place = struct {
        table: []const u8,
        index: usize,
        block: ?usize = null,
        instruction: usize = 0,
    };

    fn fail(v: *Verifier, comptime format: []const u8, args: anytype) Error {
        const at = v.place;
        var text: std.Io.Writer.Allocating = .init(v.text);
        v.writeProblem(&text.writer, at, format, args) catch return error.OutOfMemory;
        v.problem.* = .{ .text = text.written() };
        return error.BadGsir;
    }

    fn writeProblem(v: *Verifier, w: *std.Io.Writer, at: Place, comptime format: []const u8, args: anytype) !void {
        try w.print("{s} {d}", .{ at.table, at.index });
        if (std.mem.eql(u8, at.table, "function")) {
            try w.print(" ({s})", .{v.file.string(v.file.functions[at.index].symbol)});
        }
        if (at.block) |block| try w.print(", block {d}, instruction {d}", .{ block, at.instruction });
        try w.print(": " ++ format, args);
    }

    fn packages(v: *Verifier) Error!void {
        var seen: std.AutoHashMapUnmanaged(gsir.String, void) = .empty;
        for (v.file.packages, 0..) |package, i| {
            v.place = .{ .table = "package", .index = i };
            if (package.path == .empty) return v.fail("it has no path", .{});
            if ((try seen.getOrPut(v.arena, package.path)).found_existing) return v.fail("the path is there twice", .{});
        }
    }

    // Types

    fn types(v: *Verifier) Error!void {
        const all = v.file.types;
        for (all[TypeIndex.first..], TypeIndex.first..) |*t, i| {
            v.place = .{ .table = "type", .index = i };
            try v.typ(t);
        }
        v.shapes = try v.arena.alloc(u32, all.len);
        v.comparable = try .initEmpty(v.arena, all.len);
        // First, because `contents` can only stop at a type with a name.
        try v.walk(.nesting);
        try v.walk(.contents);
        for (all, 0..) |*t, i| switch (t.*) {
            .map => |map| {
                v.place = .{ .table = "type", .index = i };
                if (!v.isComparableType(map.key)) return v.fail("the keys of the map cannot be compared", .{});
            },
            else => {},
        };
    }

    fn typ(v: *Verifier, t: *const gsir.Type) Error!void {
        switch (t.*) {
            .predeclared, .range_iterator, .defer_stack => {},
            .pointer => |elem| if (elem == .none or v.file.typ(elem).* != .defer_stack) try v.value(elem),
            .slice => |elem| try v.value(elem),
            .array => |array| {
                try v.value(array.elem);
                if (array.len > std.math.maxInt(i64)) return v.fail("the array is too long", .{});
            },
            .map => |map| {
                try v.value(map.key);
                try v.value(map.elem);
            },
            .chan => |chan| try v.value(chan.elem),
            .@"struct" => |fields| for (fields) |field| try v.value(field.type),
            .func => |func| {
                for (func.params) |param| try v.value(param);
                for (func.results) |result| try v.value(result);
                if (!func.variadic) return;
                if (func.params.len == 0 or v.file.typ(func.params[func.params.len - 1]).* != .slice) {
                    return v.fail("the last parameter of a variadic function is a slice", .{});
                }
            },
            .interface => |methods| {
                for (methods) |method| {
                    if (v.file.typ(method.type).* != .func) return v.fail("a method needs a function type", .{});
                }
                try v.sortedMethods(gsir.Type.Method, methods);
            },
            .named => |named| {
                for (named.args) |arg| try v.value(arg);
                try v.value(named.underlying);
                if (v.file.typ(named.underlying).* == .named) return v.fail("the underlying type has a name", .{});
                if (named.package == .none and !std.mem.eql(u8, v.file.string(named.name), "error")) {
                    return v.fail("the type has no package", .{});
                }
            },
            .tuple => |parts| for (parts) |part| {
                if (part != .none) try v.value(part);
            },
        }
    }

    /// Fails for the types that only local values have.
    fn value(v: *Verifier, t: TypeIndex) Error!void {
        if (t == .none) return v.fail("a type is missing", .{});
        switch (v.file.typ(t).*) {
            .tuple, .range_iterator, .defer_stack => return v.fail("only local values have type {d}", .{t}),
            else => {},
        }
    }

    fn sortedMethods(v: *Verifier, comptime T: type, methods: []const T) Error!void {
        if (methods.len == 0) return;
        for (methods[0 .. methods.len - 1], methods[1..]) |a, b| {
            if (v.methodOrder(a, b) != .lt) return v.fail("the methods are not sorted", .{});
        }
    }

    /// By name, then by the path of the package.
    fn methodOrder(v: *Verifier, a: anytype, b: anytype) std.math.Order {
        const order = std.mem.order(u8, v.file.string(a.name), v.file.string(b.name));
        return if (order != .eq) order else std.mem.order(u8, v.path(a.package), v.path(b.package));
    }

    fn path(v: *Verifier, package: gsir.PackageRef) []const u8 {
        if (package == .none) return "";
        return v.file.string(v.file.packages[@backingInt(package) - 1].path);
    }

    const Edges = enum {
        /// To the types in the text of a type.
        nesting,
        /// To the types whose values are a part of its values.
        contents,
    };

    /// Returns the target of an edge, or null after the last one.
    fn edge(v: *Verifier, edges: Edges, t: TypeIndex, i: usize) ?TypeIndex {
        const nesting = edges == .nesting;
        return switch (v.file.typ(t).*) {
            .predeclared, .range_iterator, .defer_stack => null,
            .@"struct" => |fields| if (i < fields.len) fields[i].type else null,
            .array => |array| if (i == 0) array.elem else null,
            .named => |named| if (!nesting)
                (if (i == 0) named.underlying else null)
            else if (i < named.args.len) named.args[i] else null,
            .pointer, .slice => |elem| if (nesting and i == 0) elem else null,
            .map => |map| if (!nesting) null else switch (i) {
                0 => map.key,
                1 => map.elem,
                else => null,
            },
            .chan => |chan| if (nesting and i == 0) chan.elem else null,
            .func => |func| {
                if (!nesting) return null;
                if (i < func.params.len) return func.params[i];
                const r = i - func.params.len;
                return if (r < func.results.len) func.results[r] else null;
            },
            .interface => |methods| if (nesting and i < methods.len) methods[i].type else null,
            .tuple => |parts| if (nesting and i < parts.len) parts[i] else null,
        };
    }

    /// Visits every type after those that its edges lead to, and fails if it
    /// leads to itself. Without recursion, since a file can have a chain of
    /// named types of any length.
    fn walk(v: *Verifier, edges: Edges) Error!void {
        const count = v.file.types.len;
        const State = enum { new, open, done };
        const states = try v.arena.alloc(State, count);
        @memset(states, .new);
        const depths = try v.arena.alloc(u32, count);
        @memset(depths, 0);
        var ids: std.StringHashMapUnmanaged(u32) = .empty;
        var stack: std.ArrayList(struct { type: TypeIndex, next: usize }) = .empty;
        for (0..count) |root| {
            if (states[root] != .new) continue;
            states[root] = .open;
            try stack.append(v.arena, .{ .type = @fromBackingInt(@intCast(root)), .next = 0 });
            while (stack.items.len > 0) {
                const top = &stack.items[stack.items.len - 1];
                const t = @backingInt(top.type);
                v.place = .{ .table = "type", .index = t };
                if (v.edge(edges, top.type, top.next)) |to| {
                    const next = @backingInt(to);
                    switch (states[next]) {
                        .open => return v.fail("the type contains itself", .{}),
                        .new => {
                            states[next] = .open;
                            try stack.append(v.arena, .{ .type = to, .next = 0 });
                        },
                        .done => {
                            depths[t] = @max(depths[t], depths[next] + 1);
                            if (edges == .nesting and depths[t] > max_nesting) {
                                return v.fail("more than {d} types are nested", .{max_nesting});
                            }
                            top.next += 1;
                        },
                    }
                    continue;
                }
                states[t] = .done;
                _ = stack.pop();
                switch (edges) {
                    .nesting => v.shapes[t] = try v.shape(&ids, @fromBackingInt(@intCast(t))),
                    .contents => v.comparable.setValue(t, v.isComparable(@fromBackingInt(@intCast(t)))),
                }
            }
        }
    }

    /// Those of the types inside are known already.
    fn isComparable(v: *Verifier, t: TypeIndex) bool {
        return switch (v.file.typ(t).*) {
            .predeclared, .pointer, .chan, .interface => t != .none,
            .array => |array| v.isComparableType(array.elem),
            .named => |named| v.isComparableType(named.underlying),
            .@"struct" => |fields| for (fields) |field| {
                if (!v.isComparableType(field.type)) break false;
            } else true,
            else => false,
        };
    }

    fn isComparableType(v: *Verifier, t: TypeIndex) bool {
        return v.comparable.isSet(@backingInt(t));
    }

    /// Returns the first type that is equal to `t` without tags.
    fn shape(v: *Verifier, ids: *std.StringHashMapUnmanaged(u32), t: TypeIndex) Error!u32 {
        switch (v.file.typ(t).*) {
            .predeclared, .named => return @backingInt(t),
            else => |all| {
                var key: std.ArrayList(u8) = .empty;
                try key.append(v.arena, @backingInt(all));
                switch (all) {
                    inline else => |content| try v.shapeKey(&key, content),
                }
                const entry = try ids.getOrPut(v.arena, key.items);
                if (!entry.found_existing) entry.value_ptr.* = @backingInt(t);
                return entry.value_ptr.*;
            },
        }
    }

    fn shapeKey(v: *Verifier, key: *std.ArrayList(u8), content: anytype) Error!void {
        const T = @TypeOf(content);
        if (T == TypeIndex) {
            return key.appendSlice(v.arena, std.mem.asBytes(&v.shapes[@backingInt(content)]));
        }
        switch (@typeInfo(T)) {
            .pointer => {
                try key.appendSlice(v.arena, std.mem.asBytes(&content.len));
                for (content) |entry| try v.shapeKey(key, entry);
            },
            .@"struct" => |info| inline for (info.field_names) |name| {
                if (comptime std.mem.eql(u8, name, "tag")) continue;
                try v.shapeKey(key, @field(content, name));
            },
            .void => {},
            else => try key.appendSlice(v.arena, std.mem.asBytes(&content)),
        }
    }

    // The other tables

    fn constants(v: *Verifier) Error!void {
        for (v.file.constants, 0..) |c, i| {
            v.place = .{ .table = "constant", .index = i };
            try v.value(c.type);
            const bits: u7 = switch (v.file.underlying(c.type)) {
                .int8, .uint8 => 8,
                .int16, .uint16 => 16,
                .int32, .uint32 => 32,
                else => continue,
            };
            const fits = switch (c.value) {
                .int => |n| n == n << @intCast(64 - bits) >> @intCast(64 - bits),
                .uint => |n| n >> @intCast(bits) == 0,
                else => true,
            };
            if (!fits) return v.fail("the value does not fit into {d} bits", .{bits});
        }
    }

    fn globals(v: *Verifier) Error!void {
        for (v.file.globals, 0..) |*global, i| {
            v.place = .{ .table = "global", .index = i };
            const t = switch (v.file.typ(global.type).*) {
                .pointer => |elem| elem,
                else => return v.fail("the type is not a pointer", .{}),
            };
            try v.value(t);
            if (global.defined != (global.package == .own)) {
                return v.fail("the file defines the variables of its own package, and no others", .{});
            }
            if (!global.defined and (global.link_name != .empty or global.embeds.len > 0)) {
                return v.fail("only the file that defines it has its link name and embedded files", .{});
            }
            if (global.embeds.len == 0) continue;
            for (global.embeds[0 .. global.embeds.len - 1], global.embeds[1..]) |a, b| {
                if (!std.mem.lessThan(u8, v.file.string(a.name), v.file.string(b.name))) {
                    return v.fail("the embedded files are not sorted", .{});
                }
            }
            const underlying = v.file.underlying(t);
            const single = switch (v.file.typ(underlying).*) {
                .slice => |elem| v.file.underlying(elem) == .uint8,
                else => underlying == .string,
            };
            if (!single and v.file.typ(underlying).* != .@"struct") {
                return v.fail("a variable of this type has no embedded files", .{});
            }
            if (single and global.embeds.len != 1) return v.fail("only one file can be embedded here", .{});
        }
    }

    fn functions(v: *Verifier) Error!void {
        var symbols: std.AutoHashMapUnmanaged(gsir.String, void) = .empty;
        for (v.file.globals, 0..) |global, i| {
            v.place = .{ .table = "global", .index = i };
            try v.symbol(&symbols, global.symbol);
        }
        for (v.file.functions, 0..) |*f, i| {
            v.place = .{ .table = "function", .index = i };
            try v.symbol(&symbols, f.symbol);
            const own = f.package != .none and @backingInt(f.package) == 1;
            switch (f.kind) {
                .imported => {
                    if (own) return v.fail("the file has to define the function", .{});
                    if (f.link_name != .empty) return v.fail("only the file of its package has the link name", .{});
                },
                .defined, .external => if (!own) return v.fail("the function belongs to another package", .{}),
                .shared => {},
            }
            if (f.flags.no_escape and f.kind.hasBody()) return v.fail("noescape on a function with a body", .{});
            if (f.flags.wrapper and f.kind != .shared) return v.fail("a wrapper has to be shared", .{});
            for (f.free) |free| try v.value(free.type);
            if (f.flags.loop_body and f.parent == .none) return v.fail("a loop body needs a parent", .{});
        }
        try v.parents();
    }

    fn symbol(v: *Verifier, seen: *std.AutoHashMapUnmanaged(gsir.String, void), s: gsir.String) Error!void {
        if (s == .empty) return v.fail("it has no symbol", .{});
        if ((try seen.getOrPut(v.arena, s)).found_existing) {
            return v.fail("the symbol {s} is there twice", .{v.file.string(s)});
        }
    }

    /// Checks that no function is inside itself.
    fn parents(v: *Verifier) Error!void {
        const all = v.file.functions;
        // The function from which the walk came here, + 1.
        const seen = try v.arena.alloc(u32, all.len);
        @memset(seen, 0);
        for (0..all.len) |start| {
            var i: u32 = @intCast(start);
            while (seen[i] == 0) {
                seen[i] = @intCast(start + 1);
                i = all[i].parent.index() orelse break;
            } else if (seen[i] == start + 1) {
                v.place = .{ .table = "function", .index = i };
                return v.fail("the function is inside itself", .{});
            }
        }
    }

    fn methodSets(v: *Verifier) Error!void {
        var previous: TypeIndex = .none;
        for (v.file.method_sets, 0..) |set, i| {
            v.place = .{ .table = "method set", .index = i };
            try v.value(set.type);
            if (@backingInt(set.type) <= @backingInt(previous)) return v.fail("the method sets are not sorted", .{});
            previous = set.type;
            if (v.isInterface(set.type)) return v.fail("an interface has no method set", .{});
            if (set.methods.len == 0) return v.fail("the method set is empty", .{});
            try v.sortedMethods(gsir.MethodSet.Method, set.methods);
            for (set.methods) |method| {
                const f = &v.file.functions[@backingInt(method.function)];
                const params = v.file.typ(f.type).func.params;
                if (params.len == 0 or params[0] != set.type) {
                    return v.fail("{s} takes another receiver", .{v.file.string(f.symbol)});
                }
                if (f.free.len > 0) return v.fail("{s} has free variables", .{v.file.string(f.symbol)});
            }
        }
    }

    fn isInterface(v: *Verifier, t: TypeIndex) bool {
        return v.file.typ(v.file.underlying(t)).* == .interface;
    }

    /// Whether `changetype` can make a `to` of a `from`.
    fn convertible(v: *Verifier, from: TypeIndex, to: TypeIndex) bool {
        const a = v.file.underlying(from);
        const b = v.file.underlying(to);
        if (v.sameShape(a, b)) return true;
        const x = v.file.typ(a);
        const y = v.file.typ(b);
        if (x.* == .pointer and y.* == .pointer) {
            return v.sameShape(v.file.underlying(x.pointer), v.file.underlying(y.pointer));
        }
        return x.* == .chan and y.* == .chan and x.chan.dir == .both and v.sameShape(x.chan.elem, y.chan.elem);
    }

    fn sameShape(v: *Verifier, a: TypeIndex, b: TypeIndex) bool {
        return v.shapes[@backingInt(a)] == v.shapes[@backingInt(b)];
    }
};

/// Checks the body of one function.
const Body = struct {
    v: *Verifier,
    file: *const File,
    arena: Allocator,
    f: *const gsir.Function,
    values: []Value = &.{},
    blocks: []Block = &.{},
    /// How many values exist before the current instruction.
    defined: u32 = 0,
    /// Those that block 0 defines before anything in it can trap.
    safe: u32 = 0,

    const Value = struct {
        type: TypeIndex,
        block: u32 = 0,
        /// Null for parameters and free variables.
        instruction: ?*const gsir.Instruction = null,
    };

    const Block = struct {
        /// Sorted.
        predecessors: []u32 = &.{},
        /// The position in reverse postorder.
        order: u32 = unreached,
        /// The nearest block that every way here goes through.
        dominator: u32 = 0,
        /// The dominated blocks have the numbers from here to `last`.
        first: u32 = 0,
        last: u32 = 0,

        const unreached = std.math.maxInt(u32);
    };

    fn fail(b: *Body, comptime format: []const u8, args: anytype) Error {
        return b.v.fail(format, args);
    }

    fn at(b: *Body, block: usize, instruction: usize) void {
        b.v.place.block = block;
        b.v.place.instruction = instruction;
    }

    fn check(b: *Body) Error!void {
        try b.collect();
        try b.controlFlow();
        try b.dominators();
        try b.defers();
        const variables = b.file.typ(b.f.type).func.params.len + b.f.free.len;
        b.defined = @intCast(variables);
        for (b.f.blocks, 0..) |block, i| {
            const recover = i != 0 and i == @backingInt(b.f.recover);
            var phis = true;
            for (block, 0..) |*in, j| {
                b.at(i, j);
                if (in.op != .phi) phis = false else if (!phis) return b.fail("a phi after another instruction", .{});
                if (recover and in.op != .load and in.op != .@"return") {
                    return b.fail("the recover block only loads and returns", .{});
                }
                try b.checkInstruction(in, @intCast(i), recover);
                if (in.type != .none) b.defined += 1;
            }
        }
    }

    /// Numbers the values and checks where the terminators are.
    fn collect(b: *Body) Error!void {
        const func = b.file.typ(b.f.type).func;
        var values: std.ArrayList(Value) = .empty;
        for (func.params) |t| try values.append(b.arena, .{ .type = t });
        for (b.f.free) |free| try values.append(b.arena, .{ .type = free.type });
        b.safe = @intCast(values.items.len);
        var safe = true;
        for (b.f.blocks, 0..) |block, i| {
            b.at(i, 0);
            if (block.len == 0) return b.fail("the block is empty", .{});
            if (i != 0) safe = false;
            for (block, 0..) |*in, j| {
                b.at(i, j);
                if (Op.isTerminator(in.op) != (j == block.len - 1)) {
                    return b.fail("a block has one terminator, at its end", .{});
                }
                if (safe and canTrap(values.items, in.op)) safe = false;
                if (in.type == .none) {
                    if (Op.hasResult(in.op) and in.op != .call) return b.fail("the result has no type", .{});
                    continue;
                }
                try values.append(b.arena, .{ .type = in.type, .block = @intCast(i), .instruction = in });
                if (safe) b.safe += 1;
            }
        }
        if (values.items.len > Operand.max_index) return b.fail("too many values", .{});
        b.values = values.items;
    }

    /// Whether the instruction may trap, without a look at the types.
    fn canTrap(values: []const Value, op: Op) bool {
        return switch (op) {
            .load => |p| !isVariable(values, p),
            .store => |store| !isVariable(values, store.address),
            .local, .new, .phi, .add, .sub, .mul, .@"and", .@"or", .xor, .andnot => false,
            .lss, .leq, .gtr, .geq, .not, .neg, .com => false,
            .changetype, .convert, .changeinterface, .makeinterface, .typeassertok => false,
            .makeclosure, .makemap, .field, .extract, .range, .next => false,
            .call => |call| call.callee != .builtin or call.callee.builtin != .deferstack,
            else => true,
        };
    }

    /// Whether it is the address of a variable, which is never nil.
    fn isVariable(values: []const Value, address: Operand) bool {
        if (address == .none) return false;
        switch (address.kind()) {
            .local => {
                if (address.index() >= values.len) return false;
                const from = values[address.index()].instruction orelse return false;
                return from.op == .local or from.op == .new;
            },
            else => |kind| return kind == .global,
        }
    }

    // Blocks

    fn successors(b: *Body, block: usize) [2]?u32 {
        const all = b.f.blocks[block];
        return switch (all[all.len - 1].op) {
            .jump => |to| .{ @backingInt(to), null },
            .@"if" => |branch| .{ @backingInt(branch.then), @backingInt(branch.@"else") },
            else => .{ null, null },
        };
    }

    fn controlFlow(b: *Body) Error!void {
        const count = b.f.blocks.len;
        b.blocks = try b.arena.alloc(Block, count);
        @memset(b.blocks, .{});
        const lens = try b.arena.alloc(u32, count);
        @memset(lens, 0);
        for (0..count) |i| {
            const next = b.successors(i);
            b.at(i, b.f.blocks[i].len - 1);
            if (next[0] != null and next[0] == next[1]) return b.fail("both ways lead to one block", .{});
            for (next) |to| if (to) |block| {
                if (block == 0 or block == @backingInt(b.f.recover)) {
                    return b.fail("nothing can jump to block {d}", .{block});
                }
                lens[block] += 1;
            };
        }
        for (b.blocks, lens) |*block, len| block.predecessors = try b.arena.alloc(u32, len);
        @memset(lens, 0);
        for (0..count) |i| {
            for (b.successors(i)) |to| if (to) |block| {
                b.blocks[block].predecessors[lens[block]] = @intCast(i);
                lens[block] += 1;
            };
        }
    }

    /// Finds the dominators as described by Cooper, Harvey and Kennedy in "A
    /// Simple, Fast Dominance Algorithm".
    fn dominators(b: *Body) Error!void {
        const count = b.blocks.len;
        const visited = try b.arena.alloc(bool, count);
        @memset(visited, false);
        var postorder: std.ArrayList(u32) = .empty;
        var stack: std.ArrayList(struct { block: u32, next: u2 = 0 }) = .empty;
        visited[0] = true;
        try stack.append(b.arena, .{ .block = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next == 2) {
                try postorder.append(b.arena, top.block);
                _ = stack.pop();
                continue;
            }
            const next = b.successors(top.block)[top.next];
            top.next += 1;
            const block = next orelse continue;
            if (visited[block]) continue;
            visited[block] = true;
            try stack.append(b.arena, .{ .block = block });
        }
        const order = postorder.items;
        std.mem.reverse(u32, order);
        for (order, 0..) |block, i| b.blocks[block].order = @intCast(i);
        for (visited, 0..) |reached, i| {
            b.at(i, 0);
            if (!reached and i != @backingInt(b.f.recover)) return b.fail("nothing leads to the block", .{});
        }

        // 0 stands for "not known yet", which is right in the end only for
        // the blocks that block 0 dominates directly.
        const known = try b.arena.alloc(bool, count);
        @memset(known, false);
        known[0] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (order[1..]) |block| {
                var new: ?u32 = null;
                for (b.blocks[block].predecessors) |predecessor| {
                    if (!known[predecessor]) continue;
                    new = if (new) |other| b.common(other, predecessor) else predecessor;
                }
                if (known[block] and b.blocks[block].dominator == new.?) continue;
                b.blocks[block].dominator = new.?;
                known[block] = true;
                changed = true;
            }
        }

        // `last` counts the dominated blocks first. A block comes after its
        // dominator in `order`.
        for (0..order.len - 1) |i| {
            const block = &b.blocks[order[order.len - 1 - i]];
            b.blocks[block.dominator].last += block.last + 1;
        }
        const next = try b.arena.alloc(u32, count);
        next[0] = 1;
        for (order[1..]) |i| {
            const block = &b.blocks[i];
            block.first = next[block.dominator];
            next[block.dominator] += block.last + 1;
            next[i] = block.first + 1;
            block.last += block.first;
        }
    }

    fn common(b: *Body, x: u32, y: u32) u32 {
        var a = x;
        var c = y;
        while (a != c) {
            while (b.blocks[a].order > b.blocks[c].order) a = b.blocks[a].dominator;
            while (b.blocks[c].order > b.blocks[a].order) c = b.blocks[c].dominator;
        }
        return a;
    }

    fn dominates(b: *Body, a: u32, c: u32) bool {
        const first = b.blocks[c].first;
        return b.blocks[a].first <= first and first <= b.blocks[a].last;
    }

    /// Checks that a function that defers calls also runs them.
    fn defers(b: *Body) Error!void {
        const place = b.v.place;
        const has_defers = for (b.f.blocks) |block| {
            for (block) |in| switch (in.op) {
                .@"defer" => |d| if (d.stack == .none) break,
                .call => |call| if (call.callee == .builtin and call.callee.builtin == .deferstack) break,
                else => {},
            } else continue;
            break true;
        } else false;
        b.v.place.block = null;
        if (has_defers != (b.f.recover != .entry)) {
            return b.fail("a function has a recover block exactly if it has defers", .{});
        }
        b.v.place = place;
        if (!has_defers) return;

        // Follow the ways without `rundefers`.
        const visited = try b.arena.alloc(bool, b.blocks.len);
        @memset(visited, false);
        visited[0] = true;
        var stack: std.ArrayList(u32) = .empty;
        try stack.append(b.arena, 0);
        while (stack.pop()) |i| {
            const block = b.f.blocks[i];
            for (block) |in| {
                if (in.op == .rundefers) break;
            } else {
                b.at(i, block.len - 1);
                if (block[block.len - 1].op == .@"return") return b.fail("a way to the return has no rundefers", .{});
                for (b.successors(i)) |to| {
                    const next = to orelse continue;
                    if (visited[next]) continue;
                    visited[next] = true;
                    try stack.append(b.arena, next);
                }
            }
        }
    }

    // Instructions

    fn need(b: *Body, ok: bool, comptime format: []const u8, args: anytype) Error!void {
        if (!ok) return b.fail(format, args);
    }

    fn typ(b: *Body, t: TypeIndex) gsir.Type {
        return b.file.typ(b.file.underlying(t)).*;
    }

    /// Checks that the operand is there and that its value exists, and
    /// returns its type.
    fn operand(b: *Body, o: Operand, block: u32, recover: bool) Error!TypeIndex {
        if (o == .none) return b.fail("an operand is missing", .{});
        switch (o.kind()) {
            .constant => return b.file.constants[o.index()].type,
            .global => return b.file.globals[o.index()].type,
            .function => {
                const f = &b.file.functions[o.index()];
                if (f.free.len > 0) return b.fail("only makeclosure takes a function with free variables", .{});
                return f.type;
            },
            .local => {
                const i = o.index();
                if (i >= b.values.len) return b.fail("there is no t{d}", .{i});
                const value = b.values[i];
                const exists = if (recover)
                    i < b.safe or (value.block == block and value.instruction != null and i < b.defined)
                else if (value.block == block) i < b.defined else b.dominates(value.block, block);
                if (!exists) return b.fail("t{d} does not exist here", .{i});
                return value.type;
            },
        }
    }

    const Use = struct {
        b: *Body,
        block: u32,
        recover: bool,

        fn typ(use: Use, o: Operand) Error!TypeIndex {
            return use.b.operand(o, use.block, use.recover);
        }

        fn is(use: Use, o: Operand, t: TypeIndex) Error!void {
            const has = try use.typ(o);
            if (has != t) return use.b.fail("an operand has type {d} instead of {d}", .{ has, t });
        }

        fn integer(use: Use, o: Operand) Error!void {
            const t = try use.typ(o);
            if (!use.b.file.underlying(t).isInteger()) return use.b.fail("type {d} is not an integer", .{t});
        }

        fn optionalInteger(use: Use, o: Operand) Error!void {
            if (o != .none) try use.integer(o);
        }

        /// Returns what the pointer points to.
        fn pointer(use: Use, o: Operand) Error!TypeIndex {
            const t = try use.typ(o);
            return switch (use.b.typ(t)) {
                .pointer => |elem| elem,
                else => use.b.fail("type {d} is not a pointer", .{t}),
            };
        }

        fn chan(use: Use, o: Operand, wrong: gsir.Type.Dir) Error!TypeIndex {
            const t = try use.typ(o);
            switch (use.b.typ(t)) {
                .chan => |c| if (c.dir != wrong) return c.elem,
                else => {},
            }
            return use.b.fail("type {d} is not a channel for this", .{t});
        }

        fn map(use: Use, o: Operand) Error!gsir.Type.Map {
            const t = try use.typ(o);
            return switch (use.b.typ(t)) {
                .map => |m| m,
                else => use.b.fail("type {d} is not a map", .{t}),
            };
        }
    };

    fn result(b: *Body, in: *const gsir.Instruction, t: TypeIndex) Error!void {
        if (in.type != t) return b.fail("the result has type {d} instead of {d}", .{ in.type, t });
    }

    fn resultPointer(b: *Body, in: *const gsir.Instruction, elem: TypeIndex) Error!void {
        switch (b.file.typ(in.type).*) {
            .pointer => |to| if (to == elem) return,
            else => {},
        }
        return b.fail("the result is not a pointer to type {d}", .{elem});
    }

    fn resultTuple(b: *Body, in: *const gsir.Instruction, parts: []const TypeIndex) Error!void {
        switch (b.file.typ(in.type).*) {
            .tuple => |has| if (std.mem.eql(TypeIndex, has, parts)) return,
            else => {},
        }
        return b.fail("the result is not the right tuple", .{});
    }

    fn resultBool(b: *Body, in: *const gsir.Instruction) Error!void {
        try b.need(b.file.underlying(in.type) == .bool, "the result is not a boolean", .{});
    }

    fn isZero(b: *Body, o: Operand) bool {
        return o.kind() == .constant and b.file.constants[o.index()].value == .zero;
    }

    fn checkInstruction(b: *Body, in: *const gsir.Instruction, block: u32, recover: bool) Error!void {
        const use: Use = .{ .b = b, .block = block, .recover = recover };
        switch (in.op) {
            .local, .new => try b.need(b.file.typ(in.type).* == .pointer, "the result is not a pointer", .{}),
            .load => |p| try b.result(in, try use.pointer(p)),
            .store => |store| try use.is(store.value, try use.pointer(store.address)),
            .phi => |phi| {
                const predecessors = b.blocks[block].predecessors;
                const matches = phi.edges.len == predecessors.len and for (phi.edges, predecessors) |edge, from| {
                    if (@backingInt(edge.block) != from) break false;
                } else true;
                if (!matches) return b.fail("a phi has one value for each block before it, sorted", .{});
                const defined = b.defined;
                defer b.defined = defined;
                b.defined = @intCast(b.values.len);
                for (phi.edges) |edge| {
                    const from: Use = .{ .b = b, .block = @backingInt(edge.block), .recover = false };
                    try from.is(edge.value, in.type);
                }
            },
            .add, .sub, .mul, .quo, .rem, .@"and", .@"or", .xor, .andnot => |binary| {
                try use.is(binary.x, in.type);
                try use.is(binary.y, in.type);
                const t = b.file.underlying(in.type);
                const ok = switch (in.op) {
                    .add => t.isNumber() or t == .string,
                    .sub, .mul, .quo => t.isNumber(),
                    else => t.isInteger(),
                };
                if (!ok) return b.fail("type {d} has no {t}", .{ in.type, in.op });
            },
            .shl, .shr => |shift| {
                try use.is(shift.x, in.type);
                try use.integer(shift.x);
                try use.integer(shift.y);
            },
            .eql, .neq => |binary| {
                const t = try use.typ(binary.x);
                const other = try use.typ(binary.y);
                if (!b.v.convertible(t, other) and !b.v.convertible(other, t)) {
                    return b.fail("type {d} cannot be compared with type {d}", .{ t, other });
                }
                try b.resultBool(in);
                if (b.v.isComparableType(t)) return;
                const ok = switch (b.typ(t)) {
                    .slice, .map, .func => b.isZero(binary.x) or b.isZero(binary.y),
                    else => false,
                };
                if (!ok) return b.fail("values of type {d} cannot be compared", .{t});
            },
            .lss, .leq, .gtr, .geq => |binary| {
                const t = try use.typ(binary.x);
                try use.is(binary.y, t);
                try b.resultBool(in);
                const kind = b.file.underlying(t);
                if (!kind.isInteger() and !kind.isFloat() and kind != .string) {
                    return b.fail("type {d} has no order", .{t});
                }
            },
            .not, .neg, .com => |x| {
                try use.is(x, in.type);
                const t = b.file.underlying(in.type);
                const ok = switch (in.op) {
                    .not => t == .bool,
                    .neg => t.isNumber(),
                    else => t.isInteger(),
                };
                if (!ok) return b.fail("type {d} has no {t}", .{ in.type, in.op });
            },
            .changetype => |x| {
                const from = try use.typ(x);
                if (!b.v.convertible(from, in.type)) {
                    return b.fail("type {d} is not another name for type {d}", .{ in.type, from });
                }
            },
            .convert => |x| {
                const from = try use.typ(x);
                if (!b.converts(from, in.type)) {
                    return b.fail("there is no conversion from type {d} to type {d}", .{ from, in.type });
                }
            },
            .changeinterface => |x| {
                const from = b.typ(try use.typ(x));
                const to = b.typ(in.type);
                if (from != .interface or to != .interface) return b.fail("one type is not an interface", .{});
                var i: usize = 0;
                for (to.interface) |method| {
                    while (i < from.interface.len and b.v.methodOrder(from.interface[i], method) == .lt) i += 1;
                    if (i == from.interface.len or !std.meta.eql(from.interface[i], method)) {
                        return b.fail("the operand has no method {s}", .{b.file.string(method.name)});
                    }
                }
            },
            .slicetoarray => |x| {
                const from = b.typ(try use.typ(x));
                if (from == .slice) switch (b.typ(in.type)) {
                    .pointer => |elem| switch (b.typ(elem)) {
                        .array => |array| if (array.elem == from.slice) return,
                        else => {},
                    },
                    else => {},
                };
                return b.fail("this is not a slice and a pointer to an array of the same elements", .{});
            },
            .makeinterface => |x| {
                const t = try use.typ(x);
                try b.v.value(t);
                try b.need(!b.v.isInterface(t), "the operand is an interface already", .{});
                try b.need(b.v.isInterface(in.type), "the result is not an interface", .{});
            },
            .typeassert, .typeassertok => |assert| {
                try b.need(b.v.isInterface(try use.typ(assert.x)), "the operand is not an interface", .{});
                try b.v.value(assert.type);
                if (in.op == .typeassert) return b.result(in, assert.type);
                try b.resultTuple(in, &.{ assert.type, .bool });
            },
            .makeclosure => |closure| {
                const f = &b.file.functions[closure.function.index()];
                try b.result(in, f.type);
                for (closure.free, f.free) |o, free| try use.is(o, free.type);
            },
            .makeslice => |make| {
                try b.need(b.typ(in.type) == .slice, "the result is not a slice", .{});
                try use.integer(make.len);
                try use.integer(make.cap);
            },
            .makemap => |hint| {
                try b.need(b.typ(in.type) == .map, "the result is not a map", .{});
                try use.optionalInteger(hint);
            },
            .makechan => |size| {
                try b.need(b.typ(in.type) == .chan, "the result is not a channel", .{});
                try use.integer(size);
            },
            .slice => |slice| {
                const t = try use.typ(slice.x);
                switch (b.typ(t)) {
                    .slice => try b.result(in, t),
                    .pointer => |elem| {
                        const array = b.typ(elem);
                        const to = b.typ(in.type);
                        const ok = array == .array and to == .slice and to.slice == array.array.elem;
                        if (!ok) return b.fail("this is not an array's address and a slice of the same elements", .{});
                    },
                    else => {
                        if (b.file.underlying(t) != .string) return b.fail("type {d} has no slices", .{t});
                        try b.result(in, t);
                        if (slice.max != .none) return b.fail("a string has no capacity", .{});
                    },
                }
                try use.optionalInteger(slice.low);
                try use.optionalInteger(slice.high);
                try use.optionalInteger(slice.max);
            },
            .fieldaddr, .field => |member| {
                const t = if (in.op == .field) try use.typ(member.x) else try use.pointer(member.x);
                const fields = switch (b.typ(t)) {
                    .@"struct" => |fields| fields,
                    else => return b.fail("type {d} is not a struct", .{t}),
                };
                if (member.index >= fields.len) return b.fail("there is no field {d}", .{member.index});
                const field = fields[member.index].type;
                if (in.op == .field) try b.result(in, field) else try b.resultPointer(in, field);
            },
            .indexaddr => |index| {
                try use.integer(index.index);
                const t = try use.typ(index.x);
                switch (b.typ(t)) {
                    .slice => |elem| return b.resultPointer(in, elem),
                    .pointer => |to| switch (b.typ(to)) {
                        .array => |array| return b.resultPointer(in, array.elem),
                        else => {},
                    },
                    else => {},
                }
                return b.fail("type {d} has no elements with an address", .{t});
            },
            .index => |index| {
                try use.integer(index.index);
                const t = try use.typ(index.x);
                switch (b.typ(t)) {
                    .array => |array| return b.result(in, array.elem),
                    else => if (b.file.underlying(t) == .string) return b.result(in, .uint8),
                }
                return b.fail("type {d} is neither an array nor a string", .{t});
            },
            .extract => |member| {
                const t = try use.typ(member.x);
                const parts = switch (b.file.typ(t).*) {
                    .tuple => |parts| parts,
                    else => return b.fail("type {d} is not a tuple", .{t}),
                };
                if (member.index >= parts.len) return b.fail("there is no part {d}", .{member.index});
                try b.result(in, parts[member.index]);
            },
            .lookup, .lookupok => |lookup| {
                const map = try use.map(lookup.x);
                try use.is(lookup.index, map.key);
                if (in.op == .lookup) return b.result(in, map.elem);
                try b.resultTuple(in, &.{ map.elem, .bool });
            },
            .mapupdate => |update| {
                const map = try use.map(update.map);
                try use.is(update.key, map.key);
                try use.is(update.value, map.elem);
            },
            .range => |x| {
                const t = try use.typ(x);
                const ok = b.typ(t) == .map or b.file.underlying(t) == .string;
                if (!ok) return b.fail("type {d} is neither a string nor a map", .{t});
                try b.need(b.file.typ(in.type).* == .range_iterator, "the result is not an iterator", .{});
            },
            .next => |iterator| {
                _ = try use.typ(iterator);
                const from = if (iterator.kind() == .local) b.values[iterator.index()].instruction else null;
                if (from == null or from.?.op != .range) return b.fail("the operand is not the result of range", .{});
                // Checked at the range, or soon: it can be in a later block.
                const over = b.valueType(from.?.op.range) orelse return b.fail("the range is wrong", .{});
                const elems: [2]TypeIndex = switch (b.typ(over)) {
                    .map => |map| .{ map.key, map.elem },
                    else => .{ .int, .int32 },
                };
                const parts = switch (b.file.typ(in.type).*) {
                    .tuple => |parts| parts,
                    else => &.{},
                };
                const ok = parts.len == 3 and parts[0] == .bool and
                    (parts[1] == .none or parts[1] == elems[0]) and (parts[2] == .none or parts[2] == elems[1]);
                if (!ok) return b.fail("the result is not the right tuple", .{});
            },
            .recv => |c| try b.result(in, try use.chan(c, .send)),
            .recvok => |c| try b.resultTuple(in, &.{ try use.chan(c, .send), .bool }),
            .send => |send| try use.is(send.value, try use.chan(send.chan, .receive)),
            .select, .trysel => |cases| {
                var parts: std.ArrayList(TypeIndex) = .empty;
                try parts.appendSlice(b.arena, &.{ .int, .bool });
                for (cases) |case| switch (case) {
                    .recv => |c| try parts.append(b.arena, try use.chan(c, .send)),
                    .send => |send| try use.is(send.value, try use.chan(send.chan, .receive)),
                };
                try b.resultTuple(in, parts.items);
            },
            .call => |call| switch (call.callee) {
                .builtin => |builtin| try b.checkBuiltin(use, in, builtin, call.args, .call),
                else => {
                    const results = (try b.checkCallee(use, call)).results;
                    switch (results.len) {
                        0 => try b.result(in, .none),
                        1 => try b.result(in, results[0]),
                        else => try b.resultTuple(in, results),
                    }
                },
            },
            .go, .@"defer" => {
                const call = if (in.op == .go) in.op.go else in.op.@"defer".call;
                switch (call.callee) {
                    .builtin => |builtin| try b.checkBuiltin(use, in, builtin, call.args, .later),
                    else => _ = try b.checkCallee(use, call),
                }
                if (in.op != .@"defer" or in.op.@"defer".stack == .none) return;
                const t = try use.typ(in.op.@"defer".stack);
                try b.need(b.file.typ(t).* == .defer_stack, "type {d} is not a defer stack", .{t});
            },
            .rundefers, .jump => {},
            .@"if" => |branch| {
                const t = try use.typ(branch.cond);
                try b.need(b.file.underlying(t) == .bool, "type {d} is not a boolean", .{t});
            },
            .@"return" => |results| {
                for (results, b.file.typ(b.f.type).func.results) |o, t| try use.is(o, t);
            },
            .panic => |x| try b.anyInterface(use, x),
        }
    }

    /// The type of an operand that may be wrong.
    fn valueType(b: *Body, o: Operand) ?TypeIndex {
        if (o == .none) return null;
        return switch (o.kind()) {
            .local => if (o.index() < b.values.len) b.values[o.index()].type else null,
            .constant => b.file.constants[o.index()].type,
            else => null,
        };
    }

    fn anyInterface(b: *Body, use: Use, o: Operand) Error!void {
        const t = b.typ(try use.typ(o));
        try b.need(t == .interface and t.interface.len == 0, "a panic needs an interface without methods", .{});
    }

    fn converts(b: *Body, from: TypeIndex, to: TypeIndex) bool {
        const x = b.file.underlying(from);
        const y = b.file.underlying(to);
        if (x.isNumber() and y.isNumber()) return x.isComplex() == y.isComplex();
        if (y == .string) return x.isInteger() or b.isText(from);
        if (x == .string) return b.isText(to);
        if (y == .unsafe_pointer) return x == .uintptr or b.typ(from) == .pointer;
        if (x == .unsafe_pointer) return y == .uintptr or b.typ(to) == .pointer;
        return false;
    }

    /// Whether it is a slice of bytes or runes.
    fn isText(b: *Body, t: TypeIndex) bool {
        return switch (b.typ(t)) {
            .slice => |elem| b.file.underlying(elem) == .uint8 or b.file.underlying(elem) == .int32,
            else => false,
        };
    }

    /// Checks the callee and the arguments, unless it is a builtin.
    fn checkCallee(b: *Body, use: Use, call: Op.Call) Error!gsir.Type.Func {
        const t = switch (call.callee) {
            .value => |f| try use.typ(f),
            .invoke => |invoke| blk: {
                const t = try use.typ(invoke.value);
                const methods = switch (b.typ(t)) {
                    .interface => |methods| methods,
                    else => return b.fail("type {d} is not an interface", .{t}),
                };
                if (invoke.method >= methods.len) return b.fail("there is no method {d}", .{invoke.method});
                break :blk methods[invoke.method].type;
            },
            .builtin => unreachable,
        };
        const func = switch (b.typ(t)) {
            .func => |func| func,
            else => return b.fail("type {d} is not a function", .{t}),
        };
        if (call.args.len != func.params.len) {
            return b.fail("{d} arguments for {d} parameters", .{ call.args.len, func.params.len });
        }
        for (call.args, func.params) |arg, param| try use.is(arg, param);
        return func;
    }

    fn checkBuiltin(
        b: *Body,
        use: Use,
        in: *const gsir.Instruction,
        which: gsir.Builtin,
        args: []const Operand,
        when: enum { call, later },
    ) Error!void {
        const min: usize, const max: usize = switch (which) {
            .deferstack, .recover => .{ 0, 0 },
            .cap, .clear, .close, .imag, .len, .panic, .real, .slicedata, .stringdata => .{ 1, 1 },
            .append, .complex, .copy, .delete, .add, .slicefrom, .stringfrom => .{ 2, 2 },
            .wrapnilchk => .{ 3, 3 },
            .max, .min => .{ 1, std.math.maxInt(usize) },
            .print, .println => .{ 0, std.math.maxInt(usize) },
        };
        if (args.len < min or args.len > max) return b.fail("wrong number of arguments for {t}", .{which});
        if (when == .later) switch (which) {
            .wrapnilchk, .deferstack => return b.fail("{t} can only be called", .{which}),
            else => {},
        } else if (which == .panic) return b.fail("panic is a terminator here", .{});

        const x = if (args.len > 0) try use.typ(args[0]) else .none;
        const t = if (args.len > 0) b.typ(x) else .predeclared;
        const kind = if (args.len > 0) b.file.underlying(x) else .none;
        var valid = true;
        // Wrong for some builtins, which return below.
        var gives: TypeIndex = .none;
        switch (which) {
            .append => {
                valid = t == .slice and try b.sameElements(use, t, args[1]);
                gives = x;
            },
            .copy => {
                valid = t == .slice and try b.sameElements(use, t, args[1]);
                gives = .int;
            },
            .cap => {
                valid = t == .slice or t == .chan;
                gives = .int;
            },
            .len => {
                valid = t == .slice or t == .chan or t == .map or kind == .string;
                gives = .int;
            },
            .clear => valid = t == .slice or t == .map,
            .close => valid = t == .chan and t.chan.dir != .receive,
            .delete => {
                valid = t == .map;
                if (valid) try use.is(args[1], t.map.key);
            },
            .complex => {
                try use.is(args[1], x);
                valid = kind.isFloat();
                return b.part(in, when, valid, which, kind == .float32, .complex64, .complex128);
            },
            .real, .imag => {
                valid = kind.isComplex();
                return b.part(in, when, valid, which, kind == .complex64, .float32, .float64);
            },
            .max, .min => {
                for (args[1..]) |arg| try use.is(arg, x);
                valid = kind.isInteger() or kind.isFloat() or kind == .string;
                gives = x;
            },
            .panic => try b.anyInterface(use, args[0]),
            .print, .println => for (args) |arg| try b.v.value(try use.typ(arg)),
            .recover => {
                if (when == .later) return;
                const any = b.typ(in.type);
                return b.need(any == .interface and any.interface.len == 0, "the result is not the empty interface", .{});
            },
            .add => {
                valid = kind == .unsafe_pointer;
                try use.integer(args[1]);
                gives = x;
            },
            .slicefrom => {
                try use.integer(args[1]);
                valid = t == .pointer;
                if (valid and when == .call) {
                    const to = b.typ(in.type);
                    valid = to == .slice and to.slice == t.pointer;
                    gives = in.type;
                }
            },
            .slicedata => {
                valid = t == .slice;
                if (valid and when == .call) return b.resultPointer(in, t.slice);
            },
            .stringfrom => {
                try use.integer(args[1]);
                valid = t == .pointer and b.file.underlying(t.pointer) == .uint8;
                gives = .string;
            },
            .stringdata => {
                valid = kind == .string;
                if (valid and when == .call) return b.resultPointer(in, .uint8);
            },
            .wrapnilchk => {
                valid = t == .pointer;
                try use.is(args[1], .string);
                try use.is(args[2], .string);
                gives = x;
            },
            .deferstack => return b.need(b.file.typ(in.type).* == .defer_stack, "the result is not a defer stack", .{}),
        }
        if (!valid) return b.fail("wrong arguments for {t}", .{which});
        if (when == .call) try b.result(in, gives);
    }

    /// For the builtins that join or split a complex number.
    fn part(
        b: *Body,
        in: *const gsir.Instruction,
        when: anytype,
        valid: bool,
        which: gsir.Builtin,
        single: bool,
        small: TypeIndex,
        large: TypeIndex,
    ) Error!void {
        if (!valid) return b.fail("wrong arguments for {t}", .{which});
        const expected = if (single) small else large;
        if (when == .call and b.file.underlying(in.type) != expected) {
            return b.fail("the result has type {d} instead of {d}", .{ in.type, expected });
        }
    }

    /// Whether the elements of `o` can go into the slice.
    fn sameElements(b: *Body, use: Use, slice: gsir.Type, o: Operand) Error!bool {
        const t = try use.typ(o);
        return switch (b.typ(t)) {
            .slice => |elem| elem == slice.slice,
            else => b.file.underlying(t) == .string and b.file.underlying(slice.slice) == .uint8,
        };
    }
};
