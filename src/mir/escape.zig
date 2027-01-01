//! Which objects nothing refers to any more when the function that makes them ends, so
//! that they can be in its frame. docs/mir.md#Objects in the frame describes it.

const std = @import("std");
const mir = @import("mir.zig");
const ownership = @import("ownership.zig");
const graphs = @import("../graph.zig");
const Graph = graphs.Graph;
const Allocator = std.mem.Allocator;
const Module = mir.Module;
const Function = mir.Function;
const Value = mir.Value;
const Op = mir.Op;

/// Larger objects stay on the heap. Stacks of goroutines do not grow.
pub const max_object = 1024;
/// All objects of a function together.
pub const max_frame = 4096;

/// What a function does with an argument and with the memory that one can reach from it.
pub const Flow = packed struct(u8) {
    /// The address can be somewhere else after the call.
    leaks: bool = false,
    /// What one can reach from there can be.
    leaks_contents: bool = false,
    /// The address can be in a result.
    returns: bool = false,
    returns_contents: bool = false,
    /// References from elsewhere are stored there or behind it. Those of another argument
    /// leak.
    writes: bool = false,
    /// What one can reach from there is also stored there.
    links: bool = false,
    /// The same, but stored in something that one can reach from there.
    links_contents: bool = false,
    /// The address itself is one of what these two store.
    links_itself: bool = false,

    const unknown: Flow = .{ .leaks = true };

    fn with(a: Flow, b: Flow) Flow {
        return @fromBackingInt(@as(u8, @backingInt(a)) | @as(u8, @backingInt(b)));
    }
};

/// What is known about the arguments of functions, by name. Functions come after those
/// that they call, or are in the same module.
pub const Program = struct {
    /// Has everything of it.
    arena: Allocator,
    functions: std.StringHashMapUnmanaged([]const Flow) = .empty,
};

/// Why an object is on the heap.
pub const Reason = union(enum) {
    returned,
    stored,
    /// The name of the function.
    passed: []const u8,
    /// To a function that is only known when the program runs.
    passed_somewhere,
    /// To an integer.
    converted,
    /// A later round of a loop can use it.
    kept_in_loop,
    /// The loop has several entries.
    in_cycle,
    too_large,
    frame_full,
    no_constant_size,

    pub fn format(reason: Reason, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (reason) {
            .returned => try w.writeAll("returned"),
            .stored => try w.writeAll("stored in memory that stays"),
            .passed => |name| try w.print("passed to {s}", .{name}),
            .passed_somewhere => try w.writeAll("passed to a function that is not known"),
            .converted => try w.writeAll("converted to an integer"),
            .kept_in_loop => try w.writeAll("used by later rounds of the loop"),
            .in_cycle => try w.writeAll("in a loop with several entries"),
            .too_large => try w.print("larger than {d} bytes", .{max_object}),
            .frame_full => try w.print("more than {d} bytes in the frame", .{max_frame}),
            .no_constant_size => try w.writeAll("the size is not constant"),
        }
    }
};

pub const Leak = struct { reason: Reason, pos: mir.Position = .{} };

/// Where the program makes an object, and why it is on the heap if it is.
pub const Decision = struct {
    pos: mir.Position,
    /// The symbol of the type's descriptor, or what a function of the runtime makes.
    what: []const u8,
    leak: ?Leak,
};

