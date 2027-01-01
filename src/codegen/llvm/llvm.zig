//! Typed wrapper around the LLVM C API in `c.zig`.
//!
//! Every type with a `deinit` owns an LLVM handle. Release them in reverse
//! order: builders and modules, then the target machine, then the context.
//!
//! When LLVM rejects something, the call returns `error.Llvm` and
//! `Context.message` holds LLVM's explanation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const c = @import("c.zig");

pub const BasicBlock = c.BasicBlock;
pub const Metadata = c.Metadata;
pub const Type = c.Type;
pub const Value = c.Value;

pub const Error = error{Llvm};

/// The version of the LLVM library that this process runs with.
pub fn version() std.SemanticVersion {
    var major: c_uint = undefined;
    var minor: c_uint = undefined;
    var patch: c_uint = undefined;
    c.LLVMGetVersion(&major, &minor, &patch);
    return .{ .major = major, .minor = minor, .patch = patch };
}

/// One per worker thread: an LLVM context must not be shared between threads.
pub const Context = struct {
    gpa: Allocator,
    handle: *c.Context,
    /// Why the last call that returned `error.Llvm` failed.
    message: []const u8 = "",
    /// LLVM reported an error through the diagnostic handler.
    failed: bool = false,

    /// The context lives on the heap because LLVM keeps a pointer to it.
    pub fn create(gpa: Allocator) Allocator.Error!*Context {
        const context = try gpa.create(Context);
        context.* = .{ .gpa = gpa, .handle = c.LLVMContextCreate() };
        // Without a handler, LLVM ends the process on an error diagnostic.
        c.LLVMContextSetDiagnosticHandler(context.handle, onDiagnostic, context);
        return context;
    }

    pub fn destroy(context: *Context) void {
        c.LLVMContextDispose(context.handle);
        context.gpa.free(context.message);
        context.gpa.destroy(context);
    }

    pub fn intType(context: *Context, bits: u16) *Type {
        return c.LLVMIntTypeInContext(context.handle, bits);
    }

    pub fn floatType(context: *Context) *Type {
        return c.LLVMFloatTypeInContext(context.handle);
    }

    pub fn doubleType(context: *Context) *Type {
        return c.LLVMDoubleTypeInContext(context.handle);
    }

    pub fn voidType(context: *Context) *Type {
        return c.LLVMVoidTypeInContext(context.handle);
    }

    /// A struct as C lays it out.
    pub fn structType(context: *Context, elements: []const *Type) *Type {
        return c.LLVMStructTypeInContext(context.handle, elements.ptr, @intCast(elements.len), 0);
    }

    pub fn location(context: *Context, line: u32, column: u32, scope: *Metadata, inlined_at: ?Location) Location {
        return .{ .handle = c.LLVMDIBuilderCreateDebugLocation(context.handle, line, column, scope, if (inlined_at) |at| at.handle else null) };
    }

    /// Promises something about a function. The caller has to know that it
    /// holds, because LLVM relies on it.
    pub fn promise(context: *Context, function: *Value, what: enum { nounwind, noreturn, cold, @"noinline", alwaysinline }) void {
        const name = @tagName(what);
        const kind = c.LLVMGetEnumAttributeKindForName(name.ptr, name.len);
        c.LLVMAddAttributeAtIndex(function, c.attribute_function, c.LLVMCreateEnumAttribute(context.handle, kind, 0));
    }

    /// Sets an option for the code of a function.
    pub fn setOption(context: *Context, function: *Value, name: []const u8, value: []const u8) void {
        c.LLVMAddAttributeAtIndex(function, c.attribute_function, c.LLVMCreateStringAttribute(context.handle, name.ptr, @intCast(name.len), value.ptr, @intCast(value.len)));
    }

    /// Keeps LLVM from making one call of this one and others like it, or from replacing the
    /// call with the code of the function.
    pub fn restrict(context: *Context, call: *Value, what: enum { nomerge, @"noinline" }) void {
        const name = @tagName(what);
        const kind = c.LLVMGetEnumAttributeKindForName(name.ptr, name.len);
        c.LLVMAddCallSiteAttribute(call, c.attribute_function, c.LLVMCreateEnumAttribute(context.handle, kind, 0));
    }

    pub fn pointerType(context: *Context) *Type {
        return c.LLVMPointerTypeInContext(context.handle, 0);
    }

    /// A struct without padding between its elements.
    pub fn packedType(context: *Context, elements: []const *Type) *Type {
        return c.LLVMStructTypeInContext(context.handle, elements.ptr, @intCast(elements.len), 1);
    }

    /// A value of `packedType`.
    pub fn constPacked(context: *Context, elements: []const *Value) *Value {
        return c.LLVMConstStructInContext(context.handle, elements.ptr, @intCast(elements.len), 1);
    }

    pub fn constBytes(context: *Context, bytes: []const u8) *Value {
        return c.LLVMConstStringInContext2(context.handle, bytes.ptr, bytes.len, 1);
    }

    /// The address of a byte of `global`.
    pub fn constOffset(context: *Context, global: *Value, offset: u64) *Value {
        const index = constInt(context.intType(64), offset);
        return c.LLVMConstInBoundsGEP2(context.intType(8), global, &.{index}, 1);
    }

    fn onDiagnostic(info: *c.DiagnosticInfo, userdata: ?*anyopaque) callconv(.c) void {
        if (c.LLVMGetDiagInfoSeverity(info) != .@"error") return;
        const context: *Context = @ptrCast(@alignCast(userdata.?));
        // The first error is the cause; later ones tend to follow from it.
        if (context.failed) return;
        context.failed = true;
        const text = c.LLVMGetDiagInfoDescription(info);
        defer c.LLVMDisposeMessage(text);
        context.setMessage(std.mem.span(text));
    }

    fn setMessage(context: *Context, text: []const u8) void {
        context.gpa.free(context.message);
        // Losing the text is better than hiding LLVM's error behind another.
        context.message = context.gpa.dupe(u8, std.mem.trimEnd(u8, text, "\n")) catch "";
    }

    /// Records and releases a message that LLVM allocated.
    fn fail(context: *Context, text: ?[*:0]u8) Error {
        context.failed = false;
        if (text) |t| {
            defer c.LLVMDisposeMessage(t);
            context.setMessage(std.mem.span(t));
        } else context.setMessage("LLVM gave no reason");
        return error.Llvm;
    }

    /// Fails if the diagnostic handler saw an error since the last check.
    fn checkDiagnostics(context: *Context) Error!void {
        defer context.failed = false;
        if (context.failed) return error.Llvm;
    }
};

