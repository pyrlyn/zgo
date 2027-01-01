//! The contents of a GSIR file, one package of the program as SSA.
//! docs/gsir.md specifies the format and what each part means.
//!
//! `decode` turns the bytes into a `File` and checks what it needs for that.
//! `verify` checks the rest. Only a file that passed both is safe to use.

const std = @import("std");

pub const decode = @import("decode.zig").decode;
pub const verify = @import("verify.zig").verify;
pub const writeText = @import("text.zig").write;
pub const typeTexts = @import("text.zig").typeTexts;

pub const version = 1;

/// Why a file is rejected, when `decode` or `verify` returns error.BadGsir.
pub const Problem = struct {
    /// Where in the bytes. `verify` names the place in the text instead.
    offset: ?usize = null,
    text: []const u8 = "",

    pub fn format(problem: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (problem.offset) |offset| try w.print("byte {d}: ", .{offset});
        try w.writeAll(problem.text);
    }
};

pub const Error = error{ OutOfMemory, BadGsir };

// Indices of the tables. The types that can stand for nothing have `none`.
pub const String = enum(u32) { empty, _ };
pub const PackageIndex = enum(u32) { own, _ };
/// The index + 1.
pub const PackageRef = enum(u32) { none, _ };
/// The index + 1.
pub const FileRef = enum(u32) { none, _ };
pub const FunctionIndex = enum(u32) { _ };
/// The index + 1.
pub const FunctionRef = enum(u32) {
    none,
    _,

    pub fn index(ref: FunctionRef) ?u32 {
        return if (ref == .none) null else @backingInt(ref) - 1;
    }
};
pub const Block = enum(u32) { entry, _ };

pub const TypeIndex = enum(u32) {
    none,
    bool,
    int,
    int8,
    int16,
    int32,
    int64,
    uint,
    uint8,
    uint16,
    uint32,
    uint64,
    uintptr,
    float32,
    float64,
    complex64,
    complex128,
    string,
    unsafe_pointer,
    _,

    /// The first type that the file describes.
    pub const first = 19;

    pub fn isSigned(t: TypeIndex) bool {
        return in(t, .int, .int64);
    }

    pub fn isInteger(t: TypeIndex) bool {
        return in(t, .int, .uintptr);
    }

    pub fn isFloat(t: TypeIndex) bool {
        return in(t, .float32, .float64);
    }

    pub fn isComplex(t: TypeIndex) bool {
        return in(t, .complex64, .complex128);
    }

    pub fn isNumber(t: TypeIndex) bool {
        return in(t, .int, .complex128);
    }

    fn in(t: TypeIndex, low: TypeIndex, high: TypeIndex) bool {
        return @backingInt(t) >= @backingInt(low) and @backingInt(t) <= @backingInt(high);
    }
};

/// `none`, or an index and what it is an index of.
pub const Operand = enum(u32) {
    none,
    _,

    pub const Kind = enum(u2) { local, constant, global, function };
    pub const max_index = (std.math.maxInt(u32) - 4) / 4;

    pub fn init(k: Kind, i: u32) Operand {
        return @fromBackingInt((i << 2 | @backingInt(k)) + 1);
    }

    /// Not for `none`.
    pub fn kind(operand: Operand) Kind {
        return @fromBackingInt(@intCast((@backingInt(operand) - 1) & 3));
    }

    /// Not for `none`.
    pub fn index(operand: Operand) u32 {
        return (@backingInt(operand) - 1) >> 2;
    }
};

pub const File = struct {
    goos: []const u8 = "",
    goarch: []const u8 = "",
    strings: []const []const u8 = &.{},
    files: []const String = &.{},
    packages: []const Package = &.{},
    /// Including the predeclared ones.
    types: []const Type = &.{},
    constants: []const Constant = &.{},
    globals: []const Global = &.{},
    functions: []const Function = &.{},
    method_sets: []const MethodSet = &.{},

    pub fn string(file: *const File, s: String) []const u8 {
        return file.strings[@backingInt(s)];
    }

    pub fn typ(file: *const File, t: TypeIndex) *const Type {
        return &file.types[@backingInt(t)];
    }

    /// Whether the symbol is that of a function or variable of the package, and not of a method.
    pub fn isIn(file: *const File, package: usize, symbol: String) bool {
        const rest = std.mem.cutPrefix(u8, file.string(symbol), file.string(file.packages[package].path)) orelse return false;
        return rest.len > 0 and rest[0] == '.';
    }

    /// The type itself, or what a named type stands for.
    pub fn underlying(file: *const File, t: TypeIndex) TypeIndex {
        return switch (file.typ(t).*) {
            .named => |named| named.underlying,
            else => t,
        };
    }
};

// `decode` reads the fields of the following types in the order in which
// they are declared here, and the tags of the unions as bytes.

pub const Package = struct {
    path: String,
    name: String,
    /// The package of the file imports it.
    direct: bool,
};

pub const Position = struct {
    file: FileRef = .none,
    line: u32 = 0,
    column: u32 = 0,
};

