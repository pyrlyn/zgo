//! The types of closure objects: a struct with the address of the code, and
//! the captured values behind it. A record of a call that a `defer` or a `go`
//! makes later is one too. The first value that one of a `defer` captures is the
//! next record.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const Allocator = std.mem.Allocator;
const Field = gsir.Type.Field;
const Instruction = gsir.Instruction;
const TypeIndex = gsir.TypeIndex;

pub const Closures = struct {
    /// The file with the types of the closures behind its own.
    file: *const gsir.File,
    /// By the number of the function. `none` if it captures nothing.
    types: []const TypeIndex,
    /// By the `defer` or `go` whose calls need records.
    records: std.AutoHashMapUnmanaged(*const Instruction, TypeIndex),

    pub fn init(arena: Allocator, file: *const gsir.File) Allocator.Error!Closures {
        const types = try arena.alloc(TypeIndex, file.functions.len);
        @memset(types, .none);
        var result: Closures = .{ .file = file, .types = types, .records = .empty };

        var objects: std.ArrayList(Object) = .empty;
        var captures: usize = 0;
        for (file.functions, types) |*f, *t| {
            if (f.free.len > 0) {
                const free = try arena.alloc(TypeIndex, f.free.len);
                for (free, f.free) |*captured, variable| captured.* = variable.type;
                try objects.append(arena, .{ .captures = free, .type = t });
            }
            for (try findRecords(arena, f)) |in| {
                const locals = try f.localTypes(arena, file);
                const operands = try capturesOf(arena, in);
                const has_next = in.op == .@"defer";
                const captured = try arena.alloc(TypeIndex, @intFromBool(has_next) + operands.len);
                if (has_next) captured[0] = .unsafe_pointer;
                for (captured[captured.len - operands.len ..], operands) |*of, operand| of.* = locals[operand.index()];
                try objects.append(arena, .{ .captures = captured, .record = in });
            }
        }
        if (objects.items.len == 0) return result;
        for (objects.items) |object| captures = @max(captures, object.captures.len);

        // `gc` has the same names. They are not in a package, so a type of the
        // program can be equal, and then its descriptor is too.
        const names = try arena.alloc([]const u8, 1 + captures);
        names[0] = "F";
        for (names[1..], 0..) |*name, i| name.* = try std.fmt.allocPrint(arena, "X{d}", .{i});

        var all: std.ArrayList(gsir.Type) = .empty;
        try all.appendSlice(arena, file.types);
        var known: std.HashMapUnmanaged([]const Field, TypeIndex, Context, std.hash_map.default_max_load_percentage) = .empty;
        // The names in the file, which has each of them once.
        const strings = try arena.alloc(gsir.String, names.len);
        var more: std.ArrayList([]const u8) = .empty;
        try more.appendSlice(arena, file.strings);
        var by_text: std.StringHashMapUnmanaged(gsir.String) = .empty;
        for (file.strings, 0..) |text, i| try by_text.put(arena, text, @fromBackingInt(@intCast(i)));
        for (names, strings) |name, *string| string.* = by_text.get(name) orelse new: {
            try more.append(arena, name);
            break :new @fromBackingInt(@intCast(more.items.len - 1));
        };
        for (file.types, 0..) |t, i| {
            if (t == .@"struct") try known.put(arena, t.@"struct", @fromBackingInt(@intCast(i)));
        }

        for (objects.items) |object| {
            const fields = try arena.alloc(Field, 1 + object.captures.len);
            for (fields, strings[0..fields.len], 0..) |*field, name, i| field.* = .{
                .name = name,
                .package = .none,
                .type = if (i == 0) .uintptr else object.captures[i - 1],
                .embedded = false,
                .tag = .empty,
            };
            const entry = try known.getOrPut(arena, fields);
            if (!entry.found_existing) {
                entry.value_ptr.* = @fromBackingInt(@intCast(all.items.len));
                try all.append(arena, .{ .@"struct" = fields });
            }
            if (object.type) |t| t.* = entry.value_ptr.*;
            if (object.record) |in| try result.records.put(arena, in, entry.value_ptr.*);
        }
        const extended = try arena.create(gsir.File);
        extended.* = file.*;
        extended.types = all.items;
        extended.strings = more.items;
        result.file = extended;
        return result;
    }

    const Object = struct {
        captures: []const TypeIndex,
        type: ?*TypeIndex = null,
        record: ?*const Instruction = null,
    };

    /// What a `defer` or a `go` calls.
    pub fn callOf(in: *const Instruction) gsir.Op.Call {
        return switch (in.op) {
            .@"defer" => |d| d.call,
            .go => |call| call,
            else => unreachable,
        };
    }

    /// The local operands of such a call. Those of other kinds are the
    /// same everywhere.
    pub fn capturesOf(arena: Allocator, in: *const Instruction) Allocator.Error![]const gsir.Operand {
        var operands: std.ArrayList(gsir.Operand) = .empty;
        try gsir.Op.uses(.{ .call = callOf(in) }, arena, &operands);
        var count: usize = 0;
        for (operands.items) |operand| {
            if (operand.kind() != .local) continue;
            operands.items[count] = operand;
            count += 1;
        }
        return operands.items[0..count];
    }

    /// Whether the function has a list of records.
    pub fn hasRecords(closures: *const Closures, f: *const gsir.Function) bool {
        for (f.blocks) |block| for (block) |*in| switch (in.op) {
            .@"defer" => |d| if (d.stack == .none and closures.records.contains(in)) return true,
            .call => |call| if (call.callee == .builtin and call.callee.builtin == .deferstack) return true,
            else => {},
        };
        return false;
    }

    /// Each `defer` whose number of calls is not known, and all others of a
    /// function that has one, as there is one order for the calls. Also those
    /// that put a call on the list of another function, and each `go`.
    fn findRecords(arena: Allocator, f: *const gsir.Function) Allocator.Error![]const *const Instruction {
        var all: std.ArrayList(*const Instruction) = .empty;
        var others: std.ArrayList(*const Instruction) = .empty;
        var has_list = false;
        for (f.blocks, 0..) |block, i| for (block) |*in| switch (in.op) {
            .@"defer" => |d| if (d.stack != .none) try all.append(arena, in) else {
                try others.append(arena, in);
                has_list = has_list or try isInCycle(arena, f, @intCast(i));
            },
            .go => try all.append(arena, in),
            .call => |call| has_list = has_list or (call.callee == .builtin and call.callee.builtin == .deferstack),
            else => {},
        };
        if (has_list) try all.appendSlice(arena, others.items);
        return all.items;
    }

    /// Not every cycle is a loop with one entry.
    fn isInCycle(arena: Allocator, f: *const gsir.Function, block: u32) Allocator.Error!bool {
        const successors = try f.successors(arena);
        var visited: std.DynamicBitSetUnmanaged = try .initEmpty(arena, f.blocks.len);
        var stack: std.ArrayList(u32) = .empty;
        try stack.append(arena, block);
        while (stack.pop()) |i| for (successors[i]) |next| {
            if (next == block) return true;
            if (visited.isSet(next)) continue;
            visited.set(next);
            try stack.append(arena, next);
        };
        return false;
    }

    const Context = struct {
        pub fn hash(_: Context, fields: []const Field) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHashStrat(&hasher, fields, .Deep);
            return hasher.final();
        }
        pub fn eql(_: Context, a: []const Field, b: []const Field) bool {
            if (a.len != b.len) return false;
            return for (a, b) |x, y| {
                if (!std.meta.eql(x, y)) break false;
            } else true;
        }
    };
};