pub const TargetMachine = struct {
    context: *Context,
    handle: *c.TargetMachine,
    triple: [:0]const u8,

    pub const Options = struct {
        /// Null selects the host.
        triple: ?[:0]const u8 = null,
        cpu: [:0]const u8 = "generic",
        features: [:0]const u8 = "",
        level: c.CodeGenOptLevel = .default,
    };

    pub fn init(context: *Context, options: Options) (Allocator.Error || Error)!TargetMachine {
        initializeTargets();

        const triple = if (options.triple) |t| try context.gpa.dupeSentinel(u8, t, 0) else host: {
            const t = c.LLVMGetDefaultTargetTriple();
            defer c.LLVMDisposeMessage(t);
            break :host try context.gpa.dupeSentinel(u8, std.mem.span(t), 0);
        };
        errdefer context.gpa.free(triple);

        var target: ?*c.Target = null;
        var message: ?[*:0]u8 = null;
        if (c.LLVMGetTargetFromTriple(triple, &target, &message) != 0) return context.fail(message);

        // macOS and Linux both produce position-independent executables.
        const handle = c.LLVMCreateTargetMachine(target.?, triple, options.cpu, options.features, options.level, .pic, .default) orelse {
            context.setMessage("the target does not support code generation");
            return error.Llvm;
        };
        return .{ .context = context, .handle = handle, .triple = triple };
    }

    pub fn deinit(machine: *TargetMachine) void {
        c.LLVMDisposeTargetMachine(machine.handle);
        machine.context.gpa.free(machine.triple);
        machine.* = undefined;
    }

    /// Registers the architectures that zgo supports. Repeating it is harmless.
    fn initializeTargets() void {
        c.LLVMInitializeAArch64TargetInfo();
        c.LLVMInitializeAArch64Target();
        c.LLVMInitializeAArch64TargetMC();
        c.LLVMInitializeAArch64AsmParser();
        c.LLVMInitializeAArch64AsmPrinter();
        c.LLVMInitializeX86TargetInfo();
        c.LLVMInitializeX86Target();
        c.LLVMInitializeX86TargetMC();
        c.LLVMInitializeX86AsmParser();
        c.LLVMInitializeX86AsmPrinter();
    }
};