pub const Type = union(enum(u8)) {
    /// One of the names of `TypeIndex`. Not in the file.
    predeclared = 0,
    pointer: TypeIndex = 1,
    slice: TypeIndex = 2,
    array: Array = 3,
    map: Map = 4,
    chan: Chan = 5,
    @"struct": []const Field = 6,
    func: Func = 7,
    interface: []const Method = 8,
    named: Named = 9,
    /// `none` stands for a part that is never used.
    tuple: []const TypeIndex = 10,
    range_iterator = 11,
    defer_stack = 12,

    pub const Array = struct { len: u64, elem: TypeIndex };
    pub const Map = struct { key: TypeIndex, elem: TypeIndex };
    pub const Chan = struct { dir: Dir, elem: TypeIndex };
    pub const Dir = enum(u8) { both, send, receive };
    pub const Field = struct {
        name: String,
        /// `none` if exported.
        package: PackageRef,
        type: TypeIndex,
        embedded: bool,
        tag: String,
    };
    pub const Func = struct { params: []const TypeIndex, results: []const TypeIndex, variadic: bool };
    pub const Method = struct {
        name: String,
        /// `none` if exported.
        package: PackageRef,
        type: TypeIndex,
    };
    pub const Named = struct {
        /// `none` for `error`.
        package: PackageRef,
        name: String,
        /// Tells types with one name in functions apart. 0 at package level.
        local: u32,
        args: []const TypeIndex,
        underlying: TypeIndex,
        pos: Position,
    };
};

pub const Constant = struct {
    type: TypeIndex,
    value: Value,

    /// The underlying type decides which one it is.
    pub const Value = union(enum) {
        zero,
        bool: bool,
        string: String,
        int: i64,
        uint: u64,
        float: f64,
        complex: [2]f64,
    };
};

pub const Global = struct {
    symbol: String,
    package: PackageIndex,
    /// A pointer to the type of the variable.
    type: TypeIndex,
    defined: bool,
    link_name: String,
    embeds: []const Embed,
    pos: Position,

    pub const Embed = struct { name: String, content: String };
};