/// Puts objects of the module in the frames of its functions, before the counts are
/// placed. It adds what it finds out about the functions to the program. The decisions
/// are in the module's arena.
pub fn run(gpa: Allocator, program: *Program, m: *Module, decisions: ?*std.ArrayList(Decision)) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const all = m.functions.items;

    const flows = try arena.alloc(?[]Flow, all.len);
    const callers = try arena.alloc(std.ArrayList(u32), all.len);
    @memset(callers, .empty);
    for (all, flows, 0..) |f, *own, i| {
        own.* = if (f.blocks.items.len > 0) try arena.alloc(Flow, f.signature.params.len) else null;
        if (own.*) |own_flows| @memset(own_flows, .{});
        for (f.blocks.items) |block| for (block.instructions.items) |in| {
            const callee = switch (in.op) {
                .call => |o| o.function,
                .invoke => |o| o.function,
                .function => |o| o.function,
                else => continue,
            };
            const list = &callers[@backingInt(callee)];
            if (list.getLastOrNull() != @as(u32, @intCast(i))) try list.append(arena, @intCast(i));
        };
    }

    // Nothing leaks until something speaks for it, so that functions can call
    // themselves.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var waiting: std.ArrayList(u32) = .empty;
    const is_waiting = try arena.alloc(bool, all.len);
    for (flows, is_waiting, 0..) |own, *is, i| {
        is.* = own != null;
        if (is.*) try waiting.append(arena, @intCast(i));
    }
    while (waiting.pop()) |i| {
        is_waiting[i] = false;
        _ = scratch.reset(.retain_capacity);
        var analysis: Analysis = try .init(scratch.allocator(), program, m, flows, &all[i]);
        try analysis.solve();
        if (!analysis.summarize(flows[i].?)) continue;
        for (callers[i].items) |caller| if (!is_waiting[caller]) {
            is_waiting[caller] = true;
            try waiting.append(arena, caller);
        };
    }

    for (all, flows) |*f, own| {
        try program.functions.put(program.arena, try program.arena.dupe(u8, f.name), try program.arena.dupe(Flow, own orelse continue));
        _ = scratch.reset(.retain_capacity);
        try place(scratch.allocator(), program, m, flows, f, decisions);
    }
}

/// Changes where the function makes its objects.
fn place(arena: Allocator, program: *const Program, m: *Module, flows: []const ?[]Flow, f: *Function, decisions: ?*std.ArrayList(Decision)) Allocator.Error!void {
    if (decisions == null and !makesObjects(f)) return;
    var analysis: Analysis = try .init(arena, program, m, flows, f);
    try analysis.solve();

    const held = try analysis.findHeld();
    // Those of the frame that other objects or variables refer to.
    var frame: std.ArrayList(struct { value: Value, type: mir.Type }) = .empty;
    var size: u64 = 0;
    for (analysis.graph.order) |b| {
        const old = f.blocks.items[b].instructions.items;
        var new: std.ArrayList(mir.Instruction) = .empty;
        for (old) |in| {
            if (in.op != .alloc) {
                if (decisions) |list| if (madeByRuntime(m, in.op)) |what| {
                    try list.append(m.arena, .{ .pos = in.pos, .what = what, .leak = .{ .reason = .no_constant_size } });
                };
                try new.append(m.arena, in);
                continue;
            }
            const object = in.results[0];
            var leak = analysis.leaks[ownOf(object)];
            const bytes = m.layoutOf(in.op.alloc.type).size;
            if (leak == null) {
                const count = analysis.definitions[@backingInt(in.op.alloc.count)];
                if (count == null or count.?.* != .int or count.?.int.value != 1) {
                    leak = .{ .reason = .no_constant_size };
                } else if (bytes > max_object) {
                    leak = .{ .reason = .too_large };
                } else if (size + bytes > max_frame) {
                    leak = .{ .reason = .frame_full };
                } else size += bytes;
            }
            if (decisions) |list| try list.append(m.arena, .{ .pos = in.pos, .what = in.op.alloc.descriptor.name, .leak = leak });
            var changed = in;
            if (leak == null) {
                if (held.isSet(@backingInt(object))) {
                    f.values.items[@backingInt(object)].kind = .unmanaged;
                    try frame.append(arena, .{ .value = object, .type = in.op.alloc.type });
                    // The next round of a loop makes it again.
                    if (analysis.loops.of[b] != null) try clear(m, f, &new, object, in.op.alloc.type, true, in.pos);
                    continue;
                }
                changed.op = .{ .local = .{ .type = in.op.alloc.type } };
            }
            try new.append(m.arena, changed);
        }
        f.blocks.items[b].instructions = new;
    }
    if (frame.items.len == 0) return;
    try analysis.findUncounted(f);
    var start: std.ArrayList(mir.Instruction) = .empty;
    for (frame.items) |object| {
        try start.append(m.arena, .{ .op = .{ .stack = .{ .type = object.type } }, .results = try m.arena.dupe(Value, &.{object.value}), .pos = f.pos });
        try clear(m, f, &start, object.value, object.type, false, f.pos);
    }
    try f.blocks.items[0].instructions.insertSlice(m.arena, 0, start.items);
    for (f.blocks.items) |*block| {
        if (block.terminator().op != .ret and block.terminator().op != .@"resume") continue;
        const last = block.instructions.pop().?;
        for (frame.items) |object| {
            if (m.hasReferences(object.type)) try clear(m, f, &block.instructions, object.value, object.type, true, last.pos);
        }
        try block.instructions.append(m.arena, last);
    }
}