pub const Module = struct {
    context: *Context,
    machine: *const TargetMachine,
    handle: *c.Module,

    /// The target is fixed up front because alignments depend on its layout.
    pub fn init(machine: *const TargetMachine, name: [:0]const u8) Module {
        const handle = c.LLVMModuleCreateWithNameInContext(name, machine.context.handle);
        c.LLVMSetTarget(handle, machine.triple);
        const layout = c.LLVMCreateTargetDataLayout(machine.handle);
        defer c.LLVMDisposeTargetData(layout);
        c.LLVMSetModuleDataLayout(handle, layout);
        return .{ .context = machine.context, .machine = machine, .handle = handle };
    }

    pub fn deinit(module: *Module) void {
        c.LLVMDisposeModule(module.handle);
        module.* = undefined;
    }

    /// LLVM would give a second function of the name another one.
    pub fn addFunction(module: Module, name: [:0]const u8, function_type: *Type) *Value {
        std.debug.assert(c.LLVMGetNamedFunction(module.handle, name) == null);
        return c.LLVMAddFunction(module.handle, name, function_type);
    }

    pub fn findFunction(module: Module, name: [:0]const u8) ?*Value {
        return c.LLVMGetNamedFunction(module.handle, name);
    }

    /// Adds constant bytes. Equal ones can get one address.
    pub fn addBytes(module: Module, bytes: []const u8) *Value {
        const context = module.context;
        const global = c.LLVMAddGlobal(module.handle, arrayType(context.intType(8), bytes.len), "");
        c.LLVMSetInitializer(global, context.constBytes(bytes));
        c.LLVMSetGlobalConstant(global, 1);
        c.LLVMSetLinkage(global, .private);
        c.LLVMSetUnnamedAddress(global, .global);
        c.LLVMSetAlignment(global, 1);
        return global;
    }

    /// Adds a constant that other modules can have too. All of them are equal,
    /// and the linker keeps one. It has no value before `setInitializer`.
    pub fn addShared(module: Module, name: [:0]const u8, value_type: *Type, alignment: u32) *Value {
        const global = module.addConstant(name, value_type, alignment);
        module.share(global, name);
        return global;
    }

    /// Lets other modules define the function or variable too. All of the
    /// definitions are equal, and the linker keeps one.
    pub fn share(module: Module, global: *Value, name: [:0]const u8) void {
        c.LLVMSetLinkage(global, .link_once_odr);
        // ELF linkers drop a duplicate only if it is in a comdat. Mach-O has
        // none, and its linkers drop weak definitions.
        if (std.mem.find(u8, module.machine.triple, "-apple-") == null) {
            c.LLVMSetComdat(global, c.LLVMGetOrInsertComdat(module.handle, name));
        }
    }

    /// The variant of an intrinsic function for the types.
    pub fn intrinsic(module: Module, name: []const u8, types: []const *Type) *Value {
        const id = c.LLVMLookupIntrinsicID(name.ptr, name.len);
        std.debug.assert(id != 0);
        return c.LLVMGetIntrinsicDeclaration(module.handle, id, types.ptr, types.len);
    }

    pub const Layout = struct { size: u64, alignment: u32 };

    pub fn layoutOf(module: Module, t: *Type) Layout {
        const layout = c.LLVMGetModuleDataLayout(module.handle);
        return .{ .size = c.LLVMABISizeOfType(layout, t), .alignment = c.LLVMABIAlignmentOfType(layout, t) };
    }

    /// A constant without a value that no other module defines.
    pub fn addConstant(module: Module, name: [:0]const u8, value_type: *Type, alignment: u32) *Value {
        const global = c.LLVMAddGlobal(module.handle, value_type, name);
        c.LLVMSetGlobalConstant(global, 1);
        c.LLVMSetVisibility(global, .hidden);
        c.LLVMSetAlignment(global, alignment);
        return global;
    }

    /// A variable without a value that other modules of the program can use.
    pub fn addVariable(module: Module, name: [:0]const u8, value_type: *Type, alignment: u32) *Value {
        const global = module.addConstant(name, value_type, alignment);
        c.LLVMSetGlobalConstant(global, 0);
        return global;
    }

    /// A variable that is in the module already.
    pub fn find(module: Module, name: [:0]const u8) ?*Value {
        return c.LLVMGetNamedGlobal(module.handle, name);
    }

    /// The address of a variable, which another module can have.
    pub fn external(module: Module, name: [:0]const u8) *Value {
        return module.find(name) orelse
            c.LLVMAddGlobal(module.handle, module.context.intType(8), name);
    }

    /// The address of a function, which another module can have.
    pub fn externalFunction(module: Module, name: [:0]const u8) *Value {
        return c.LLVMGetNamedFunction(module.handle, name) orelse
            module.addFunction(name, functionType(module.context.voidType(), &.{}));
    }

    pub fn functions(module: Module) Functions {
        return .{ .following = c.LLVMGetFirstFunction(module.handle) };
    }

    pub const Functions = struct {
        following: ?*Value,

        pub fn next(all: *Functions) ?*Value {
            const function = all.following orelse return null;
            all.following = c.LLVMGetNextFunction(function);
            return function;
        }
    };

    pub fn verify(module: Module) Error!void {
        var message: ?[*:0]u8 = null;
        if (c.LLVMVerifyModule(module.handle, .return_status, &message) != 0) return module.context.fail(message);
        // LLVM allocates an empty message even for a valid module.
        if (message) |text| c.LLVMDisposeMessage(text);
    }

    /// Runs a pass pipeline in the syntax of `opt -passes`, such as `default<O2>`.
    pub fn runPasses(module: Module, passes: [:0]const u8) Error!void {
        // Passes and code generation may crash on invalid IR.
        try module.verify();
        module.context.failed = false;
        const options = c.LLVMCreatePassBuilderOptions();
        defer c.LLVMDisposePassBuilderOptions(options);
        if (c.LLVMRunPasses(module.handle, passes, module.machine.handle, options)) |err| {
            module.context.failed = false;
            const text = c.LLVMGetErrorMessage(err);
            defer c.LLVMDisposeErrorMessage(text);
            module.context.setMessage(std.mem.span(text));
            return error.Llvm;
        }
        try module.context.checkDiagnostics();
    }

    /// Writes an object file. Code generation changes the module, so write
    /// its text or bitcode first.
    pub fn writeObject(module: Module, writer: *Writer) (Writer.Error || Error)!void {
        try module.verify();
        module.context.failed = false;
        var message: ?[*:0]u8 = null;
        var buffer: ?*c.MemoryBuffer = null;
        const status = c.LLVMTargetMachineEmitToMemoryBuffer(module.machine.handle, module.handle, .object, &message, &buffer);
        defer if (buffer) |b| c.LLVMDisposeMemoryBuffer(b);
        if (status != 0) return module.context.fail(message);
        // Errors in inline assembly arrive only as diagnostics.
        try module.context.checkDiagnostics();
        try writer.writeAll(contents(buffer.?));
    }

    pub fn writeBitcode(module: Module, writer: *Writer) (Writer.Error || Error)!void {
        try module.verify();
        const buffer = c.LLVMWriteBitcodeToMemoryBuffer(module.handle);
        defer c.LLVMDisposeMemoryBuffer(buffer);
        try writer.writeAll(contents(buffer));
    }

    /// Writes textual IR. This also works for an invalid module.
    pub fn writeText(module: Module, writer: *Writer) Writer.Error!void {
        const text = c.LLVMPrintModuleToString(module.handle);
        defer c.LLVMDisposeMessage(text);
        try writer.writeAll(std.mem.span(text));
    }

    fn contents(buffer: *c.MemoryBuffer) []const u8 {
        return c.LLVMGetBufferStart(buffer)[0..c.LLVMGetBufferSize(buffer)];
    }
};

