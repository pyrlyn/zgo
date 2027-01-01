//! What the compiler and the runtime have to agree on. The runtime uses these
//! types, and the compiler writes constants with their field offsets, so the
//! numbers are nowhere else. docs/arc.md explains them.
//!
//! Every target has 64-bit little-endian words, and so does the compiler's host.

const std = @import("std");

comptime {
    const target = @import("builtin").target;
    if (target.ptrBitWidth() != 64 or target.cpu.arch.endian() != .little) {
        @compileError("zgo needs a 64-bit little-endian target");
    }
}

/// The size of a pointer, and of the words that a bitmap describes.
pub const word = 8;

/// In front of every object on the heap.
pub const Header = extern struct {
    /// The number of references.
    count: u64,
    type: *const Type,
};

/// What a stack trace knows of all functions with calls.
pub const FunctionLists = Slice(*const FunctionList);

/// The functions of a package.
pub const FunctionList = extern struct {
    /// Names, each with a zero at its end.
    strings: [*:0]const u8,
    functions: Slice(Function),
};

pub const Function = extern struct {
    code: *const anyopaque,
    /// src/codegen/llvm/table.zig says what is there.
    lines: [*]const u8,
};

/// The memory of a Go slice, without its capacity.
pub fn Slice(comptime T: type) type {
    return extern struct {
        /// Can also be null if there are no items.
        ptr: ?[*]const T = null,
        len: u64 = 0,

        pub const Item = T;

        pub fn get(slice: @This()) []const T {
            return if (slice.len == 0) &.{} else slice.ptr.?[0..@intCast(slice.len)];
        }
    };
}

/// The memory of a Go string.
pub const String = Slice(u8);

/// The memory of a Go interface.
pub const Interface = extern struct {
    /// The `Type` of the value if the interface has no methods, and an `Itab`
    /// if it has some. Null is the nil interface.
    table: ?*const anyopaque,
    /// The value itself if `Flags.direct`, and otherwise its address.
    data: ?*const anyopaque,
};

/// The type of a value in an interface with methods, and how to call them. The
/// functions follow in memory, in the order of the methods of the interface. A
/// program can have several tables for the same two types.
pub const Itab = extern struct {
    interface: *const Type,
    type: *const Type,

    /// They are like `Method.function`.
    pub fn functions(itab: *const Itab) [*]const ?*const anyopaque {
        return @ptrCast(@as([*]const Itab, @ptrCast(itab)) + 1);
    }

    /// The offset of the function of a method of the interface.
    pub fn offset(method: u64) u64 {
        return @sizeOf(Itab) + method * word;
    }
};

/// The numbers of `reflect.Kind`.
pub const Kind = enum(u8) {
    bool = 1,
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
    array,
    chan,
    func,
    interface,
    map,
    pointer,
    slice,
    string,
    @"struct",
    unsafe_pointer,
};

