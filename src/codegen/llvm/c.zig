//! The subset of the LLVM 22 C API that zgo uses, declared by hand because
//! Zig has no `@cImport`. Check a declaration against the installed `llvm-c`
//! headers when you add it: the linker does not compare signatures.
//! Other files use the typed wrapper in `llvm.zig` instead.

pub const Bool = c_int;

pub const BasicBlock = opaque {};
pub const Builder = opaque {};
pub const Comdat = opaque {};
pub const Context = opaque {};
pub const DiagnosticInfo = opaque {};
pub const Error = opaque {};
pub const MemoryBuffer = opaque {};
pub const Module = opaque {};
pub const PassBuilderOptions = opaque {};
pub const Target = opaque {};
pub const TargetData = opaque {};
pub const TargetMachine = opaque {};
pub const Type = opaque {};
pub const Value = opaque {};

pub const CodeGenFileType = enum(c_int) { assembly, object };
pub const CodeGenOptLevel = enum(c_int) { none, less, default, aggressive };
pub const CodeModel = enum(c_int) { default, jit_default, tiny, small, kernel, medium, large };
pub const DiagnosticHandler = fn (*DiagnosticInfo, ?*anyopaque) callconv(.c) void;
pub const DiagnosticSeverity = enum(c_int) { @"error", warning, remark, note, _ };
pub const Linkage = enum(c_int) { external, available_externally, link_once_any, link_once_odr, _ };
pub const RelocMode = enum(c_int) { default, static, pic, dynamic_no_pic, ropi, rwpi, ropi_rwpi };
pub const VerifierFailureAction = enum(c_int) { abort_process, print_message, return_status };
pub const Visibility = enum(c_int) { default, hidden, protected };