/// Where code comes from.
pub const Location = struct {
    handle: *Metadata,

    pub fn line(l: Location) u32 {
        return c.LLVMDILocationGetLine(l.handle);
    }

    pub fn column(l: Location) u32 {
        return c.LLVMDILocationGetColumn(l.handle);
    }

    pub fn scope(l: Location) *Metadata {
        return c.LLVMDILocationGetScope(l.handle);
    }

    /// The call that has been replaced by the code.
    pub fn inlinedAt(l: Location) ?Location {
        return .{ .handle = c.LLVMDILocationGetInlinedAt(l.handle) orelse return null };
    }
};

/// The function that the unwinder asks where `function` has landing pads.
pub fn setPersonality(function: *Value, personality: *Value) void {
    c.LLVMSetPersonalityFn(function, personality);
}

pub fn locationOf(instruction: *Value) ?Location {
    return .{ .handle = c.LLVMInstructionGetDebugLoc(instruction) orelse return null };
}

/// Keeps LLVM from making a jump of a call, also after it has inlined the function that
/// makes it. An invoke is never a jump.
pub fn setNoTail(call: *Value) void {
    if (c.LLVMIsACallInst(call)) |real| c.LLVMSetTailCallKind(real, .no_tail);
}

pub fn setLocation(instruction: *Value, location: Location) void {
    c.LLVMInstructionSetDebugLoc(instruction, location.handle);
}

/// The name of a function, which LLVM owns.
pub fn nameOf(function: *Value) []const u8 {
    var len: usize = undefined;
    return c.LLVMGetValueName2(function, &len)[0..len];
}

/// The calls in a function, except those of intrinsic functions.
pub fn callsIn(function: *Value) Calls {
    const block = c.LLVMGetFirstBasicBlock(function);
    return .{ .block = block, .instruction = if (block) |b| c.LLVMGetFirstInstruction(b) else null };
}

pub const Calls = struct {
    block: ?*BasicBlock,
    instruction: ?*Value,

    pub fn next(calls: *Calls) ?*Value {
        while (calls.block) |block| {
            const instruction = calls.instruction orelse {
                calls.block = c.LLVMGetNextBasicBlock(block);
                calls.instruction = if (calls.block) |b| c.LLVMGetFirstInstruction(b) else null;
                continue;
            };
            calls.instruction = c.LLVMGetNextInstruction(instruction);
            const call = c.LLVMIsACallInst(instruction) orelse c.LLVMIsAInvokeInst(instruction) orelse continue;
            const called = c.LLVMIsAFunction(c.LLVMGetCalledValue(call));
            if (called == null or c.LLVMGetIntrinsicID(called.?) == 0) return call;
        }
        return null;
    }
};

