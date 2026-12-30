//! Makes an object file from a module of MIR.

const std = @import("std");
const gsir = @import("../../gsir/gsir.zig");
const mir = @import("../../mir/mir.zig");
const Descriptors = @import("descriptor.zig").Descriptors;
const function = @import("function.zig");
const llvm = @import("llvm.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// The host if null.
    triple: ?[:0]const u8 = null,
    /// From 0 to 3.
    level: u2 = 0,
};

/// The types that a module of a package uses.
pub const Types = struct {
    file: *const gsir.File,
    /// Those whose descriptors the functions need.
    used: []const gsir.TypeIndex,
};

pub const Error = Allocator.Error || error{Failed};

/// The bytes of the object. If there is an error, `problem` is a text in
/// `arena` that says what is wrong.
pub fn make(arena: Allocator, gpa: Allocator, m: *const mir.Module, types: ?Types, options: Options, problem: *[]const u8) Error![]const u8 {
    const context: *llvm.Context = try .create(gpa);
    defer context.destroy();
    var bad_type: gsir.Problem = .{};
    var bad_function: mir.Problem = .{};
    return generate(context, arena, gpa, m, types, options, &bad_type, &bad_function) catch |err| {
        problem.* = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The writer only fails if there is no memory.
            error.WriteFailed => return error.OutOfMemory,
            error.BadGsir => bad_type.text,
            error.Unsupported => bad_function.text,
            error.Llvm => try std.fmt.allocPrint(arena, "LLVM: {s}", .{context.message}),
        };
        return error.Failed;
    };
}

fn generate(
    context: *llvm.Context,
    arena: Allocator,
    gpa: Allocator,
    m: *const mir.Module,
    types: ?Types,
    options: Options,
    bad_type: *gsir.Problem,
    bad_function: *mir.Problem,
) ![]const u8 {
    var machine: llvm.TargetMachine = try .init(context, .{ .triple = options.triple, .level = if (options.level == 0) .none else .default });
    defer machine.deinit();
    var module: llvm.Module = .init(&machine, "zgo");
    defer module.deinit();
    var descriptors: ?Descriptors = null;
    if (types) |t| {
        // Nothing calls methods through a descriptor before T16, which makes
        // the functions for it.
        descriptors = try .init(arena, module, t.file, .{ .reflection = false, .methods = false }, bad_type);
        for (t.used) |used| _ = try descriptors.?.get(used);
    }
    try function.generate(module, gpa, m, bad_function);
    if (descriptors) |*d| try d.finish();
    try module.verify();
    if (options.level > 0) {
        const passes: [:0]const u8 = switch (options.level) {
            0 => unreachable,
            1 => "default<O1>",
            2 => "default<O2>",
            3 => "default<O3>",
        };
        try module.runPasses(passes);
    }
    var object: std.Io.Writer.Allocating = .init(arena);
    try module.writeObject(&object.writer);
    return object.written();
}