pub const Function = struct {
    symbol: String,
    /// `none` for the methods of `error`.
    package: PackageRef,
    kind: Kind,
    flags: Flags,
    type: TypeIndex,
    link_name: String,
    pos: Position,
    params: []const String,
    free: []const Variable,
    parent: FunctionRef,
    /// `entry` if there is none.
    recover: Block = .entry,
    blocks: []const []const Instruction = &.{},

    /// The blocks to which each block can go.
    pub fn successors(f: *const Function, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u32 {
        const result = try arena.alloc([]const u32, f.blocks.len);
        for (f.blocks, result) |block, *all| all.* = switch (block[block.len - 1].op) {
            .jump => |to| try arena.dupe(u32, &.{@backingInt(to)}),
            .@"if" => |branch| try arena.dupe(u32, &.{ @backingInt(branch.then), @backingInt(branch.@"else") }),
            else => &.{},
        };
        return result;
    }

    /// The types of the local values, by number.
    pub fn localTypes(f: *const Function, arena: std.mem.Allocator, file: *const File) std.mem.Allocator.Error![]const TypeIndex {
        var types: std.ArrayList(TypeIndex) = .empty;
        try types.appendSlice(arena, file.typ(f.type).func.params);
        for (f.free) |variable| try types.append(arena, variable.type);
        for (f.blocks) |block| for (block) |in| if (in.type != .none) try types.append(arena, in.type);
        return types.items;
    }

    pub const Kind = enum(u8) {
        imported,
        defined,
        shared,
        external,

        pub fn hasBody(kind: Kind) bool {
            return kind == .defined or kind == .shared;
        }
    };
    pub const Flags = packed struct(u8) {
        no_escape: bool = false,
        uintptr_escapes: bool = false,
        loop_body: bool = false,
        wrapper: bool = false,
        unused: u4 = 0,
    };
    pub const Variable = struct { name: String, type: TypeIndex };
};

pub const MethodSet = struct {
    type: TypeIndex,
    methods: []const Method,

    pub const Method = struct { name: String, package: PackageRef, function: FunctionIndex };
};

pub const Instruction = struct {
    pos: Position = .{},
    /// `none` if it gives no value.
    type: TypeIndex = .none,
    op: Op,
};

pub const Op = union(enum(u8)) {
    local: String = 1,
    new: String = 2,
    load: Operand = 3,
    store: Store = 4,
    phi: Phi = 5,
    debugref: Variable = 6,
    debugaddr: Variable = 7,
    add: Binary = 16,
    sub: Binary = 17,
    mul: Binary = 18,
    quo: Binary = 19,
    rem: Binary = 20,
    @"and": Binary = 21,
    @"or": Binary = 22,
    xor: Binary = 23,
    andnot: Binary = 24,
    shl: Binary = 25,
    shr: Binary = 26,
    eql: Binary = 27,
    neq: Binary = 28,
    lss: Binary = 29,
    leq: Binary = 30,
    gtr: Binary = 31,
    geq: Binary = 32,
    not: Operand = 33,
    neg: Operand = 34,
    com: Operand = 35,
    changetype: Operand = 48,
    convert: Operand = 49,
    changeinterface: Operand = 50,
    slicetoarray: Operand = 51,
    makeinterface: Operand = 52,
    typeassert: TypeAssert = 53,
    typeassertok: TypeAssert = 54,
    makeclosure: MakeClosure = 64,
    makeslice: MakeSlice = 65,
    /// The hint, or none.
    makemap: Operand = 66,
    makechan: Operand = 67,
    slice: Slice = 68,
    fieldaddr: Member = 69,
    field: Member = 70,
    indexaddr: Index = 71,
    index: Index = 72,
    extract: Member = 73,
    lookup: Index = 80,
    lookupok: Index = 81,
    mapupdate: MapUpdate = 82,
    range: Operand = 83,
    next: Operand = 84,
    recv: Operand = 96,
    recvok: Operand = 97,
    send: Send = 98,
    select: []const Case = 99,
    trysel: []const Case = 100,
    call: Call = 112,
    go: Call = 113,
    @"defer": Defer = 114,
    rundefers = 115,
    jump: Block = 128,
    @"if": If = 129,
    @"return": []const Operand = 130,
    panic: Operand = 131,
    panicrange: Operand = 132,

    pub const Code = std.meta.Tag(Op);

    pub const Store = struct { address: Operand, value: Operand };
    pub const Phi = struct {
        name: String,
        edges: []const Edge,

        pub const Edge = struct { block: Block, value: Operand };
    };
    /// The value or the address that a variable of the source has from here on.
    pub const Variable = struct {
        value: Operand,
        name: String,
        /// Where it is declared.
        pos: Position,
        /// Where it can be seen, if not in the whole function.
        from: Position,
        to: Position,
    };
    pub const Binary = struct { x: Operand, y: Operand };
    pub const TypeAssert = struct { x: Operand, type: TypeIndex };
    pub const MakeClosure = struct { function: Operand, free: []const Operand };
    pub const MakeSlice = struct { len: Operand, cap: Operand };
    pub const Slice = struct { x: Operand, low: Operand, high: Operand, max: Operand };
    pub const Member = struct { x: Operand, index: u32 };
    pub const Index = struct { x: Operand, index: Operand };
    pub const MapUpdate = struct { map: Operand, key: Operand, value: Operand };
    pub const Send = struct { chan: Operand, value: Operand };
    pub const Case = union(enum(u8)) { recv: Operand = 0, send: Send = 1 };
    pub const Call = struct { callee: Callee, args: []const Operand };
    pub const Callee = union(enum(u8)) {
        value: Operand = 0,
        invoke: Invoke = 1,
        builtin: Builtin = 2,
    };
    pub const Invoke = struct { value: Operand, method: u32 };
    pub const Defer = struct { call: Call, stack: Operand };
    pub const If = struct { cond: Operand, then: Block, @"else": Block };

    /// Adds the operands of the instruction.
    pub fn uses(op: Op, gpa: std.mem.Allocator, list: *std.ArrayList(Operand)) std.mem.Allocator.Error!void {
        switch (op) {
            inline else => |payload| try collect(gpa, list, payload),
        }
    }

    fn collect(gpa: std.mem.Allocator, list: *std.ArrayList(Operand), payload: anytype) std.mem.Allocator.Error!void {
        switch (@TypeOf(payload)) {
            Operand => if (payload != .none) try list.append(gpa, payload),
            []const Operand => for (payload) |operand| try collect(gpa, list, operand),
            []const Phi.Edge, []const Case => for (payload) |part| try collect(gpa, list, part),
            Case, Callee => switch (payload) {
                inline else => |part| try collect(gpa, list, part),
            },
            else => |Payload| if (@typeInfo(Payload) == .@"struct") {
                inline for (@typeInfo(Payload).@"struct".field_names) |name| try collect(gpa, list, @field(payload, name));
            },
        }
    }

    /// Whether a type follows the position. That of a call can be `none`.
    pub fn hasResult(code: Code) bool {
        return switch (code) {
            .store, .debugref, .debugaddr, .mapupdate, .send, .go, .@"defer", .rundefers => false,
            .jump, .@"if", .@"return", .panic, .panicrange => false,
            else => true,
        };
    }

    pub fn isTerminator(code: Code) bool {
        return switch (code) {
            .jump, .@"if", .@"return", .panic, .panicrange => true,
            else => false,
        };
    }
};

pub const Builtin = enum(u8) {
    append = 1,
    cap,
    clear,
    close,
    complex,
    copy,
    delete,
    imag,
    len,
    max,
    min,
    panic,
    print,
    println,
    real,
    recover,
    add,
    slicefrom,
    slicedata,
    stringfrom,
    stringdata,
    wrapnilchk,
    deferstack,
};

test {
    _ = @import("decode.zig");
    _ = @import("verify.zig");
    _ = @import("text.zig");
}
