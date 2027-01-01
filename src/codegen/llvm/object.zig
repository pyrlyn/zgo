//! Makes an object file from a module of MIR.

const std = @import("std");
const gsir = @import("../../gsir/gsir.zig");
const mir = @import("../../mir/mir.zig");
const debugging = @import("debug.zig");
const Descriptors = @import("descriptor.zig").Descriptors;
const Types = @import("../../lower/symbol.zig").Types;
const function = @import("function.zig");
const llvm = @import("llvm.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// The host if null.
    triple: ?[:0]const u8 = null,
    /// From 0 to 3.
    level: u2 = 0,
    /// Of the module. No other module of the program has it, if this one has `directories`.
    name: []const u8 = "",
    /// Null for no information about lines.
    directories: ?*const debugging.Directories = null,
    /// Everything that debuggers can use.
    debug: bool = false,
    /// Check the address of each access to memory. Only the runtime of `-rcdebug` can do that.
    checks: bool = false,
    /// Write what only reflection reads in the descriptors of types.
    reflection: bool = false,
};

pub const Object = struct {
    bytes: []const u8,
    /// Those with calls that a stack trace shows.
    functions: []const debugging.Numbered = &.{},
    /// The files of the module.
    paths: []const []const u8 = &.{},
};

pub const Error = Allocator.Error || error{Failed};

/// If there is an error, `problem` is a text in
/// `arena` that says what is wrong.
pub fn make(arena: Allocator, gpa: Allocator, m: *const mir.Module, types: ?Types, options: Options, problem: *[]const u8) Error!Object {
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
) !Object {
    var machine: llvm.TargetMachine = try .init(context, .{ .triple = options.triple, .level = if (options.level == 0) .none else .default });
    defer machine.deinit();
    var module: llvm.Module = .init(&machine, "zgo");
    defer module.deinit();
    var descriptors: ?Descriptors = null;
    if (types) |t| {
        descriptors = try .init(arena, module, t.file, .{ .reflection = options.reflection }, bad_type);
        for (t.descriptors) |used| _ = try descriptors.?.get(used);
        for (t.itabs) |itab| try descriptors.?.addItab(itab);
    }
    var debug: ?debugging.Debug = if (options.directories) |directories| try .init(arena, module, m, directories, .{
        .is_optimized = options.level > 0,
        .lines_only = !options.debug,
    }) else null;
    defer if (debug) |*d| d.deinit();
    if (debug) |*d| if (descriptors) |*all| if (options.debug) {
        d.types = .{ .arena = arena, .b = d.b, .file = all.file, .layouts = &all.layouts, .names = &all.names, .files = d.files };
    };
    try function.generate(module, gpa, m, if (debug) |*d| d else null, options.checks, bad_function);
    if (debug) |*d| if (d.types) |*all| try all.globals(module);
    if (debug) |*d| d.b.finish();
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
    const functions = if (debug) |*d| try d.numberCalls(module, options.name) else &.{};
    var object: std.Io.Writer.Allocating = .init(arena);
    try module.writeObject(&object.writer);
    return .{ .bytes = object.written(), .functions = functions, .paths = if (debug) |d| d.paths else &.{} };
}