/// The descriptor of a type. The program has one for each type, so types are
/// equal exactly if the addresses are.
pub const Type = extern struct {
    /// Bytes of a value.
    size: u64,
    /// The bitmap is for this many bytes, and then repeats. Smaller than the
    /// size in arrays only.
    unit: u64,
    /// Behind these bytes of a unit there are no references. 0 if there are
    /// none at all.
    pointer_bytes: u64,
    /// A bit for each word of `pointer_bytes`, the lowest bit first: whether
    /// the word is a reference.
    pointers: ?[*]const u8,
    /// Of the type, not of a value. For tables of types.
    hash: u64,
    alignment: u8,
    kind: Kind,
    flags: Flags,
    /// Releases the references of an object that are not in the bitmap, before
    /// those that are. If it is null, the bitmap says everything.
    drop: ?*const fn (*anyopaque) callconv(.c) void,
    /// Null if values of the type cannot be compared.
    comparison: ?*const Comparison,
    /// What `Comparison.parts` compares, in this order. Of the groups of a map, the first
    /// key and the element that belongs to it.
    parts: Slice(Part),
    /// As `reflect.Type.String` returns it.
    name: String,
    /// The path of the package that declares the type, or empty.
    package: String,
    /// Sorted by name, then package. Those of an interface have no function.
    methods: Slice(Method),
    /// Null if the program does not need it.
    reflection: ?*const Reflection,

    pub const Flags = packed struct(u8) {
        /// An interface holds the value itself, which is one reference.
        direct: bool = false,
        /// An object of the type can be a part of a reference cycle.
        cycle_capable: bool = false,
        unused: u6 = 0,
    };

    /// Whether a word of values of the type is a reference.
    pub fn isReference(t: *const Type, i: u64) bool {
        const at = i % (t.unit / word);
        return at < t.pointer_bytes / word and t.pointers.?[at / 8] >> @intCast(at % 8) & 1 != 0;
    }

    /// The offsets of the references in `len` bytes of values of the type. Only a
    /// part of the last one has to be there.
    pub fn references(t: *const Type, len: u64) References {
        return .{ .type = t, .len = if (t.pointer_bytes == 0) 0 else len };
    }

    pub const References = struct {
        type: *const Type,
        len: u64,
        unit: u64 = 0,
        offset: u64 = 0,

        pub fn next(it: *References) ?u64 {
            while (it.unit < it.len) {
                while (it.offset < it.type.pointer_bytes) {
                    const i = it.offset / word;
                    const at = it.unit + it.offset;
                    it.offset += word;
                    if (it.type.pointers.?[i / 8] >> @intCast(i % 8) & 1 == 0) continue;
                    if (at < it.len) return at;
                }
                it.offset = 0;
                it.unit += it.type.unit;
            }
            return null;
        }
    };
};

/// How `==` and the hash of a map key work. The runtime has one for each way
/// to compare, and a type refers to one of them.
pub const Comparison = extern struct {
    equal: *const fn (*const Type, *const anyopaque, *const anyopaque) callconv(.c) bool,
    /// Equal values have equal hashes for the same seed.
    hash: *const fn (*const Type, *const anyopaque, seed: u64) callconv(.c) u64,

    pub const How = enum {
        /// Values are equal exactly if all their bytes are.
        bytes,
        string,
        float32,
        float64,
        /// An interface without methods.
        any,
        /// An interface with methods.
        interface,
        /// All of `Type.parts` have to be equal.
        parts,

        /// The symbol of the variable.
        pub fn symbol(how: How) [:0]const u8 {
            return switch (how) {
                inline else => |n| "zgo_compare_" ++ @tagName(n),
            };
        }
    };
};

/// Values next to each other in a struct or an array.
pub const Part = extern struct {
    offset: u64,
    count: u64,
    /// If null, the part is `count` bytes.
    type: ?*const Type,
};

/// A map keeps its entries in groups of so many, which are in one object. A group is a word
/// with a byte for each of its entries, and then the entries, each a key and its element.
/// The compiler makes the descriptor of a group.
pub const map_group = 8;

/// The state of a loop over a map, an object in the program. All zero for an empty map.
pub const MapIterator = extern struct {
    /// Those that the map had at the start of the loop. The only reference.
    groups: ?[*]u8 = null,
    /// How many entries have room in these.
    capacity: u64 = 0,
    /// The place where the loop has begun.
    start: u64 = 0,
    /// How many places it has seen.
    seen: u64 = 0,
    /// How often the map had been cleared.
    clears: u64 = 0,

    pub const symbol = "zgo_map_iterator";
};

/// The name of a field or method.
pub const Name = extern struct {
    text: String,
    /// The path of its package. Empty if the name is exported.
    package: String,
};

pub const Method = extern struct {
    name: Name,
    /// The function type without the receiver.
    type: *const Type,
    /// Takes the data word of an interface as the receiver.
    function: ?*const anyopaque,
};

