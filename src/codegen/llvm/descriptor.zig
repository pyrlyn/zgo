//! Writes the descriptors of types, which `abi.Type` declares, as constants
//! of an LLVM module. docs/arc.md says what is in them.
//!
//! A descriptor is one symbol with everything that belongs to it, and a
//! program has one for each type.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const abi = @import("abi");
const gsir = @import("../../gsir/gsir.zig");
const Layouts = @import("../../lower/layout.zig").Layouts;
const names_of_types = @import("../../lower/symbol.zig");
const Descriptor = names_of_types.Descriptor;
const Itab = names_of_types.Itab;
const Symbols = names_of_types.Symbols;
const own_package = Symbols.own_package;
const llvm = @import("llvm.zig");
const TypeIndex = gsir.TypeIndex;

pub const Options = struct {
    /// Whether to write `abi.Type.reflection`.
    reflection: bool,
};

pub const Descriptors = struct {
    arena: Allocator,
    module: llvm.Module,
    problem: *gsir.Problem,
    options: Options,
    file: *const gsir.File,
    layouts: Layouts,
    symbols: Symbols,
    /// For each type.
    methods: []const []const gsir.MethodSet.Method,
    globals: std.AutoHashMapUnmanaged(Descriptor, *llvm.Value) = .empty,
    names: Names,
    /// The type of each method of `file.method_sets` without the receiver,
    /// by the type with it.
    method_types: std.AutoHashMapUnmanaged(TypeIndex, TypeIndex),
    /// What is in the module but has no contents yet.
    unfinished: std.ArrayList(Unfinished) = .empty,

    const Unfinished = struct { global: *llvm.Value, pieces: []const Piece };

    /// The file has to be verified. `arena` has to live as long as the result.
    pub fn init(
        arena: Allocator,
        module: llvm.Module,
        file: *const gsir.File,
        options: Options,
        problem: *gsir.Problem,
    ) gsir.Error!Descriptors {
        // The file can lack the types of methods without their receivers.
        const extended = try arena.create(gsir.File);
        extended.* = file.*;
        var types: std.ArrayList(gsir.Type) = .empty;
        try types.appendSlice(arena, file.types);
        const method_types = try methodTypes(arena, file, &types);
        extended.types = types.items;

        const methods = try arena.alloc([]const gsir.MethodSet.Method, types.items.len);
        @memset(methods, &.{});
        for (file.method_sets) |set| methods[@backingInt(set.type)] = set.methods;
        return .{
            .arena = arena,
            .module = module,
            .problem = problem,
            .options = options,
            .file = extended,
            .layouts = try .init(arena, extended, problem),
            .symbols = try .init(arena, extended),
            .methods = methods,
            .names = .{ .arena = arena, .file = extended },
            .method_types = method_types,
        };
    }

    fn methodTypes(arena: Allocator, file: *const gsir.File, types: *std.ArrayList(gsir.Type)) Allocator.Error!std.AutoHashMapUnmanaged(TypeIndex, TypeIndex) {
        const Func = gsir.Type.Func;
        var funcs: std.HashMapUnmanaged(Func, TypeIndex, struct {
            pub fn hash(_: @This(), func: Func) u64 {
                var hasher: std.hash.Wyhash = .init(func.params.len);
                std.hash.autoHashStrat(&hasher, func, .Deep);
                return hasher.final();
            }
            pub fn eql(_: @This(), a: Func, b: Func) bool {
                return a.variadic == b.variadic and std.mem.eql(TypeIndex, a.params, b.params) and
                    std.mem.eql(TypeIndex, a.results, b.results);
            }
        }, std.hash_map.default_max_load_percentage) = .empty;
        for (file.types, 0..) |t, i| {
            if (t == .func) try funcs.put(arena, t.func, @fromBackingInt(@intCast(i)));
        }
        var result: std.AutoHashMapUnmanaged(TypeIndex, TypeIndex) = .empty;
        for (file.method_sets) |set| for (set.methods) |method| {
            const with_receiver = file.functions[@backingInt(method.function)].type;
            var func = file.typ(with_receiver).func;
            func.params = func.params[1..];
            const entry = try funcs.getOrPut(arena, func);
            if (!entry.found_existing) {
                entry.value_ptr.* = @fromBackingInt(@intCast(types.items.len));
                try types.append(arena, .{ .func = func });
            }
            try result.put(arena, with_receiver, entry.value_ptr.*);
        };
        return result;
    }

    /// The address of a descriptor, for `finish` to fill. The type is not a
    /// tuple or another one that only local values have.
    pub fn get(d: *Descriptors, wanted: Descriptor) gsir.Error!*llvm.Value {
        if (d.globals.get(wanted)) |existing| return existing;
        const name = try d.symbols.descriptor(d.arena, wanted);
        const from = if (wanted.use == .map_group) null else d.symbols.owner(wanted.type);
        // Both uses can have one descriptor.
        const global = d.module.find(name) orelse if (from != null and from.? != own_package) d.module.external(name) else new: {
            var image: Image = .{ .arena = d.arena };
            if (wanted.use == .map_group) try d.writeMapGroup(&image, wanted.type) else try d.write(&image, wanted.type);
            const global = try d.define(name, try image.pieces());
            if (from == null) d.module.share(global, name);
            break :new global;
        };
        try d.globals.put(d.arena, wanted, global);
        return global;
    }

    /// Makes a constant for `finish` to fill.
    fn define(d: *Descriptors, name: [:0]const u8, pieces: []const Piece) Allocator.Error!*llvm.Value {
        const context = d.module.context;
        const piece_types = try d.arena.alloc(*llvm.Type, pieces.len);
        for (pieces, piece_types) |piece, *piece_type| {
            piece_type.* = switch (piece) {
                .bytes => |bytes| llvm.arrayType(context.intType(8), bytes.len),
                .address => context.pointerType(),
            };
        }
        const global = d.module.addConstant(name, context.packedType(piece_types), abi.word);
        try d.unfinished.append(d.arena, .{ .global = global, .pieces = pieces });
        return global;
    }

    /// Makes the `abi.Itab` of a type for an interface with methods. Each
    /// module that uses it has it.
    pub fn addItab(d: *Descriptors, itab: Itab) gsir.Error!void {
        const methods = d.file.typ(d.file.underlying(itab.interface)).interface;
        var image: Image = .{ .arena = d.arena };
        try image.set(abi.Itab, try image.add(abi.Itab, 1), .{
            .interface = Address{ .type = itab.interface },
            .type = Address{ .type = itab.type },
        });
        for (methods) |method| {
            const at = try image.add(*const anyopaque, 1);
            try image.setAddress(at, .{ .function = try d.functionOf(itab.type, method) });
        }
        const name = try d.symbols.itab(d.arena, itab);
        d.module.share(try d.define(name, try image.pieces()), name);
    }

    /// The function that an interface calls for a method of the type `t`.
    fn functionOf(d: *Descriptors, t: TypeIndex, method: gsir.Type.Method) gsir.Error![:0]const u8 {
        const own = d.methods[@backingInt(t)];
        const from = d.symbols.owner(t);
        if (from == null or from.? == own_package) {
            // The interface has all methods, or the file is not from the
            // frontend.
            for (own) |candidate| {
                if (candidate.name == method.name and candidate.package == method.package) break;
            } else {
                d.problem.* = .{ .text = try std.fmt.allocPrint(d.arena, "type {d}: the method {s} for an interface is missing", .{ @backingInt(t), d.file.string(method.name) }) };
                return error.BadGsir;
            }
        }
        return d.wordFunction(t, try d.methodSymbol(t, method.name, method.package));
    }

    /// The symbol of a method, as docs/gsir.md defines it.
    pub fn methodSymbol(d: *Descriptors, t: TypeIndex, name: gsir.String, package: gsir.PackageRef) Allocator.Error![]const u8 {
        const file = d.file;
        const receiver = switch (file.typ(t).*) {
            .pointer => |elem| file.typ(elem).*,
            else => |other| other,
        };
        const declares = package == .none or (receiver == .named and receiver.named.package == package);
        const text = d.symbols.text(t);
        if (declares) return std.fmt.allocPrint(d.arena, "({s}).{s}", .{ text, file.string(name) });
        const path_of_package = file.string(file.packages[@backingInt(package) - 1].path);
        return std.fmt.allocPrint(d.arena, "({s}).{s}.{s}", .{ text, path_of_package, file.string(name) });
    }

    /// The function that calls a method of `t` with the word that an interface
    /// has. It is the method itself if that takes the word.
    fn wordFunction(d: *Descriptors, t: TypeIndex, method: []const u8) Allocator.Error![:0]const u8 {
        return std.fmt.allocPrintSentinel(d.arena, "{s}{s}", .{ method, if (d.layouts.isReference(t)) "" else "$word" }, 0);
    }

    /// Writes the descriptors that `get` has returned, those that other
    /// modules expect here, and all to which they refer. Functions that the
    /// module has to define exist before.
    pub fn finish(d: *Descriptors) gsir.Error!void {
        const context = d.module.context;
        for (0..d.file.types.len) |i| {
            const t: TypeIndex = @fromBackingInt(@intCast(i));
            if (d.symbols.owner(t) == own_package) _ = try d.get(.{ .type = t, .use = .identity });
        }
        while (d.unfinished.pop()) |descriptor| {
            const values = try d.arena.alloc(*llvm.Value, descriptor.pieces.len);
            for (descriptor.pieces, values) |piece, *value| {
                value.* = switch (piece) {
                    .bytes => |bytes| context.constBytes(bytes),
                    .address => |address| switch (address) {
                        .own => |offset| context.constOffset(descriptor.global, offset),
                        .type => |t| try d.get(.{ .type = t, .use = .identity }),
                        .part => |t| try d.get(.{ .type = t, .use = .memory }),
                        .map_group => |t| try d.get(.{ .type = t, .use = .map_group }),
                        .comparison => |how| d.module.external(how.symbol()),
                        .function => |function| d.module.externalFunction(function),
                    },
                };
            }
            llvm.setInitializer(descriptor.global, context.constPacked(values));
        }
    }

    fn write(d: *Descriptors, image: *Image, t: TypeIndex) gsir.Error!void {
        const file = d.file;
        const underlying = file.typ(file.underlying(t));
        const layout = d.layouts.of(t);
        // Only the bitmap of an element is needed, however long an array is.
        const array = d.layouts.repeated(t);
        const unit = d.layouts.of(array.elem);
        const has_references = layout.pointer_bytes > 0;

        const at = try image.add(abi.Type, 1);
        const pointers = if (has_references)
            try image.span(u8, try d.layouts.pointers(d.arena, array.elem, d.problem))
        else
            Image.Span.empty;
        try image.set(abi.Type, at, .{
            .size = layout.size,
            .unit = if (has_references) unit.size else layout.size,
            .pointer_bytes = if (has_references) unit.pointer_bytes else 0,
            .pointers = pointers.address,
            .hash = std.hash.Wyhash.hash(0, d.symbols.text(t)),
            .alignment = layout.alignment,
            .kind = kind(file.underlying(t), underlying),
            .flags = abi.Type.Flags{
                .direct = layout.isDirect(),
                // An analysis of the whole program can say no more often.
                .cycle_capable = has_references,
            },
            .drop = null,
            .comparison = d.comparison(t),
            .parts = try d.partTable(image, t),
            .name = try image.span(u8, try d.names.get(t, .package_name)),
            .package = try image.span(u8, switch (file.typ(t).*) {
                .named => |named| d.path(named.package),
                .predeclared => if (t == .unsafe_pointer) "unsafe" else "",
                else => "",
            }),
            .methods = try d.methodTable(image, t),
            .reflection = if (d.options.reflection) try d.reflection(image, t) else null,
        });
    }

    fn writeMapGroup(d: *Descriptors, image: *Image, t: TypeIndex) gsir.Error!void {
        const map = d.file.typ(t).map;
        const group = try d.layouts.mapGroup(d.arena, t, d.problem);
        const size = group.layout.size;
        const has_references = group.layout.pointer_bytes > 0;

        const at = try image.add(abi.Type, 1);
        const pointers = if (has_references)
            try image.span(u8, try d.layouts.mapGroupPointers(d.arena, t, group, d.problem))
        else
            Image.Span.empty;
        const parts = try image.add(abi.Part, 2);
        for ([_]TypeIndex{ map.key, map.elem }, [_]u64{ 0, group.elem_offset }, 0..) |part, offset, i| {
            try image.set(abi.Part, parts + i * @sizeOf(abi.Part), .{
                .offset = abi.word + offset,
                .count = 1,
                .type = Address{ .part = part },
            });
        }
        const name = try std.fmt.allocPrint(d.arena, "group<{s}>", .{try d.names.get(t, .package_name)});
        try image.set(abi.Type, at, .{
            .size = size,
            .unit = size,
            .pointer_bytes = group.layout.pointer_bytes,
            .pointers = pointers.address,
            .hash = 0,
            .alignment = group.layout.alignment,
            .kind = .@"struct",
            .flags = abi.Type.Flags{ .cycle_capable = has_references },
            .drop = null,
            .comparison = null,
            .parts = Image.Span.init(parts, 2),
            .name = try image.span(u8, name),
            .package = Image.Span.empty,
            .methods = Image.Span.empty,
            .reflection = null,
        });
    }

    fn kind(t: TypeIndex, underlying: *const gsir.Type) abi.Kind {
        return switch (underlying.*) {
            .predeclared => switch (t) {
                .none, _ => unreachable,
                inline else => |predeclared| @field(abi.Kind, @tagName(predeclared)),
            },
            .array => .array,
            .chan => .chan,
            .func => .func,
            .interface => .interface,
            .map => .map,
            .pointer => .pointer,
            .slice => .slice,
            .@"struct" => .@"struct",
            .defer_stack => .uintptr,
            .named, .tuple, .range_iterator => unreachable,
        };
    }

    fn comparison(d: *Descriptors, t: TypeIndex) ?Address {
        const how: abi.Comparison.How = switch (d.layouts.of(t).equality) {
            .never => return null,
            .bytes => .bytes,
            .value => switch (d.file.underlying(t)) {
                .string => .string,
                .float32 => .float32,
                .float64 => .float64,
                else => |underlying| switch (d.file.typ(underlying).*) {
                    .interface => |methods| if (methods.len == 0) .any else .interface,
                    else => .parts,
                },
            },
        };
        return .{ .comparison = how };
    }

    fn partTable(d: *Descriptors, image: *Image, t: TypeIndex) Allocator.Error!Image.Span {
        const Part = struct { offset: u64, count: u64, type: ?TypeIndex };
        var all: std.ArrayList(Part) = .empty;
        if (d.layouts.of(t).equality != .value) return .empty;
        switch (d.file.underlying(t)) {
            .complex64 => try all.append(d.arena, .{ .offset = 0, .count = 2, .type = .float32 }),
            .complex128 => try all.append(d.arena, .{ .offset = 0, .count = 2, .type = .float64 }),
            else => |underlying| switch (d.file.typ(underlying).*) {
                .array => {
                    const array = d.layouts.repeated(t);
                    if (array.len > 0) try all.append(d.arena, .{ .offset = 0, .count = array.len, .type = array.elem });
                },
                .@"struct" => |fields| for (fields, d.layouts.of(underlying).offsets) |field, offset| {
                    if (std.mem.eql(u8, d.file.string(field.name), "_")) continue;
                    const layout = d.layouts.of(field.type);
                    if (layout.size == 0) continue;
                    if (layout.equality == .value) {
                        const array = d.layouts.repeated(field.type);
                        try all.append(d.arena, .{ .offset = offset, .count = array.len, .type = array.elem });
                        continue;
                    }
                    if (all.items.len > 0) {
                        const last = &all.items[all.items.len - 1];
                        if (last.type == null and last.offset + last.count == offset) {
                            last.count += layout.size;
                            continue;
                        }
                    }
                    try all.append(d.arena, .{ .offset = offset, .count = layout.size, .type = null });
                },
                else => {},
            },
        }
        const at = try image.add(abi.Part, all.items.len);
        for (all.items, 0..) |part, i| try image.set(abi.Part, at + i * @sizeOf(abi.Part), .{
            .offset = part.offset,
            .count = part.count,
            .type = if (part.type) |part_type| Address{ .part = part_type } else null,
        });
        return .init(at, all.items.len);
    }

    fn methodTable(d: *Descriptors, image: *Image, t: TypeIndex) Allocator.Error!Image.Span {
        const underlying = d.file.typ(d.file.underlying(t));
        if (underlying.* == .interface) {
            const methods = underlying.interface;
            const at = try image.add(abi.Method, methods.len);
            for (methods, 0..) |method, i| try image.set(abi.Method, at + i * @sizeOf(abi.Method), .{
                .name = try d.nameOf(image, method.package, method.name),
                .type = Address{ .type = method.type },
                .function = null,
            });
            return .init(at, methods.len);
        }
        const methods = d.methods[@backingInt(t)];
        const at = try image.add(abi.Method, methods.len);
        for (methods, 0..) |method, i| {
            const function = d.file.functions[@backingInt(method.function)];
            try image.set(abi.Method, at + i * @sizeOf(abi.Method), .{
                .name = try d.nameOf(image, method.package, method.name),
                .type = Address{ .type = d.method_types.get(function.type).? },
                .function = Address{ .function = try d.wordFunction(t, d.file.string(function.symbol)) },
            });
        }
        return .init(at, methods.len);
    }

    fn nameOf(d: *Descriptors, image: *Image, package: gsir.PackageRef, text: gsir.String) Allocator.Error!NameImage {
        return .{
            .text = try image.span(u8, d.file.string(text)),
            .package = try image.span(u8, d.path(package)),
        };
    }

    fn path(d: *Descriptors, package: gsir.PackageRef) []const u8 {
        if (package == .none) return "";
        return packagePath(d.file, package);
    }

    fn reflection(d: *Descriptors, image: *Image, t: TypeIndex) Allocator.Error!Address {
        const type_of_file = d.file.typ(t);
        const underlying = d.file.typ(d.file.underlying(t));
        const elem: ?TypeIndex, const key: ?TypeIndex = switch (underlying.*) {
            .pointer, .slice => |element| .{ element, null },
            .array => |array| .{ array.elem, null },
            .map => |map| .{ map.elem, map.key },
            .chan => |chan| .{ chan.elem, null },
            else => .{ null, null },
        };
        const func: gsir.Type.Func = if (underlying.* == .func) underlying.func else .{
            .params = &.{},
            .results = &.{},
            .variadic = false,
        };
        const at = try image.add(abi.Reflection, 1);
        try image.set(abi.Reflection, at, .{
            .elem = if (elem) |e| Address{ .type = e } else null,
            .key = if (key) |k| Address{ .type = k } else null,
            .group = if (key != null) Address{ .map_group = d.file.underlying(t) } else null,
            .len = if (underlying.* == .array) underlying.array.len else 0,
            .direction = @as(u8, if (underlying.* != .chan) 0 else switch (underlying.chan.dir) {
                .receive => 1,
                .send => 2,
                .both => 3,
            }),
            .variadic = func.variadic,
            .named = type_of_file.* == .named or type_of_file.* == .predeclared,
            .fields = if (underlying.* == .@"struct") try d.fieldTable(image, t, underlying.@"struct") else Image.Span.empty,
            .params = try image.types(func.params),
            .results = try image.types(func.results),
        });
        return .{ .own = at };
    }

    fn fieldTable(d: *Descriptors, image: *Image, t: TypeIndex, all: []const gsir.Type.Field) Allocator.Error!Image.Span {
        const Field = abi.Reflection.Field;
        const at = try image.add(Field, all.len);
        for (all, d.layouts.of(t).offsets, 0..) |field, offset, i| try image.set(Field, at + i * @sizeOf(Field), .{
            .name = try d.nameOf(image, field.package, field.name),
            .type = Address{ .type = field.type },
            .offset = offset,
            .tag = try image.span(u8, d.file.string(field.tag)),
            .embedded = field.embedded,
        });
        return .init(at, all.len);
    }
};