// Core.h
pub extern fn LLVMGetVersion(major: *c_uint, minor: *c_uint, patch: *c_uint) void;
pub extern fn LLVMDisposeMessage(message: [*:0]u8) void;
pub extern fn LLVMContextCreate() *Context;
pub extern fn LLVMContextDispose(context: *Context) void;
pub extern fn LLVMContextSetDiagnosticHandler(context: *Context, handler: ?*const DiagnosticHandler, userdata: ?*anyopaque) void;
pub extern fn LLVMGetDiagInfoDescription(info: *DiagnosticInfo) [*:0]u8;
pub extern fn LLVMGetDiagInfoSeverity(info: *DiagnosticInfo) DiagnosticSeverity;
pub extern fn LLVMModuleCreateWithNameInContext(name: [*:0]const u8, context: *Context) *Module;
pub extern fn LLVMDisposeModule(module: *Module) void;
pub extern fn LLVMSetTarget(module: *Module, triple: [*:0]const u8) void;
pub extern fn LLVMSetModuleInlineAsm2(module: *Module, text: [*]const u8, len: usize) void;
pub extern fn LLVMPrintModuleToString(module: *Module) [*:0]u8;
pub extern fn LLVMAddFunction(module: *Module, name: [*:0]const u8, function_type: *Type) *Value;
pub extern fn LLVMGetNamedFunction(module: *Module, name: [*:0]const u8) ?*Value;
pub extern fn LLVMAddGlobal(module: *Module, value_type: *Type, name: [*:0]const u8) *Value;
pub extern fn LLVMGetNamedGlobal(module: *Module, name: [*:0]const u8) ?*Value;
pub extern fn LLVMSetInitializer(global: *Value, constant: *Value) void;
pub extern fn LLVMSetGlobalConstant(global: *Value, is_constant: Bool) void;
pub extern fn LLVMIsDeclaration(global: *Value) Bool;
pub extern fn LLVMSetLinkage(global: *Value, linkage: Linkage) void;
pub extern fn LLVMSetVisibility(global: *Value, visibility: Visibility) void;
pub extern fn LLVMSetAlignment(value: *Value, bytes: c_uint) void;
pub extern fn LLVMIntTypeInContext(context: *Context, bits: c_uint) *Type;
pub extern fn LLVMPointerTypeInContext(context: *Context, address_space: c_uint) *Type;
pub extern fn LLVMArrayType2(element: *Type, count: u64) *Type;
pub extern fn LLVMStructTypeInContext(context: *Context, elements: [*]const *Type, count: c_uint, is_packed: Bool) *Type;
pub extern fn LLVMVoidTypeInContext(context: *Context) *Type;
pub extern fn LLVMFunctionType(return_type: *Type, params: [*]const *Type, param_count: c_uint, is_var_arg: Bool) *Type;
pub extern fn LLVMConstInt(int_type: *Type, value: c_ulonglong, sign_extend: Bool) *Value;
pub extern fn LLVMConstStringInContext2(context: *Context, bytes: [*]const u8, len: usize, dont_null_terminate: Bool) *Value;
pub extern fn LLVMConstStructInContext(context: *Context, values: [*]const *Value, count: c_uint, is_packed: Bool) *Value;
pub extern fn LLVMConstInBoundsGEP2(element: *Type, pointer: *Value, indices: [*]const *Value, count: c_uint) *Value;
pub extern fn LLVMAppendBasicBlockInContext(context: *Context, function: *Value, name: [*:0]const u8) *BasicBlock;
pub extern fn LLVMCreateBuilderInContext(context: *Context) *Builder;
pub extern fn LLVMDisposeBuilder(builder: *Builder) void;
pub extern fn LLVMPositionBuilderAtEnd(builder: *Builder, block: *BasicBlock) void;
pub extern fn LLVMBuildRet(builder: *Builder, value: *Value) *Value;
pub extern fn LLVMBuildRetVoid(builder: *Builder) *Value;
pub extern fn LLVMBuildAlloca(builder: *Builder, value_type: *Type, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildLoad2(builder: *Builder, value_type: *Type, pointer: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildStore(builder: *Builder, value: *Value, pointer: *Value) *Value;
pub extern fn LLVMGetBufferStart(buffer: *MemoryBuffer) [*]const u8;
pub extern fn LLVMGetBufferSize(buffer: *MemoryBuffer) usize;
pub extern fn LLVMDisposeMemoryBuffer(buffer: *MemoryBuffer) void;

// Comdat.h
pub extern fn LLVMGetOrInsertComdat(module: *Module, name: [*:0]const u8) *Comdat;
pub extern fn LLVMSetComdat(value: *Value, comdat: *Comdat) void;

// Error.h
/// Consumes `err`.
pub extern fn LLVMGetErrorMessage(err: *Error) [*:0]u8;
pub extern fn LLVMDisposeErrorMessage(message: [*:0]u8) void;

// Analysis.h
pub extern fn LLVMVerifyModule(module: *Module, action: VerifierFailureAction, message: *?[*:0]u8) Bool;

// BitWriter.h
pub extern fn LLVMWriteBitcodeToMemoryBuffer(module: *Module) *MemoryBuffer;

// Target.h
pub extern fn LLVMSetModuleDataLayout(module: *Module, layout: *TargetData) void;
pub extern fn LLVMDisposeTargetData(layout: *TargetData) void;
pub extern fn LLVMInitializeAArch64TargetInfo() void;
pub extern fn LLVMInitializeAArch64Target() void;
pub extern fn LLVMInitializeAArch64TargetMC() void;
pub extern fn LLVMInitializeAArch64AsmParser() void;
pub extern fn LLVMInitializeAArch64AsmPrinter() void;
pub extern fn LLVMInitializeX86TargetInfo() void;
pub extern fn LLVMInitializeX86Target() void;
pub extern fn LLVMInitializeX86TargetMC() void;
pub extern fn LLVMInitializeX86AsmParser() void;
pub extern fn LLVMInitializeX86AsmPrinter() void;

// TargetMachine.h
pub extern fn LLVMGetDefaultTargetTriple() [*:0]u8;
/// Returns 0 on success.
pub extern fn LLVMGetTargetFromTriple(triple: [*:0]const u8, target: *?*Target, message: *?[*:0]u8) Bool;
pub extern fn LLVMCreateTargetMachine(
    target: *Target,
    triple: [*:0]const u8,
    cpu: [*:0]const u8,
    features: [*:0]const u8,
    level: CodeGenOptLevel,
    reloc: RelocMode,
    code_model: CodeModel,
) ?*TargetMachine;
pub extern fn LLVMDisposeTargetMachine(machine: *TargetMachine) void;
pub extern fn LLVMCreateTargetDataLayout(machine: *TargetMachine) *TargetData;
/// Returns 0 on success.
pub extern fn LLVMTargetMachineEmitToMemoryBuffer(
    machine: *TargetMachine,
    module: *Module,
    file_type: CodeGenFileType,
    message: *?[*:0]u8,
    buffer: *?*MemoryBuffer,
) Bool;

// Transforms/PassBuilder.h
pub extern fn LLVMCreatePassBuilderOptions() *PassBuilderOptions;
pub extern fn LLVMDisposePassBuilderOptions(options: *PassBuilderOptions) void;
/// Returns null on success.
pub extern fn LLVMRunPasses(module: *Module, passes: [*:0]const u8, machine: ?*TargetMachine, options: *PassBuilderOptions) ?*Error;