/// Makes debug information.
pub const DebugBuilder = struct {
    module: Module,
    handle: *c.DebugBuilder,
    options: Options,

    pub const Options = struct {
        is_optimized: bool,
        /// Without what only debuggers need.
        lines_only: bool,
    };

    pub fn init(module: Module, options: Options) DebugBuilder {
        // The version of LLVM's own format is the one of its headers.
        const flags = [_]struct { []const u8, u32 }{ .{ "Dwarf Version", 4 }, .{ "Debug Info Version", 3 } };
        for (flags) |flag| {
            const value = c.LLVMValueAsMetadata(constInt(module.context.intType(32), flag[1]));
            c.LLVMAddModuleFlag(module.handle, .warning, flag[0].ptr, flag[0].len, value);
        }
        return .{ .module = module, .handle = c.LLVMCreateDIBuilder(module.handle), .options = options };
    }

    /// The module is only valid after this, which is for after its last function.
    pub fn finish(b: DebugBuilder) void {
        c.LLVMDIBuilderFinalize(b.handle);
    }

    pub fn deinit(b: *DebugBuilder) void {
        c.LLVMDisposeDIBuilder(b.handle);
        b.* = undefined;
    }

    /// One for each module.
    pub fn compileUnit(b: DebugBuilder, of: *Metadata, producer: []const u8) void {
        const none = "";
        const kind: c.DebugKind = if (b.options.lines_only) .lines else .full;
        // LLDB does not know Go, and skips the functions of a unit in a language
        // that it does not know. The compiler of Zig does the same.
        const language: c.DebugLanguage = .c99;
        const split_inlining = 1;
        _ = c.LLVMDIBuilderCreateCompileUnit(b.handle, language, of, producer.ptr, producer.len, @intFromBool(b.options.is_optimized), none, 0, 0, none, 0, kind, 0, split_inlining, 0, none, 0, none, 0);
    }

    pub fn file(b: DebugBuilder, name: []const u8, directory: []const u8) *Metadata {
        return c.LLVMDIBuilderCreateFile(b.handle, name.ptr, name.len, directory.ptr, directory.len);
    }

    /// Of a function whose parameters are not known.
    pub fn functionType(b: DebugBuilder, of: *Metadata) *Metadata {
        return c.LLVMDIBuilderCreateSubroutineType(b.handle, of, &.{null}, 1, .{});
    }

    pub const Function = struct {
        name: []const u8,
        file: *Metadata,
        line: u32,
        type: *Metadata,
        is_local: bool,
        /// The compiler has added it.
        is_artificial: bool,
    };

    /// Describes `value`, which has code. The result is the scope of its code.
    pub fn function(b: DebugBuilder, value: *Value, f: Function) *Metadata {
        const flags: c.DebugFlags = .{ .artificial = f.is_artificial };
        const result = c.LLVMDIBuilderCreateFunction(b.handle, f.file, f.name.ptr, f.name.len, "", 0, f.file, f.line, f.type, @intFromBool(f.is_local), 1, f.line, flags, @intFromBool(b.options.is_optimized));
        c.LLVMSetSubprogram(value, result);
        return result;
    }

    /// The code in a part of `scope`.
    pub fn block(b: DebugBuilder, scope: *Metadata, of: *Metadata, line: u32, column: u32) *Metadata {
        return c.LLVMDIBuilderCreateLexicalBlock(b.handle, scope, of, line, column);
    }

    pub const Variable = struct {
        name: []const u8,
        file: *Metadata,
        line: u32,
        type: *Metadata,
    };

    /// Says that `memory` has the variable, or its address, in the function
    /// whose first block is `entry`. `parameter` starts at 1 and is 0 for others.
    pub fn local(b: DebugBuilder, scope: *Metadata, v: Variable, parameter: u32, memory: *Value, is_address: bool, entry: *BasicBlock) void {
        const variable = if (parameter > 0)
            c.LLVMDIBuilderCreateParameterVariable(b.handle, scope, v.name.ptr, v.name.len, parameter, v.file, v.line, v.type, 0, .{})
        else
            c.LLVMDIBuilderCreateAutoVariable(b.handle, scope, v.name.ptr, v.name.len, v.file, v.line, v.type, 0, .{}, 0);
        const dereference = [_]u64{0x06}; // DW_OP_deref
        const expression = c.LLVMDIBuilderCreateExpression(b.handle, &dereference, @intFromBool(is_address));
        const location = b.module.context.location(v.line, 0, scope, null);
        _ = c.LLVMDIBuilderInsertDeclareRecordAtEnd(b.handle, memory, variable, expression, location.handle, entry);
    }

    /// Describes `value`, a global variable of the module. It has no name of a
    /// symbol, because GDB would know the variable only by that.
    pub fn global(b: DebugBuilder, value: *Value, v: Variable) void {
        const expression = c.LLVMDIBuilderCreateExpression(b.handle, &[0]u64{}, 0);
        const description = c.LLVMDIBuilderCreateGlobalVariableExpression(b.handle, v.file, v.name.ptr, v.name.len, v.name.ptr, 0, v.file, v.line, v.type, 0, expression, null, 0);
        c.LLVMGlobalSetMetadata(value, 0, description); // "dbg"
    }

    pub const Encoding = c.DebugEncoding;

    pub fn basicType(b: DebugBuilder, name: []const u8, size: u64, encoding: Encoding) *Metadata {
        return c.LLVMDIBuilderCreateBasicType(b.handle, name.ptr, name.len, size * 8, encoding, .{});
    }

    /// Null is for a pointer to anything.
    pub fn pointerTo(b: DebugBuilder, elem: ?*Metadata) *Metadata {
        return c.LLVMDIBuilderCreatePointerType(b.handle, elem, 64, 0, 0, "", 0);
    }

    pub fn arrayOf(b: DebugBuilder, elem: *Metadata, len: u64, size: u64) *Metadata {
        const range = c.LLVMDIBuilderGetOrCreateSubrange(b.handle, 0, @intCast(len));
        return c.LLVMDIBuilderCreateArrayType(b.handle, size * 8, 0, elem, &.{range}, 1);
    }

    /// Another name for a type.
    pub fn nameFor(b: DebugBuilder, of: *Metadata, name: []const u8, place: Place) *Metadata {
        return c.LLVMDIBuilderCreateTypedef(b.handle, of, name.ptr, name.len, place.file, place.line, place.file, 0);
    }

    pub const Place = struct { file: *Metadata, line: u32 = 0 };
    pub const Field = struct { name: []const u8, type: *Metadata, size: u64, offset: u64 };

    pub fn structType(b: DebugBuilder, arena: Allocator, name: []const u8, place: Place, size: u64, fields: []const Field) Allocator.Error!*Metadata {
        const members = try arena.alloc(*Metadata, fields.len);
        for (fields, members) |f, *member| {
            member.* = c.LLVMDIBuilderCreateMemberType(b.handle, place.file, f.name.ptr, f.name.len, place.file, place.line, f.size * 8, 0, f.offset * 8, .{}, f.type);
        }
        return c.LLVMDIBuilderCreateStructType(b.handle, place.file, name.ptr, name.len, place.file, place.line, size * 8, 0, .{}, null, members.ptr, @intCast(members.len), 0, null, "", 0);
    }

    /// Stands for a type that is not finished. It has to be replaced.
    pub fn unfinishedType(b: DebugBuilder, name: []const u8, place: Place) *Metadata {
        const structure = 0x13; // DW_TAG_structure_type
        return c.LLVMDIBuilderCreateReplaceableCompositeType(b.handle, structure, name.ptr, name.len, place.file, place.file, place.line, 0, 0, 0, .{}, "", 0);
    }

    pub fn replace(unfinished: *Metadata, by: *Metadata) void {
        c.LLVMMetadataReplaceAllUsesWith(unfinished, by);
    }

    /// The code in `scope` that is from this file and has the discriminator.
    pub fn fileScope(b: DebugBuilder, scope: *Metadata, of: *Metadata, discriminator: u32) *Metadata {
        return c.LLVMDIBuilderCreateLexicalBlockFile(b.handle, scope, of, discriminator);
    }
};