/// What a pointer in a descriptor points to.
const Address = union(enum) {
    /// An offset in the same descriptor.
    own: u64,
    type: TypeIndex,
    /// The descriptor for how a value is in memory.
    part: TypeIndex,
    map_group: TypeIndex,
    comparison: abi.Comparison.How,
    function: [:0]const u8,
};

const NameImage = struct { text: Image.Span, package: Image.Span };

const Piece = union(enum) { bytes: []const u8, address: Address };

/// The memory of a descriptor, with addresses that the linker fills in.
const Image = struct {
    arena: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    addresses: std.ArrayList(struct { at: usize, address: Address }) = .empty,

    /// Items in the same image, for an `abi.Slice`.
    const Span = struct {
        address: ?Address,
        len: u64,

        const empty: Span = .{ .address = null, .len = 0 };

        fn init(at: usize, len: usize) Span {
            return if (len == 0) .empty else .{ .address = .{ .own = at }, .len = len };
        }
    };

    /// Adds memory for `count` values and returns its offset.
    fn add(image: *Image, comptime T: type, count: usize) Allocator.Error!usize {
        const at = std.mem.alignForward(usize, image.bytes.items.len, @alignOf(T));
        try image.bytes.resize(image.arena, at);
        try image.bytes.appendNTimes(image.arena, 0, count * @sizeOf(T));
        return at;
    }

    fn span(image: *Image, comptime T: type, items: []const T) Allocator.Error!Span {
        const at = try image.add(T, items.len);
        @memcpy(image.bytes.items[at..], std.mem.sliceAsBytes(items));
        return .init(at, items.len);
    }

    fn types(image: *Image, all: []const TypeIndex) Allocator.Error!Span {
        const at = try image.add(*const abi.Type, all.len);
        for (all, 0..) |t, i| try image.addresses.append(image.arena, .{ .at = at + i * abi.word, .address = .{ .type = t } });
        return .init(at, all.len);
    }

    /// Writes the fields of the `T` at an offset. `values` has a field for
    /// each: an `?Address` or `Address` for a pointer, a `Span` for a slice.
    fn set(image: *Image, comptime T: type, at: usize, values: anytype) Allocator.Error!void {
        inline for (@typeInfo(T).@"struct".field_names) |name| {
            const Field = @FieldType(T, name);
            const offset = at + @offsetOf(T, name);
            const value = @field(values, name);
            switch (@typeInfo(Field)) {
                .pointer, .optional => try image.setAddress(offset, value),
                .@"struct" => |info| if (Field == abi.Name) {
                    try image.set(Field, offset, value);
                } else if (info.layout == .@"packed") {
                    image.setBytes(offset, @as(Field, value));
                } else {
                    try image.setAddress(offset + @offsetOf(Field, "ptr"), value.address);
                    image.setBytes(offset + @offsetOf(Field, "len"), @as(u64, value.len));
                },
                else => image.setBytes(offset, @as(Field, value)),
            }
        }
        comptime std.debug.assert(@typeInfo(@TypeOf(values)).@"struct".field_names.len == @typeInfo(T).@"struct".field_names.len);
    }

    fn setAddress(image: *Image, at: usize, address: ?Address) Allocator.Error!void {
        if (address) |a| try image.addresses.append(image.arena, .{ .at = at, .address = a });
    }

    fn setBytes(image: *Image, at: usize, value: anytype) void {
        @memcpy(image.bytes.items[at..][0..@sizeOf(@TypeOf(value))], std.mem.asBytes(&value));
    }

    /// The memory in order, divided at its addresses.
    fn pieces(image: *Image) Allocator.Error![]const Piece {
        const addresses = image.addresses.items;
        std.mem.sort(@TypeOf(addresses[0]), addresses, {}, struct {
            fn lessThan(_: void, a: @TypeOf(addresses[0]), b: @TypeOf(addresses[0])) bool {
                return a.at < b.at;
            }
        }.lessThan);
        var result: std.ArrayList(Piece) = .empty;
        var start: usize = 0;
        for (addresses) |entry| {
            if (entry.at > start) try result.append(image.arena, .{ .bytes = image.bytes.items[start..entry.at] });
            try result.append(image.arena, .{ .address = entry.address });
            start = entry.at + abi.word;
        }
        if (start < image.bytes.items.len) try result.append(image.arena, .{ .bytes = image.bytes.items[start..] });
        return result.items;
    }
};