fn makesObjects(f: *const Function) bool {
    for (f.blocks.items) |block| for (block.instructions.items) |in| {
        if (in.op == .alloc) return true;
    };
    return false;
}

/// Stores zero in the object, and releases what it had, if it had something.
fn clear(m: *Module, f: *Function, list: *std.ArrayList(mir.Instruction), object: Value, t: mir.Type, had_something: bool, pos: mir.Position) Allocator.Error!void {
    const has_references = m.hasReferences(t);
    const zero: Value = @fromBackingInt(@intCast(f.values.items.len));
    try f.values.append(m.arena, .{ .type = t, .kind = if (has_references) .unmanaged else .none });
    try list.append(m.arena, .{ .op = .zero, .results = try m.arena.dupe(Value, &.{zero}), .pos = pos });
    try list.append(m.arena, .{
        .op = if (has_references and had_something) .{ .ref_store = .{ .value = zero, .address = object } } else .{ .store = .{ .value = zero, .address = object } },
        .pos = pos,
    });
}

/// What the call makes on the heap. The growth of a slice is none, as in stock Go.
fn madeByRuntime(m: *const Module, op: Op) ?[]const u8 {
    const function = switch (op) {
        .call => |o| o.function,
        .invoke => |o| o.function,
        else => return null,
    };
    const made: std.StaticStringMap([]const u8) = .initComptime(.{
        .{ "zgo_make_slice", "make" },
        .{ "zgo_concat", "string" },
        .{ "zgo_bytes_to_string", "string" },
        .{ "zgo_runes_to_string", "string" },
        .{ "zgo_rune_to_string", "string" },
        .{ "zgo_string_to_bytes", "[]uint8" },
        .{ "zgo_string_to_runes", "[]int32" },
    });
    return made.get(m.functionAt(function).name);
}

/// The functions of the runtime. None of them keeps an address.
const Runtime = enum { nothing, grow, move, concat };
const runtime: std.StaticStringMap(Runtime) = .initComptime(.{
    .{ "zgo_grow", .grow },
    .{ "zgo_copy", .move },
    .{ "zgo_move", .move },
    // The only part that is not empty.
    .{ "zgo_concat", .concat },
    .{ "zgo_panic_text", .nothing },
    .{ "zgo_recovered", .nothing },
    .{ "zgo_clear", .nothing },
    .{ "memcmp", .nothing },
    .{ "zgo_equal", .nothing },
    .{ "zgo_compare_strings", .nothing },
    .{ "zgo_index_byte", .nothing },
    .{ "zgo_decode_rune", .nothing },
    .{ "zgo_string_to_bytes", .nothing },
    .{ "zgo_bytes_to_string", .nothing },
    .{ "zgo_count_runes", .nothing },
    .{ "zgo_string_to_runes", .nothing },
    .{ "zgo_runes_to_string", .nothing },
    .{ "zgo_print", .nothing },
    .{ "zgo_map_find", .nothing },
    .{ "zgo_map_delete", .nothing },
    .{ "zgo_map_len", .nothing },
    .{ "zgo_map_clear", .nothing },
    .{ "zgo_map_range", .nothing },
    .{ "zgo_map_next", .nothing },
});

/// Where an address can lead to: an object or memory in the stack that the function makes,
/// what an argument refers to, or everything behind that.
const Location = u32;
/// Everything else, which is there after the function ends.
const outside: Location = std.math.maxInt(u32);
const Locations = []const Location;

fn ownOf(value: Value) Location {
    return 2 * @backingInt(value);
}

/// What one can reach from an argument.
fn behind(param: Value) Location {
    return 2 * @backingInt(param) + 1;
}

fn valueOf(location: Location) Value {
    return @fromBackingInt(location / 2);
}