pub const Builder = struct {
    context: *Context,
    handle: *c.Builder,

    pub fn init(context: *Context) Builder {
        return .{ .context = context, .handle = c.LLVMCreateBuilderInContext(context.handle) };
    }

    pub fn deinit(builder: *Builder) void {
        c.LLVMDisposeBuilder(builder.handle);
        builder.* = undefined;
    }

    /// Where the code that is added from now on comes from.
    pub fn setLocation(builder: Builder, location: Location) void {
        c.LLVMSetCurrentDebugLocation2(builder.handle, location.handle);
    }

    /// Adds a block to `function` and continues building at its end.
    pub fn startBlock(builder: Builder, function: *Value, name: [:0]const u8) *BasicBlock {
        const block = builder.addBlock(function, name);
        builder.moveTo(block);
        return block;
    }

    pub fn addBlock(builder: Builder, function: *Value, name: [:0]const u8) *BasicBlock {
        return c.LLVMAppendBasicBlockInContext(builder.context.handle, function, name);
    }

    /// Continues building at the end of `block`.
    pub fn moveTo(builder: Builder, block: *BasicBlock) void {
        c.LLVMPositionBuilderAtEnd(builder.handle, block);
    }

    pub fn currentBlock(builder: Builder) *BasicBlock {
        return c.LLVMGetInsertBlock(builder.handle);
    }

    pub fn br(builder: Builder, to: *BasicBlock) void {
        _ = c.LLVMBuildBr(builder.handle, to);
    }

    pub fn condBr(builder: Builder, condition: *Value, then: *BasicBlock, otherwise: *BasicBlock) void {
        _ = c.LLVMBuildCondBr(builder.handle, condition, then, otherwise);
    }

    pub fn @"switch"(builder: Builder, value: *Value, default: *BasicBlock, values: []const *Value, blocks: []const *BasicBlock) void {
        const instruction = c.LLVMBuildSwitch(builder.handle, value, default, @intCast(values.len));
        for (values, blocks) |v, block| c.LLVMAddCase(instruction, v, block);
    }

    pub fn @"unreachable"(builder: Builder) void {
        _ = c.LLVMBuildUnreachable(builder.handle);
    }

    /// Has no values before `addIncoming`.
    pub fn phi(builder: Builder, value_type: *Type) *Value {
        return c.LLVMBuildPhi(builder.handle, value_type, "");
    }

    /// Calls a function of the module with its calling convention.
    pub fn call(builder: Builder, function: *Value, args: []const *Value) *Value {
        return builder.callAddress(.of(function), args);
    }

    /// Calls the code at an address, which has to be a function like that.
    pub fn callAddress(builder: Builder, callee: Callee, args: []const *Value) *Value {
        const result = c.LLVMBuildCall2(builder.handle, callee.type, callee.address, args.ptr, @intCast(args.len), "");
        c.LLVMSetInstructionCallConv(result, callee.convention);
        return result;
    }

    pub const Callee = struct {
        type: *Type,
        address: *Value,
        convention: c.CallConv,

        /// A function of the module.
        pub fn of(function: *Value) Callee {
            return .{ .type = c.LLVMGlobalGetValueType(function), .address = function, .convention = c.LLVMGetFunctionCallConv(function) };
        }
    };

    /// Ends a block with a call. `unwind` starts with a landing pad.
    pub fn invoke(builder: Builder, callee: Callee, args: []const *Value, then: *BasicBlock, unwind: *BasicBlock) *Value {
        const result = c.LLVMBuildInvoke2(builder.handle, callee.type, callee.address, args.ptr, @intCast(args.len), then, unwind, "");
        c.LLVMSetInstructionCallConv(result, callee.convention);
        return result;
    }

    /// Has to come after the phis of a block. It catches nothing, so unwinding has to go on.
    pub fn landingPad(builder: Builder, result_type: *Type) *Value {
        const result = c.LLVMBuildLandingPad(builder.handle, result_type, null, 0, "");
        c.LLVMSetCleanup(result, 1);
        return result;
    }

    /// Goes on with the value of a landing pad.
    pub fn @"resume"(builder: Builder, exception: *Value) void {
        _ = c.LLVMBuildResume(builder.handle, exception);
    }

    pub fn binary(builder: Builder, opcode: c.Opcode, a: *Value, b: *Value) *Value {
        return c.LLVMBuildBinOp(builder.handle, opcode, a, b, "");
    }

    pub fn fneg(builder: Builder, a: *Value) *Value {
        return c.LLVMBuildFNeg(builder.handle, a, "");
    }

    pub fn cast(builder: Builder, opcode: c.Opcode, a: *Value, to: *Type) *Value {
        return c.LLVMBuildCast(builder.handle, opcode, a, to, "");
    }

    pub fn icmp(builder: Builder, predicate: c.IntPredicate, a: *Value, b: *Value) *Value {
        return c.LLVMBuildICmp(builder.handle, predicate, a, b, "");
    }

    pub fn fcmp(builder: Builder, predicate: c.RealPredicate, a: *Value, b: *Value) *Value {
        return c.LLVMBuildFCmp(builder.handle, predicate, a, b, "");
    }

    pub fn select(builder: Builder, condition: *Value, then: *Value, otherwise: *Value) *Value {
        return c.LLVMBuildSelect(builder.handle, condition, then, otherwise, "");
    }

    pub fn extract(builder: Builder, aggregate: *Value, index: u32) *Value {
        return c.LLVMBuildExtractValue(builder.handle, aggregate, index, "");
    }

    pub fn insert(builder: Builder, aggregate: *Value, part: *Value, index: u32) *Value {
        return c.LLVMBuildInsertValue(builder.handle, aggregate, part, index, "");
    }

    /// A value of an aggregate type.
    pub fn make(builder: Builder, aggregate_type: *Type, parts: []const *Value) *Value {
        var result = c.LLVMGetPoison(aggregate_type);
        for (parts, 0..) |part, i| result = builder.insert(result, part, @intCast(i));
        return result;
    }

    pub fn ret(builder: Builder, value: *Value) void {
        _ = c.LLVMBuildRet(builder.handle, value);
    }

    pub fn retVoid(builder: Builder) void {
        _ = c.LLVMBuildRetVoid(builder.handle);
    }

    pub fn alloca(builder: Builder, value_type: *Type, name: [:0]const u8) *Value {
        return c.LLVMBuildAlloca(builder.handle, value_type, name);
    }

    /// The address `bytes` behind `pointer`, which does not have to be in the
    /// same object.
    pub fn offset(builder: Builder, i8_type: *Type, pointer: *Value, bytes: *Value) *Value {
        return c.LLVMBuildGEP2(builder.handle, i8_type, pointer, &.{bytes}, 1, "");
    }

    /// The address of a part of a struct or an array.
    pub fn partAddress(builder: Builder, i32_type: *Type, aggregate_type: *Type, pointer: *Value, index: u32) *Value {
        return c.LLVMBuildGEP2(builder.handle, aggregate_type, pointer, &.{ constInt(i32_type, 0), constInt(i32_type, index) }, 2, "");
    }

    /// The memory of the two values is the same or does not overlap.
    pub fn copy(builder: Builder, to: *Value, from: *Value, layout: Module.Layout, size: *Value) void {
        _ = c.LLVMBuildMemCpy(builder.handle, to, layout.alignment, from, layout.alignment, size);
    }

    pub fn load(builder: Builder, value_type: *Type, pointer: *Value, name: [:0]const u8) *Value {
        return c.LLVMBuildLoad2(builder.handle, value_type, pointer, name);
    }

    /// Reads what other threads can change at any time.
    pub fn loadAtomic(builder: Builder, value_type: *Type, pointer: *Value, ordering: c.AtomicOrdering) *Value {
        const value = builder.load(value_type, pointer, "");
        c.LLVMSetOrdering(value, ordering);
        return value;
    }

    /// Replaces a value in memory, in one order that all threads see, and returns the old one.
    pub fn change(builder: Builder, op: c.AtomicRMWBinOp, pointer: *Value, value: *Value) *Value {
        return c.LLVMBuildAtomicRMW(builder.handle, op, pointer, value, .seq_cst, 0);
    }

    /// The same if the old value is `expected`. Returns whether it is.
    pub fn compareAndSwap(builder: Builder, pointer: *Value, expected: *Value, new: *Value) *Value {
        return builder.extract(c.LLVMBuildAtomicCmpXchg(builder.handle, pointer, expected, new, .seq_cst, .seq_cst, 0), 1);
    }

    /// In one order with `change`.
    pub fn storeAtomic(builder: Builder, value: *Value, pointer: *Value) void {
        c.LLVMSetOrdering(c.LLVMBuildStore(builder.handle, value, pointer), .seq_cst);
    }

    pub fn store(builder: Builder, value: *Value, pointer: *Value) void {
        _ = c.LLVMBuildStore(builder.handle, value, pointer);
    }
};