/// The path as Go's linker sees it.
fn packagePath(file: *const gsir.File, package: gsir.PackageRef) []const u8 {
    const p = file.packages[@backingInt(package) - 1];
    if (std.mem.eql(u8, file.string(p.name), "main")) return "main";
    return file.string(p.path);
}

/// The texts that `reflect.Type.String` returns, which are also in the
/// messages of run-time panics.
pub const Names = struct {
    arena: Allocator,
    file: *const gsir.File,
    cache: std.AutoHashMapUnmanaged(struct { TypeIndex, Mode }, []const u8) = .empty,

    const Mode = enum {
        package_name,
        /// In type arguments, where different types need different names.
        package_path,
    };

    pub fn get(n: *Names, t: TypeIndex, mode: Mode) Allocator.Error![]const u8 {
        if (@backingInt(t) < TypeIndex.first) return if (t == .unsafe_pointer) "unsafe.Pointer" else @tagName(t);
        if (n.cache.get(.{ t, mode })) |text| return text;
        var text: Writer.Allocating = .init(n.arena);
        n.write(&text.writer, t, mode) catch return error.OutOfMemory;
        try n.cache.put(n.arena, .{ t, mode }, text.written());
        return text.written();
    }

    fn write(n: *Names, w: *Writer, t: TypeIndex, mode: Mode) (Allocator.Error || Writer.Error)!void {
        const file = n.file;
        switch (file.typ(t).*) {
            .pointer => |elem| try w.print("*{s}", .{try n.get(elem, mode)}),
            .slice => |elem| try w.print("[]{s}", .{try n.get(elem, mode)}),
            .array => |array| try w.print("[{d}]{s}", .{ array.len, try n.get(array.elem, mode) }),
            .map => |map| try w.print("map[{s}]{s}", .{ try n.get(map.key, mode), try n.get(map.elem, mode) }),
            .chan => |chan| {
                const elem = try n.get(chan.elem, mode);
                try w.writeAll(switch (chan.dir) {
                    .both => "chan ",
                    .send => "chan<- ",
                    .receive => "<-chan ",
                });
                const elem_type = file.typ(chan.elem);
                // `chan <-chan T` would be a `chan<- chan T`.
                const parentheses = chan.dir == .both and elem_type.* == .chan and elem_type.chan.dir == .receive;
                try w.print("{s}{s}{s}", .{ if (parentheses) "(" else "", elem, if (parentheses) ")" else "" });
            },
            .@"struct" => |fields| {
                try w.writeAll(if (fields.len == 0) "struct {" else "struct { ");
                for (fields, 0..) |field, i| {
                    if (i > 0) try w.writeAll("; ");
                    if (!field.embedded) {
                        if (mode == .package_path) try n.package(w, field.package, mode);
                        try w.print("{s} ", .{file.string(field.name)});
                    }
                    try w.writeAll(try n.get(field.type, mode));
                    if (field.tag != .empty) {
                        try w.writeByte(' ');
                        try quote(w, file.string(field.tag));
                    }
                }
                try w.writeAll(if (fields.len == 0) "}" else " }");
            },
            .func => |func| {
                try w.writeAll("func");
                try n.signature(w, func, mode);
            },
            .interface => |methods| {
                try w.writeAll(if (methods.len == 0) "interface {" else "interface { ");
                for (methods, 0..) |method, i| {
                    if (i > 0) try w.writeAll("; ");
                    try n.package(w, method.package, mode);
                    try w.writeAll(file.string(method.name));
                    try n.signature(w, file.typ(method.type).func, mode);
                }
                try w.writeAll(if (methods.len == 0) "}" else " }");
            },
            .named => |named| {
                try n.package(w, named.package, mode);
                try w.writeAll(file.string(named.name));
                if (named.args.len > 0) {
                    try w.writeByte('[');
                    for (named.args, 0..) |arg, i| {
                        if (i > 0) try w.writeByte(',');
                        try w.writeAll(try n.get(arg, .package_path));
                    }
                    try w.writeByte(']');
                }
                if (named.local != 0 and mode == .package_path) try w.print("·{d}", .{named.local});
            },
            .defer_stack => try w.writeAll("deferstack"),
            .predeclared, .tuple, .range_iterator => unreachable,
        }
    }

    fn package(n: *Names, w: *Writer, ref: gsir.PackageRef, mode: Mode) Writer.Error!void {
        if (ref == .none) return;
        try w.print("{s}.", .{switch (mode) {
            .package_name => n.file.string(n.file.packages[@backingInt(ref) - 1].name),
            .package_path => packagePath(n.file, ref),
        }});
    }

    fn signature(n: *Names, w: *Writer, func: gsir.Type.Func, mode: Mode) (Allocator.Error || Writer.Error)!void {
        try w.writeByte('(');
        for (func.params, 0..) |param, i| {
            if (i > 0) try w.writeAll(", ");
            if (func.variadic and i == func.params.len - 1) {
                try w.print("...{s}", .{try n.get(n.file.typ(param).slice, mode)});
            } else {
                try w.writeAll(try n.get(param, mode));
            }
        }
        try w.writeByte(')');
        if (func.results.len == 0) return;
        try w.writeAll(if (func.results.len > 1) " (" else " ");
        for (func.results, 0..) |result, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(try n.get(result, mode));
        }
        if (func.results.len > 1) try w.writeByte(')');
    }

    /// As `strconv.Quote`, except for unusual characters outside of ASCII,
    /// which stay as they are.
    fn quote(w: *Writer, s: []const u8) Writer.Error!void {
        try w.writeByte('"');
        for (s) |c| switch (c) {
            '"', '\\' => try w.writeAll(&.{ '\\', c }),
            7...13 => try w.writeAll(&.{ '\\', "abtnvfr"[c - 7] }),
            0...6, 14...31, 127 => try w.print("\\x{x:0>2}", .{c}),
            else => try w.writeByte(c),
        };
        try w.writeByte('"');
    }
};
