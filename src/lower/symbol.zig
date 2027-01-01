//! The names of the type descriptors and method tables that lowering uses, and
//! codegen writes. docs/arc.md explains them.

const std = @import("std");
const gsir = @import("../gsir/gsir.zig");
const Allocator = std.mem.Allocator;
const File = gsir.File;
const TypeIndex = gsir.TypeIndex;

/// A descriptor that a module needs.
pub const Descriptor = struct {
    type: TypeIndex,
    use: Use,

    pub const Use = enum {
        /// As the type of a value in an interface, or to compare with that.
        identity,
        /// Only for how values are in memory.
        memory,
        /// The group of entries that `abi.map_group` describes, for a map type without a name.
        map_group,
    };
};

/// The method table for the values of a type in an interface with methods.
pub const Itab = struct { interface: TypeIndex, type: TypeIndex };

/// What a module of a package needs besides its functions and data.
pub const Types = struct {
    /// The file, with the types that lowering has added.
    file: *const File,
    descriptors: []const Descriptor,
    itabs: []const Itab,
};

pub const Symbols = struct {
    file: *const File,
    /// For each type.
    texts: []const []const u8,
    /// Whether each type has a method set in the file.
    sets: std.DynamicBitSetUnmanaged,

    pub const own_package: gsir.PackageRef = @fromBackingInt(1);

    pub fn init(arena: Allocator, file: *const File) Allocator.Error!Symbols {
        var sets: std.DynamicBitSetUnmanaged = try .initEmpty(arena, file.types.len);
        for (file.method_sets) |set| sets.set(@backingInt(set.type));
        return .{ .file = file, .texts = try gsir.typeTexts(arena, file), .sets = sets };
    }

    pub fn text(symbols: Symbols, t: TypeIndex) []const u8 {
        return symbols.texts[@backingInt(t)];
    }

    /// Two descriptors are equal exactly if their symbols are, in every module.
    pub fn descriptor(symbols: Symbols, arena: Allocator, d: Descriptor) Allocator.Error![:0]const u8 {
        return symbol(arena, switch (d.use) {
            .identity => "type",
            .memory => if (symbols.canLackMethods(d.type)) "layout" else "type",
            .map_group => "group",
        }, symbols.text(d.type));
    }

    pub fn itab(symbols: Symbols, arena: Allocator, i: Itab) Allocator.Error![:0]const u8 {
        // No text of a type has a colon outside of quotes.
        const both = try std.fmt.allocPrint(arena, "{s}:{s}", .{ symbols.text(i.interface), symbols.text(i.type) });
        return symbol(arena, "itab", both);
    }

    fn symbol(arena: Allocator, kind: []const u8, name: []const u8) Allocator.Error![:0]const u8 {
        // Quotes are around tags, and those can have any character, also some
        // that mean something to linkers.
        if (name.len <= 200 and std.mem.findScalar(u8, name, '"') == null) {
            return std.fmt.allocPrintSentinel(arena, "{s}:{s}", .{ kind, name }, 0);
        }
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
        return std.fmt.allocPrintSentinel(arena, "{s}:sha256:{x}", .{ kind, &digest }, 0);
    }

    /// The package whose module alone has the descriptor of `t`: the one that
    /// declares `t`, or the type to which `t` points. Only the file of that
    /// package has the methods. Null if each module that uses `t` has the
    /// descriptor, as for unnamed types, instances and types of functions.
    pub fn owner(symbols: Symbols, t: TypeIndex) ?gsir.PackageRef {
        const named = switch (symbols.file.typ(symbols.pointee(t)).*) {
            .named => |named| named,
            else => return null,
        };
        if (named.package == .none or named.local != 0 or named.args.len > 0) return null;
        return named.package;
    }

    /// Whether `t` has methods that this file does not say. They are there for
    /// the types that can be in an interface, and other modules may know them.
    fn canLackMethods(symbols: Symbols, t: TypeIndex) bool {
        if (symbols.owner(t) != null or symbols.sets.isSet(@backingInt(t))) return false;
        return switch (symbols.file.typ(symbols.pointee(t)).*) {
            .named => |named| named.package != .none,
            .@"struct" => |fields| for (fields) |field| {
                if (field.embedded) break true;
            } else false,
            else => false,
        };
    }

    fn pointee(symbols: Symbols, t: TypeIndex) TypeIndex {
        return switch (symbols.file.typ(t).*) {
            .pointer => |elem| elem,
            else => t,
        };
    }
};