/// What only `reflect` needs.
pub const Reflection = extern struct {
    /// Of a pointer, slice, array, map or channel.
    elem: ?*const Type,
    /// Of a map.
    key: ?*const Type,
    /// Of a map: see `map_group`.
    group: ?*const Type,
    /// Of an array.
    len: u64,
    /// Of a channel, as in `reflect.ChanDir`.
    direction: u8,
    /// Of a function.
    variadic: bool,
    /// The type has a name.
    named: bool,
    /// Of a struct.
    fields: Slice(Field),
    /// Of a function.
    params: Slice(*const Type),
    results: Slice(*const Type),

    pub const Field = extern struct {
        name: Name,
        type: *const Type,
        offset: u64,
        tag: String,
        embedded: bool,
    };
};

/// Below the stack of a goroutine are so many bytes that nothing can use, so that a stack
/// that is too small ends the program. Code whose frames are larger than half of that has
/// to use their pages in order. No system for zgo has larger pages.
pub const stack_guard = 64 << 10;

/// Of the stacks that goroutines get, in bytes.
pub const stack_size = struct {
    pub const default = 256 << 10;
    pub const min = 64 << 10;
    /// Stacks of stock Go cannot grow beyond about so much.
    pub const max = 1 << 30;
    pub const allowed = "a size from 64KiB to 1GiB, such as 512KiB";

    /// What a user has chosen.
    pub fn parse(text: []const u8) ?u64 {
        const size = std.fmt.parseIntSizeSuffix(text, 10) catch return null;
        return if (size >= min and size <= max) size else null;
    }

    test parse {
        for ([_]struct { []const u8, ?u64 }{
            .{ "65536", 64 << 10 },
            .{ "1MiB", 1 << 20 },
            .{ "1GiB", 1 << 30 },
            .{ "63KiB", null },
            .{ "1025MiB", null },
            .{ "-1MiB", null },
            .{ "much", null },
            .{ "", null },
        }) |case| try std.testing.expectEqual(case[1], parse(case[0]));
    }
};

/// A value that `print` writes.
pub const PrintItem = extern struct {
    what: What,
    /// The bits of the scalars of the value. A string has its address and
    /// length, and a slice its address, length and capacity.
    words: [3]u64,

    pub const What = enum(u64) { bool, int, uint, float32, float64, complex64, complex128, string, pointer, slice, interface };
};

/// A case of a `select`, in the frame of the function.
pub const SelectCase = extern struct {
    /// It never is ready if this is null.
    channel: ?*anyopaque,
    /// What to send, whose references stay counted for the function, or zeros where the value to
    /// receive goes with its references.
    value: [*]u8,
    /// 1 if it sends, and otherwise 0.
    sends: u64,
    /// For the runtime.
    others: [7]u64,
};

/// What an index has to be in range of. The compiler gives it to the panic.
pub const BoundsCheck = packed struct(u32) {
    of: enum(u8) {
        /// `x[i]`, with the length.
        index,
        /// `x[:i]`, with the length of an array or a string.
        high_length,
        /// `x[:i]`, with the capacity of a slice.
        high_capacity,
        /// `x[i:high]`
        low,
        /// `x[::i]`, with the length of an array.
        max_length,
        /// `x[::i]`, with the capacity of a slice.
        max_capacity,
        /// `x[:i:max]`
        high_max,
        /// `x[i:high:]`
        low_high,
        /// The length of an array to which a slice is converted, with that of
        /// the slice.
        array_length,
    },
    /// The type of the index has a sign.
    signed: bool,
    unused: u23 = 0,
};

test "the references of arrays" {
    var t: Type = undefined;
    t.unit = 24;
    t.pointer_bytes = 16;
    t.pointers = &.{0b10};
    var it = t.references(3 * 24);
    for ([_]?u64{ 8, 32, 56, null, null }) |expected| {
        try std.testing.expectEqual(expected, it.next());
    }
    it = t.references(2 * 24 + 8);
    for ([_]?u64{ 8, 32, null }) |expected| try std.testing.expectEqual(expected, it.next());
    for ([_]bool{ false, true, false, false, true, false }, 0..) |expected, i| {
        try std.testing.expectEqual(expected, t.isReference(i));
    }
    t.pointer_bytes = 0;
    it = t.references(3 * 24);
    try std.testing.expectEqual(null, it.next());
}