pub fn functionType(return_type: *Type, params: []const *Type) *Type {
    return c.LLVMFunctionType(return_type, params.ptr, @intCast(params.len), 0);
}

pub fn arrayType(element: *Type, count: u64) *Type {
    return c.LLVMArrayType2(element, count);
}

pub fn setInitializer(global: *Value, constant: *Value) void {
    c.LLVMSetInitializer(global, constant);
}

pub fn param(function: *Value, i: usize) *Value {
    return c.LLVMGetParam(function, @intCast(i));
}

/// Gives a phi its value for the way from `block`.
pub fn addIncoming(phi: *Value, value: *Value, block: *BasicBlock) void {
    c.LLVMAddIncoming(phi, &.{value}, &.{block}, 1);
}

pub fn setConvention(function: *Value, convention: c.CallConv) void {
    c.LLVMSetFunctionCallConv(function, convention);
}

/// Each module has its own.
pub fn makeInternal(global: *Value) void {
    c.LLVMSetLinkage(global, .internal);
}

pub fn isInternal(global: *Value) bool {
    return c.LLVMGetLinkage(global) == .internal;
}

/// Lets the other modules of the program use it with the name, which must be a new one.
pub fn publish(global: *Value, name: []const u8) void {
    c.LLVMSetValueName2(global, name.ptr, name.len);
    c.LLVMSetLinkage(global, .external);
    hide(global);
}

pub fn hide(global: *Value) void {
    c.LLVMSetVisibility(global, .hidden);
}

/// All bits are zero.
pub fn constZero(value_type: *Type) *Value {
    return c.LLVMConstNull(value_type);
}

/// A constant with the bits of the integer `bits`, which has the same size.
pub fn constBits(value_type: *Type, bits: *Value) *Value {
    return c.LLVMConstBitCast(bits, value_type);
}

/// `value` holds the bits of the constant; LLVM drops those above the width.
pub fn constInt(int_type: *Type, value: u64) *Value {
    return c.LLVMConstInt(int_type, value, 0);
}

const testing = std.testing;