const Analysis = struct {
    arena: Allocator,
    program: *const Program,
    m: *const Module,
    flows: []const ?[]Flow,
    f: *const Function,
    graph: Graph,
    loops: graphs.Loops,
    definitions: []const ?*const Op,
    /// The block of each value.
    places: []const u32,
    /// By value: what its references can lead to.
    points: []Locations,
    /// By value, for the results of `alloc` and `stack`: what the references in that memory
    /// can lead to.
    contents: []Locations,
    /// By location.
    leaks: []?Leak,
    /// By parameter, without what `leaks` says.
    found: []Flow,
    /// The memory of variables that only debuggers read.
    described: std.DynamicBitSetUnmanaged,
    /// Each location, for lists with only that.
    all: []const Location,
    changed: bool = false,
    pos: mir.Position = .{},

    fn init(arena: Allocator, program: *const Program, m: *const Module, flows: []const ?[]Flow, f: *const Function) Allocator.Error!Analysis {
        const count = f.values.items.len;
        const graph: Graph = try .init(arena, try f.successors(arena));
        var a: Analysis = .{
            .arena = arena,
            .program = program,
            .m = m,
            .flows = flows,
            .f = f,
            .graph = graph,
            .loops = try .init(arena, graph),
            .definitions = try ownership.definitionsOf(arena, f),
            .places = try mir.borrow.placesOf(arena, f),
            .points = try arena.alloc(Locations, count),
            .contents = try arena.alloc(Locations, count),
            .leaks = try arena.alloc(?Leak, 2 * count),
            .found = try arena.alloc(Flow, count),
            .described = try .initEmpty(arena, count),
            .all = undefined,
        };
        const all = try arena.alloc(Location, 2 * count);
        for (all, 0..) |*location, i| location.* = @intCast(i);
        a.all = all;
        @memset(a.points, &.{});
        @memset(a.contents, &.{});
        @memset(a.leaks, null);
        @memset(a.found, .{});
        for (f.blocks.items[0].params) |param| {
            if (a.hasReferences(param)) a.points[@backingInt(param)] = a.one(ownOf(param));
        }
        for (f.variables.items) |variable| a.described.set(@backingInt(variable.memory));
        if (a.hasOtherCycles()) for (f.blocks.items) |block| for (block.instructions.items) |in| {
            if (in.op == .alloc) a.leaks[ownOf(in.results[0])] = .{ .reason = .in_cycle };
        };
        return a;
    }

    /// Whether there is a cycle that `Loops` does not know.
    fn hasOtherCycles(a: *const Analysis) bool {
        for (a.graph.order) |to| for (a.graph.predecessors[to]) |from| {
            if (a.graph.position[from] == Graph.unreached) continue;
            if (a.graph.position[to] <= a.graph.position[from] and !a.graph.dominates(to, from)) return true;
        };
        return false;
    }

    fn solve(a: *Analysis) Allocator.Error!void {
        a.changed = true;
        while (a.changed) {
            a.changed = false;
            for (a.graph.order) |b| for (a.f.blocks.items[b].instructions.items) |*in| {
                a.pos = in.pos;
                try a.visit(in);
            };
        }
    }

    /// Adds what was found out to `flows`, and returns whether that is something new.
    fn summarize(a: *const Analysis, flows: []Flow) bool {
        var is_new = false;
        for (flows, a.f.blocks.items[0].params) |*flow, param| {
            // What was found before stays, so that this ends.
            const new = flow.with(a.found[@backingInt(param)]).with(.{
                .leaks = a.leaks[ownOf(param)] != null,
                .leaks_contents = a.leaks[behind(param)] != null,
            });
            if (new == flow.*) continue;
            flow.* = new;
            is_new = true;
        }
        return is_new;
    }

    fn visit(a: *Analysis, in: *const mir.Instruction) Allocator.Error!void {
        switch (in.op) {
            .alloc, .stack => try a.add(in.results[0], a.one(ownOf(in.results[0]))),
            .address, .bytes, .inttoptr => try a.add(in.results[0], &.{outside}),
            .ptrtoint => |o| try a.leak(a.pointsOf(o.a), .converted),
            inline .load, .take => |o| {
                if (!a.hasReferences(in.results[0])) return;
                for (a.addresses(o.address)) |location| try a.add(in.results[0], a.contentsOf(location));
            },
            .store => |o| {
                if (a.described.isSet(@backingInt(o.address))) return;
                const definition = a.definitions[@backingInt(o.value)];
                if (definition != null and definition.?.* == .function) return a.addCode(o.address, definition.?.function.function);
                try a.storeIn(o.address, a.pointsOf(o.value));
            },
            inline .ref_store, .put => |o| try a.storeIn(o.address, a.pointsOf(o.value)),
            .ref_swap => |o| {
                try a.storeIn(o.a, try a.contentsAt(o.b));
                try a.storeIn(o.b, try a.contentsAt(o.a));
            },
            .move => |o| try a.storeIn(o.to, try a.contentsAt(o.from)),
            .call => |o| try a.addTo(in.results, try a.call(o.function, o.args)),
            .call_indirect => |o| try a.addTo(in.results, try a.callAddress(o.callee, o.args)),
            .invoke => |o| try a.pass(o.to, try a.call(o.function, o.args)),
            .invoke_indirect => |o| try a.pass(o.to, try a.callAddress(o.callee, o.args)),
            .ret => |o| for (o.values) |value| for (a.pointsOf(value)) |location| {
                if (location == outside) continue;
                const origin = valueOf(location);
                if (!a.isParameter(origin)) {
                    try a.leak(a.one(location), .returned);
                    continue;
                }
                a.find(origin, if (location == ownOf(origin)) .{ .returns = true } else .{ .returns_contents = true });
            },
            else => {
                var uses: std.ArrayList(Value) = .empty;
                for (in.results) |result| if (a.hasReferences(result)) {
                    if (uses.items.len == 0) try in.op.uses(a.arena, &uses);
                    for (uses.items) |use| try a.add(result, a.pointsOf(use));
                };
            },
        }
        var edges: std.ArrayList(mir.Edge) = .empty;
        if (!in.op.isTerminator()) return;
        try in.op.edges(a.arena, &edges);
        for (edges.items) |edge| {
            const params = a.f.blocks.items[@backingInt(edge.block)].params;
            for (edge.args, params[params.len - edge.args.len ..]) |arg, param| try a.add(param, a.pointsOf(arg));
        }
    }

    /// The results of a call that are for the next block.
    fn pass(a: *Analysis, to: mir.Edge, locations: Locations) Allocator.Error!void {
        const params = a.f.blocks.items[@backingInt(to.block)].params;
        try a.addTo(params[0 .. params.len - to.args.len], locations);
    }

    fn addTo(a: *Analysis, values: []const Value, locations: Locations) Allocator.Error!void {
        for (values) |value| try a.add(value, locations);
    }

    /// The code of a closure. A call of an unknown function only looks at its arguments,
    /// so what the code does with the closure has to be known from here on.
    fn addCode(a: *Analysis, address: Value, function: mir.FunctionIndex) Allocator.Error!void {
        const name = a.m.functionAt(function).name;
        var flow = if (a.flowsOf(function)) |flows| (if (flows.len > 0) flows[0] else return) else Flow.unknown;
        flow.leaks = flow.leaks or flow.returns;
        flow.leaks_contents = flow.leaks_contents or flow.returns_contents;
        try a.apply(a.addresses(address), flow, .{ .passed = name });
    }

    /// Returns what the results can lead to.
    fn call(a: *Analysis, function: mir.FunctionIndex, args: []const Value) Allocator.Error!Locations {
        var results: Locations = &.{outside};
        const name = a.m.functionAt(function).name;
        const flows = a.flowsOf(function) orelse {
            // The values are no addresses.
            if (std.mem.startsWith(u8, name, mir.atomic_prefix)) return results;
            const what = runtime.get(name) orelse {
                for (args) |arg| try a.leak(a.pointsOf(arg), .{ .passed = name });
                return results;
            };
            switch (what) {
                .nothing => {},
                // They are in the new array, too.
                .grow => try a.leak(try a.contentsAt(args[1]), .stored),
                .move => try a.storeIn(args[1], try a.contentsAt(args[2])),
                .concat => results = try a.merge(results, try a.contentsAt(args[0])),
            }
            return results;
        };
        for (args, flows) |arg, flow| {
            const own = a.pointsOf(arg);
            if (own.len == 0) continue;
            try a.apply(own, flow, .{ .passed = name });
            if (flow.returns) results = try a.merge(results, own);
            if (flow.returns_contents) results = try a.merge(results, try a.reach(own));
        }
        return results;
    }

    fn callAddress(a: *Analysis, callee: Value, args: []const Value) Allocator.Error!Locations {
        // A closure has its code. `addCode` knows what that does.
        const code = a.definitions[@backingInt(callee)];
        const is_closure = args.len > 0 and code != null and code.?.* == .load and code.?.load.address == args[0];
        for (args[@intFromBool(is_closure)..]) |arg| try a.leak(a.pointsOf(arg), .passed_somewhere);
        return &.{outside};
    }

    /// A function gets the addresses, and does this with them.
    fn apply(a: *Analysis, own: Locations, flow: Flow, reason: Reason) Allocator.Error!void {
        if (flow.leaks) return a.leak(own, reason);
        if (!flow.leaks_contents and !flow.writes and !flow.links and !flow.links_contents) return;
        const others = try a.reach(own);
        if (flow.leaks_contents) try a.leak(others, reason);
        if (flow.writes) for ([_]Locations{ own, others }) |all| for (all) |location| {
            if (location != outside) try a.storeAt(location, &.{outside});
        };
        const values = if (flow.links_itself) try a.merge(own, others) else others;
        if (flow.links) for (own) |location| try a.storeAt(location, values);
        if (flow.links_contents) for (others) |location| try a.storeAt(location, values);
    }

    fn find(a: *Analysis, param: Value, flow: Flow) void {
        const found = &a.found[@backingInt(param)];
        const new = found.with(flow);
        if (new == found.*) return;
        found.* = new;
        a.changed = true;
    }

    fn flowsOf(a: *const Analysis, function: mir.FunctionIndex) ?[]const Flow {
        return a.flows[@backingInt(function)] orelse a.program.functions.get(a.m.functionAt(function).name);
    }

    fn storeIn(a: *Analysis, address: Value, values: Locations) Allocator.Error!void {
        for (a.addresses(address)) |location| try a.storeAt(location, values);
    }

    fn storeAt(a: *Analysis, location: Location, values: Locations) Allocator.Error!void {
        if (location == outside) return a.leak(values, .stored);
        const object = valueOf(location);
        const i = @backingInt(object);
        if (a.isParameter(object)) {
            for (values) |value| {
                if (value == outside or valueOf(value) != object) {
                    try a.leak(a.one(value), .stored);
                    a.find(object, .{ .writes = true });
                } else {
                    a.find(object, if (location == ownOf(object)) .{ .links = true } else .{ .links_contents = true });
                    if (value == ownOf(object)) a.find(object, .{ .links_itself = true });
                }
            }
            return;
        }
        // The next round must not find the object of this one.
        for (values) |value| if (a.loopOf(value)) |loop| {
            if (!a.loops.contains(loop, a.places[i])) try a.leak(a.one(value), .kept_in_loop);
        };
        const all = try a.merge(a.contents[i], values);
        if (all.len != a.contents[i].len) {
            a.contents[i] = all;
            a.changed = true;
        }
        if (a.leaks[location]) |known| try a.leakFor(values, known);
    }

    fn add(a: *Analysis, value: Value, locations: Locations) Allocator.Error!void {
        if (locations.len == 0 or !a.hasReferences(value)) return;
        const i = @backingInt(value);
        const all = try a.merge(a.points[i], locations);
        if (all.len == a.points[i].len) return;
        a.points[i] = all;
        a.changed = true;
        if (a.definitions[i] != null) return;
        // Every way from a block back to it goes through the header of a loop. So where an
        // object is made again, only the parameters of the headers around it can have its
        // address from before.
        for (locations) |location| {
            var around = a.loopOf(location);
            while (around) |loop| : (around = a.loops.all[loop].parent) {
                if (a.loops.all[loop].header == a.places[i]) try a.leak(a.one(location), .kept_in_loop);
            }
        }
    }

    /// The innermost loop in which the program makes the object, if it is one.
    fn loopOf(a: *const Analysis, location: Location) ?u32 {
        if (location == outside or a.isParameter(valueOf(location))) return null;
        return a.loops.of[a.places[location / 2]];
    }

    fn leak(a: *Analysis, locations: Locations, reason: Reason) Allocator.Error!void {
        return a.leakFor(locations, .{ .reason = reason, .pos = a.pos });
    }

    fn leakFor(a: *Analysis, locations: Locations, why: Leak) Allocator.Error!void {
        for (locations) |location| {
            if (location == outside or a.leaks[location] != null) continue;
            a.leaks[location] = why;
            a.changed = true;
            try a.leakFor(a.contentsOf(location), why);
            // Others can store something there from now on.
            if (!a.isParameter(valueOf(location))) {
                const contents = &a.contents[location / 2];
                contents.* = try a.merge(contents.*, &.{outside});
            }
        }
    }

    /// The objects, by value, that memory, a parameter of a block or the result of a call
    /// can lead to, or whose address an operation consumes. The values that `ownership`
    /// knows do not say how long these are in use.
    fn findHeld(a: *const Analysis) Allocator.Error!std.DynamicBitSetUnmanaged {
        var held: std.DynamicBitSetUnmanaged = try .initEmpty(a.arena, a.points.len);
        for (a.contents) |all| mark(&held, all);
        for (a.f.blocks.items) |block| {
            for (block.params) |param| mark(&held, a.pointsOf(param));
            for (block.instructions.items) |*in| {
                if (in.op == .call or in.op == .call_indirect) {
                    for (in.results) |result| mark(&held, a.pointsOf(result));
                }
                var uses: std.ArrayList(Value) = .empty;
                var edges: std.ArrayList(mir.Edge) = .empty;
                try in.op.uses(a.arena, &uses);
                try in.op.edges(a.arena, &edges);
                for (edges.items) |edge| uses.items.len -= edge.args.len;
                for (uses.items, try ownership.consumed(a.arena, a.m, a.f, in, uses.items)) |use, mode| {
                    if (mode) mark(&held, a.pointsOf(use));
                }
            }
        }
        return held;
    }

    /// What only leads to objects of the frame needs no count.
    fn findUncounted(a: *const Analysis, f: *Function) Allocator.Error!void {
        // Nothing is known about values from blocks that the program cannot reach.
        if (a.graph.order.len != f.blocks.items.len) return;
        for (a.points, a.definitions, 0..) |all, definition, i| {
            const kind = &f.values.items[i].kind;
            if (kind.* != .owned and kind.* != .borrowed) continue;
            // The object itself is one of them, or has its own count.
            if (definition) |op| if (op.* == .alloc or op.* == .local) continue;
            const is_uncounted = for (all) |location| {
                if (location == outside or location % 2 != 0) break false;
                if (f.values.items[location / 2].kind != .unmanaged) break false;
            } else true;
            if (is_uncounted) kind.* = .unmanaged;
        }
        for (f.blocks.items) |*block| {
            var count: usize = 0;
            for (block.instructions.items) |in| {
                if (in.op == .keep and f.typeOf(in.op.keep.a).kind == .unmanaged) continue;
                block.instructions.items[count] = in;
                count += 1;
            }
            block.instructions.shrinkRetainingCapacity(count);
        }
    }

    fn mark(held: *std.DynamicBitSetUnmanaged, all: Locations) void {
        for (all) |location| if (location != outside) held.set(location / 2);
    }

    fn pointsOf(a: *const Analysis, value: Value) Locations {
        return a.points[@backingInt(value)];
    }

    /// The same for an address. A `ptr` is one of other memory.
    fn addresses(a: *const Analysis, address: Value) Locations {
        return if (a.f.typeOf(address).type == .ptr) &.{outside} else a.pointsOf(address);
    }

    fn contentsAt(a: *Analysis, address: Value) Allocator.Error!Locations {
        var all: Locations = &.{};
        for (a.addresses(address)) |location| all = try a.merge(all, a.contentsOf(location));
        return all;
    }

    fn contentsOf(a: *const Analysis, location: Location) Locations {
        if (location == outside) return &.{outside};
        const value = valueOf(location);
        return if (a.isParameter(value)) a.one(behind(value)) else a.contents[@backingInt(value)];
    }

    /// Everything behind these, and also themselves if there is a way back.
    fn reach(a: *Analysis, locations: Locations) Allocator.Error!Locations {
        var all: Locations = &.{};
        var new = locations;
        while (new.len > 0) {
            var next: std.ArrayList(Location) = .empty;
            for (new) |location| for (a.contentsOf(location)) |other| {
                if (std.mem.findScalar(Location, all, other) != null) continue;
                all = try a.merge(all, a.one(other));
                try next.append(a.arena, other);
            };
            new = next.items;
        }
        return all;
    }

    fn one(a: *const Analysis, location: Location) Locations {
        return if (location == outside) &.{outside} else a.all[location..][0..1];
    }

    fn isParameter(a: *const Analysis, value: Value) bool {
        return a.definitions[@backingInt(value)] == null;
    }

    fn hasReferences(a: *const Analysis, value: Value) bool {
        return a.m.hasReferences(a.f.typeOf(value).type);
    }

    /// Both are in order, and the result too.
    fn merge(a: *Analysis, x: Locations, y: Locations) Allocator.Error!Locations {
        return ownership.merge(Location, a.arena, x, y);
    }
};