/// A module whose `main` stores 42 in a variable and returns it as an integer
/// of `value_bits` bits. `main` returns an i32, so other widths are invalid.
const TestModule = struct {
    context: *Context,
    machine: *TargetMachine,
    module: Module,

    fn init(value_bits: u16, options: TargetMachine.Options) !TestModule {
        const context = try Context.create(testing.allocator);
        errdefer context.destroy();
        const machine = try testing.allocator.create(TargetMachine);
        errdefer testing.allocator.destroy(machine);
        machine.* = try .init(context, options);

        const module: Module = .init(machine, "test");
        const function = module.addFunction("main", functionType(context.intType(32), &.{}));
        var builder: Builder = .init(context);
        defer builder.deinit();
        _ = builder.startBlock(function, "entry");
        const value_type = context.intType(value_bits);
        const variable = builder.alloca(value_type, "x");
        builder.store(constInt(value_type, 42), variable);
        builder.ret(builder.load(value_type, variable, "value"));
        return .{ .context = context, .machine = machine, .module = module };
    }

    fn deinit(t: *TestModule) void {
        t.module.deinit();
        t.machine.deinit();
        testing.allocator.destroy(t.machine);
        t.context.destroy();
    }

    fn text(t: TestModule) ![]u8 {
        var out: Writer.Allocating = .init(testing.allocator);
        errdefer out.deinit();
        try t.module.writeText(&out.writer);
        return out.toOwnedSlice();
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

test "a module that returns 42 links and runs" {
    const gpa = testing.allocator;
    const io = testing.io;
    var t: TestModule = try .init(32, .{});
    defer t.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(io, "main.o", .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try t.module.writeObject(&writer.interface);
        try writer.interface.flush();
    }
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const exe = try std.fs.path.join(gpa, &.{ dir, "main" });
    defer gpa.free(exe);

    const link = try std.process.run(gpa, io, .{
        .argv = &.{ @import("test_options").zig_exe, "cc", "main.o", "-o", "main" },
        .cwd = .{ .path = dir },
    });
    defer gpa.free(link.stdout);
    defer gpa.free(link.stderr);
    errdefer std.debug.print("{s}", .{link.stderr});
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, link.term);

    const result = try std.process.run(gpa, io, .{ .argv = &.{exe} });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 42 }, result.term);
}

test "invalid IR is an error with LLVM's message" {
    var t: TestModule = try .init(64, .{});
    defer t.deinit();
    var out: Writer.Discarding = .init(&.{});

    const expected = "Function return type does not match operand type of return inst!";
    try testing.expectError(error.Llvm, t.module.verify());
    try expectContains(t.context.message, expected);
    try testing.expectError(error.Llvm, t.module.runPasses("default<O2>"));
    try testing.expectError(error.Llvm, t.module.writeBitcode(&out.writer));
    try testing.expectError(error.Llvm, t.module.writeObject(&out.writer));
    try expectContains(t.context.message, expected);
    try testing.expectEqual(0, out.fullCount());

    const text = try t.text();
    defer testing.allocator.free(text);
    try expectContains(text, "ret i64 %value");
}

test "invalid assembly is an error, not an exit" {
    var t: TestModule = try .init(32, .{});
    defer t.deinit();
    const assembly = "not_an_instruction";
    c.LLVMSetModuleInlineAsm2(t.module.handle, assembly, assembly.len);
    var out: Writer.Discarding = .init(&.{});
    try testing.expectError(error.Llvm, t.module.writeObject(&out.writer));
    try testing.expect(t.context.message.len > 0);
    try testing.expectEqual(0, out.fullCount());
}

test "pass pipelines change the module, unknown ones are errors" {
    var t: TestModule = try .init(32, .{});
    defer t.deinit();
    const before = try t.text();
    defer testing.allocator.free(before);
    try expectContains(before, "alloca i32");

    try testing.expectError(error.Llvm, t.module.runPasses("no-such-pass"));
    try expectContains(t.context.message, "no-such-pass");

    try t.module.runPasses("default<O2>");
    const after = try t.text();
    defer testing.allocator.free(after);
    try expectContains(after, "ret i32 42");
    try testing.expectEqual(null, std.mem.find(u8, after, "alloca"));
}

test "bitcode starts with its magic number" {
    // For Darwin targets LLVM puts a wrapper header in front of it.
    var t: TestModule = try .init(32, .{ .triple = "x86_64-linux-gnu" });
    defer t.deinit();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try t.module.writeBitcode(&out.writer);
    try testing.expectStringStartsWith(out.written(), "BC\xc0\xde");
}

test "objects for every supported target, and an unknown one" {
    const targets: []const struct { [:0]const u8, []const u8 } = &.{
        // Mach-O magic with CPU type, and the ELF header up to its class.
        .{ "arm64-apple-macosx", "\xcf\xfa\xed\xfe\x0c\x00\x00\x01" },
        .{ "x86_64-apple-macosx", "\xcf\xfa\xed\xfe\x07\x00\x00\x01" },
        .{ "aarch64-linux-gnu", "\x7fELF\x02" },
        .{ "x86_64-linux-gnu", "\x7fELF\x02" },
    };
    for (targets) |target| {
        const triple, const magic = target;
        var t: TestModule = try .init(32, .{ .triple = triple });
        defer t.deinit();
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try t.module.writeObject(&out.writer);
        try testing.expectStringStartsWith(out.written(), magic);
    }

    const context = try Context.create(testing.allocator);
    defer context.destroy();
    try testing.expectError(error.Llvm, TargetMachine.init(context, .{ .triple = "pdp11-dec-unix" }));
    try expectContains(context.message, "pdp11");
}

test "a failed call does not leave a stale diagnostic error on the context" {
    var t: TestModule = try .init(32, .{});
    defer t.deinit();

    // Simulate a diagnostic firing before an LLVM call fails via its error return.
    t.context.failed = true;
    try testing.expectError(error.Llvm, t.module.runPasses("no-such-pass"));

    // A subsequent valid operation on the same context must succeed.
    try t.module.runPasses("default<O2>");
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try t.module.writeObject(&out.writer);
    try testing.expect(out.written().len > 0);
}
