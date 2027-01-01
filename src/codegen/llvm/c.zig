//! The subset of the LLVM 22 C API that zgo uses, declared by hand because
//! Zig has no `@cImport`. Check a declaration against the installed `llvm-c`
//! headers when you add it: the linker does not compare signatures.
//! Other files use the typed wrapper in `llvm.zig` instead.

pub const Bool = c_int;

pub const Attribute = opaque {};
pub const BasicBlock = opaque {};
pub const Builder = opaque {};
pub const Comdat = opaque {};
pub const Context = opaque {};
pub const DebugBuilder = opaque {};
pub const DiagnosticInfo = opaque {};
pub const Error = opaque {};
pub const MemoryBuffer = opaque {};
pub const Metadata = opaque {};
pub const DebugRecord = opaque {};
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
/// DW_LANG values in the order of DWARF, from 0.
pub const DebugLanguage = enum(c_int) { c99 = 11, _ };
pub const DebugKind = enum(c_int) { none, full, lines };
/// Those of DWARF for basic types.
pub const DebugEncoding = enum(c_uint) { boolean = 2, complex = 3, float = 4, signed = 5, unsigned = 7 };
pub const DebugFlags = packed struct(c_uint) { unused1: u6 = 0, artificial: bool = false, unused2: u25 = 0 };
pub const ModuleFlagBehavior = enum(c_int) { @"error", warning, _ };
pub const DiagnosticHandler = fn (*DiagnosticInfo, ?*anyopaque) callconv(.c) void;
pub const DiagnosticSeverity = enum(c_int) { @"error", warning, remark, note, _ };
pub const CallConv = enum(c_uint) { c = 0, fast = 8 };
pub const UnnamedAddr = enum(c_int) { none, local, global };
pub const IntPredicate = enum(c_int) { eq = 32, ne, ugt, uge, ult, ule, sgt, sge, slt, sle };
pub const TailCallKind = enum(c_int) { none, tail, must_tail, no_tail };
pub const Linkage = enum(c_int) { external, available_externally, link_once_any, link_once_odr, internal = 8, private, _ };
pub const Opcode = enum(c_int) {
    add = 8,
    fadd,
    sub,
    fsub,
    mul,
    fmul,
    udiv,
    sdiv,
    fdiv,
    urem,
    srem,
    shl = 20,
    lshr,
    ashr,
    @"and",
    @"or",
    xor,
    trunc = 30,
    zext,
    sext,
    uitofp = 35,
    sitofp,
    fptrunc,
    fpext,
    ptrtoint,
    inttoptr,
};
pub const RealPredicate = enum(c_int) { oeq = 1, ogt, oge, olt, ole, une = 14 };
pub const RelocMode = enum(c_int) { default, static, pic, dynamic_no_pic, ropi, rwpi, ropi_rwpi };
pub const VerifierFailureAction = enum(c_int) { abort_process, print_message, return_status };
pub const AtomicOrdering = enum(c_int) { monotonic = 2, seq_cst = 7 };
pub const AtomicRMWBinOp = enum(c_int) { xchg, add, @"and" = 3, @"or" = 5 };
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
pub extern fn LLVMGetLinkage(global: *Value) Linkage;
pub extern fn LLVMSetLinkage(global: *Value, linkage: Linkage) void;
pub extern fn LLVMSetUnnamedAddress(global: *Value, unnamed: UnnamedAddr) void;
pub extern fn LLVMSetVisibility(global: *Value, visibility: Visibility) void;
pub extern fn LLVMSetAlignment(value: *Value, bytes: c_uint) void;
pub extern fn LLVMIntTypeInContext(context: *Context, bits: c_uint) *Type;
pub extern fn LLVMPointerTypeInContext(context: *Context, address_space: c_uint) *Type;
pub extern fn LLVMArrayType2(element: *Type, count: u64) *Type;
pub extern fn LLVMStructTypeInContext(context: *Context, elements: [*]const *Type, count: c_uint, is_packed: Bool) *Type;
pub extern fn LLVMFloatTypeInContext(context: *Context) *Type;
pub extern fn LLVMDoubleTypeInContext(context: *Context) *Type;
pub extern fn LLVMVoidTypeInContext(context: *Context) *Type;
pub extern fn LLVMFunctionType(return_type: *Type, params: [*]const *Type, param_count: c_uint, is_var_arg: Bool) *Type;
pub extern fn LLVMConstInt(int_type: *Type, value: c_ulonglong, sign_extend: Bool) *Value;
pub extern fn LLVMConstNull(value_type: *Type) *Value;
pub extern fn LLVMConstBitCast(constant: *Value, value_type: *Type) *Value;
pub extern fn LLVMGetPoison(value_type: *Type) *Value;
pub extern fn LLVMConstStringInContext2(context: *Context, bytes: [*]const u8, len: usize, dont_null_terminate: Bool) *Value;
pub extern fn LLVMConstStructInContext(context: *Context, values: [*]const *Value, count: c_uint, is_packed: Bool) *Value;
pub extern fn LLVMConstInBoundsGEP2(element: *Type, pointer: *Value, indices: [*]const *Value, count: c_uint) *Value;
pub extern fn LLVMGetEnumAttributeKindForName(name: [*]const u8, len: usize) c_uint;
pub extern fn LLVMCreateEnumAttribute(context: *Context, kind: c_uint, value: u64) *Attribute;
/// The index is that of a parameter from 1, 0 for the result, or
/// `attribute_function`.
pub extern fn LLVMAddAttributeAtIndex(function: *Value, index: c_uint, attribute: *Attribute) void;
pub const attribute_function: c_uint = 0xffff_ffff;
pub extern fn LLVMAddCallSiteAttribute(call: *Value, index: c_uint, attribute: *Attribute) void;
/// Not for an invoke.
pub extern fn LLVMSetTailCallKind(call: *Value, kind: TailCallKind) void;
pub extern fn LLVMCreateStringAttribute(context: *Context, key: [*]const u8, key_len: c_uint, value: [*]const u8, value_len: c_uint) *Attribute;
pub extern fn LLVMLookupIntrinsicID(name: [*]const u8, len: usize) c_uint;
pub extern fn LLVMGetIntrinsicDeclaration(module: *Module, id: c_uint, types: [*]const *Type, count: usize) *Value;
pub extern fn LLVMGlobalGetValueType(global: *Value) *Type;
pub extern fn LLVMSetFunctionCallConv(function: *Value, convention: CallConv) void;
pub extern fn LLVMGetFunctionCallConv(function: *Value) CallConv;
pub extern fn LLVMSetInstructionCallConv(call: *Value, convention: CallConv) void;
pub extern fn LLVMGetFirstFunction(module: *Module) ?*Value;
pub extern fn LLVMGetNextFunction(function: *Value) ?*Value;
pub extern fn LLVMGetFirstBasicBlock(function: *Value) ?*BasicBlock;
pub extern fn LLVMGetNextBasicBlock(block: *BasicBlock) ?*BasicBlock;
pub extern fn LLVMGetFirstInstruction(block: *BasicBlock) ?*Value;
pub extern fn LLVMGetNextInstruction(instruction: *Value) ?*Value;
pub extern fn LLVMIsACallInst(value: *Value) ?*Value;
pub extern fn LLVMIsAInvokeInst(value: *Value) ?*Value;
pub extern fn LLVMGetCalledValue(call: *Value) *Value;
pub extern fn LLVMGetIntrinsicID(function: *Value) c_uint;
pub extern fn LLVMIsAFunction(value: *Value) ?*Value;
pub extern fn LLVMSetValueName2(value: *Value, name: [*]const u8, len: usize) void;
pub extern fn LLVMGetValueName2(value: *Value, len: *usize) [*]const u8;
pub extern fn LLVMGetParam(function: *Value, index: c_uint) *Value;
pub extern fn LLVMAppendBasicBlockInContext(context: *Context, function: *Value, name: [*:0]const u8) *BasicBlock;
pub extern fn LLVMCreateBuilderInContext(context: *Context) *Builder;
pub extern fn LLVMDisposeBuilder(builder: *Builder) void;
pub extern fn LLVMPositionBuilderAtEnd(builder: *Builder, block: *BasicBlock) void;
pub extern fn LLVMGetInsertBlock(builder: *Builder) *BasicBlock;
pub extern fn LLVMBuildBr(builder: *Builder, to: *BasicBlock) *Value;
pub extern fn LLVMBuildCondBr(builder: *Builder, condition: *Value, then: *BasicBlock, otherwise: *BasicBlock) *Value;
pub extern fn LLVMBuildSwitch(builder: *Builder, value: *Value, default: *BasicBlock, case_count: c_uint) *Value;
pub extern fn LLVMAddCase(instruction: *Value, value: *Value, to: *BasicBlock) void;
pub extern fn LLVMBuildUnreachable(builder: *Builder) *Value;
pub extern fn LLVMBuildPhi(builder: *Builder, value_type: *Type, name: [*:0]const u8) *Value;
pub extern fn LLVMAddIncoming(phi: *Value, values: [*]const *Value, blocks: [*]const *BasicBlock, count: c_uint) void;
pub extern fn LLVMBuildInvoke2(builder: *Builder, function_type: *Type, function: *Value, args: [*]const *Value, count: c_uint, then: *BasicBlock, unwind: *BasicBlock, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildLandingPad(builder: *Builder, result: *Type, personality: ?*Value, clauses: c_uint, name: [*:0]const u8) *Value;
pub extern fn LLVMSetCleanup(landing_pad: *Value, value: Bool) void;
pub extern fn LLVMBuildResume(builder: *Builder, exception: *Value) *Value;
pub extern fn LLVMSetPersonalityFn(function: *Value, personality: *Value) void;
pub extern fn LLVMBuildCall2(builder: *Builder, function_type: *Type, function: *Value, args: [*]const *Value, count: c_uint, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildBinOp(builder: *Builder, opcode: Opcode, a: *Value, b: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildFNeg(builder: *Builder, a: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildCast(builder: *Builder, opcode: Opcode, a: *Value, to: *Type, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildICmp(builder: *Builder, predicate: IntPredicate, a: *Value, b: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildFCmp(builder: *Builder, predicate: RealPredicate, a: *Value, b: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildSelect(builder: *Builder, condition: *Value, then: *Value, otherwise: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildExtractValue(builder: *Builder, aggregate: *Value, index: c_uint, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildInsertValue(builder: *Builder, aggregate: *Value, part: *Value, index: c_uint, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildRet(builder: *Builder, value: *Value) *Value;
pub extern fn LLVMBuildRetVoid(builder: *Builder) *Value;
pub extern fn LLVMBuildGEP2(builder: *Builder, element: *Type, pointer: *Value, indices: [*]const *Value, count: c_uint, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildMemCpy(builder: *Builder, to: *Value, to_alignment: c_uint, from: *Value, from_alignment: c_uint, size: *Value) *Value;
pub extern fn LLVMBuildAlloca(builder: *Builder, value_type: *Type, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildLoad2(builder: *Builder, value_type: *Type, pointer: *Value, name: [*:0]const u8) *Value;
pub extern fn LLVMBuildAtomicRMW(builder: *Builder, op: AtomicRMWBinOp, pointer: *Value, value: *Value, ordering: AtomicOrdering, single_thread: Bool) *Value;
pub extern fn LLVMBuildAtomicCmpXchg(builder: *Builder, pointer: *Value, expected: *Value, new: *Value, success: AtomicOrdering, failure: AtomicOrdering, single_thread: Bool) *Value;
pub extern fn LLVMSetOrdering(access: *Value, ordering: AtomicOrdering) void;
pub extern fn LLVMBuildStore(builder: *Builder, value: *Value, pointer: *Value) *Value;
pub extern fn LLVMGetBufferStart(buffer: *MemoryBuffer) [*]const u8;
pub extern fn LLVMGetBufferSize(buffer: *MemoryBuffer) usize;
pub extern fn LLVMDisposeMemoryBuffer(buffer: *MemoryBuffer) void;

pub extern fn LLVMSetCurrentDebugLocation2(builder: *Builder, location: ?*Metadata) void;
pub extern fn LLVMValueAsMetadata(value: *Value) *Metadata;
pub extern fn LLVMAddModuleFlag(module: *Module, behavior: ModuleFlagBehavior, key: [*]const u8, key_len: usize, value: *Metadata) void;

// Comdat.h
pub extern fn LLVMGetOrInsertComdat(module: *Module, name: [*:0]const u8) *Comdat;
pub extern fn LLVMSetComdat(value: *Value, comdat: *Comdat) void;

// DebugInfo.h
pub extern fn LLVMCreateDIBuilder(module: *Module) *DebugBuilder;
pub extern fn LLVMDisposeDIBuilder(builder: *DebugBuilder) void;
pub extern fn LLVMDIBuilderFinalize(builder: *DebugBuilder) void;
pub extern fn LLVMDIBuilderCreateCompileUnit(
    builder: *DebugBuilder,
    language: DebugLanguage,
    file: *Metadata,
    producer: [*]const u8,
    producer_len: usize,
    is_optimized: Bool,
    flags: [*]const u8,
    flags_len: usize,
    runtime_version: c_uint,
    split_name: [*]const u8,
    split_name_len: usize,
    kind: DebugKind,
    dwo_id: c_uint,
    split_inlining: Bool,
    for_profiling: Bool,
    sysroot: [*]const u8,
    sysroot_len: usize,
    sdk: [*]const u8,
    sdk_len: usize,
) *Metadata;
pub extern fn LLVMDIBuilderCreateFile(builder: *DebugBuilder, name: [*]const u8, name_len: usize, directory: [*]const u8, directory_len: usize) *Metadata;
pub extern fn LLVMDIBuilderCreateSubroutineType(builder: *DebugBuilder, file: *Metadata, types: [*]const ?*Metadata, count: c_uint, flags: DebugFlags) *Metadata;
pub extern fn LLVMDIBuilderCreateFunction(
    builder: *DebugBuilder,
    scope: *Metadata,
    name: [*]const u8,
    name_len: usize,
    linkage_name: [*]const u8,
    linkage_name_len: usize,
    file: *Metadata,
    line: c_uint,
    function_type: *Metadata,
    is_local: Bool,
    is_definition: Bool,
    scope_line: c_uint,
    flags: DebugFlags,
    is_optimized: Bool,
) *Metadata;
pub extern fn LLVMDIBuilderCreateLexicalBlock(builder: *DebugBuilder, scope: *Metadata, file: *Metadata, line: c_uint, column: c_uint) *Metadata;
pub extern fn LLVMDIBuilderCreateBasicType(builder: *DebugBuilder, name: [*]const u8, name_len: usize, bits: u64, encoding: DebugEncoding, flags: DebugFlags) *Metadata;
pub extern fn LLVMDIBuilderCreatePointerType(builder: *DebugBuilder, elem: ?*Metadata, bits: u64, alignment: u32, address_space: c_uint, name: [*]const u8, name_len: usize) *Metadata;
pub extern fn LLVMDIBuilderCreateArrayType(builder: *DebugBuilder, bits: u64, alignment: u32, elem: *Metadata, subscripts: [*]const *Metadata, count: c_uint) *Metadata;
pub extern fn LLVMDIBuilderGetOrCreateSubrange(builder: *DebugBuilder, first: i64, count: i64) *Metadata;
pub extern fn LLVMDIBuilderCreateTypedef(builder: *DebugBuilder, of: *Metadata, name: [*]const u8, name_len: usize, file: *Metadata, line: c_uint, scope: ?*Metadata, alignment: u32) *Metadata;
pub extern fn LLVMDIBuilderCreateMemberType(
    builder: *DebugBuilder,
    scope: *Metadata,
    name: [*]const u8,
    name_len: usize,
    file: *Metadata,
    line: c_uint,
    bits: u64,
    alignment: u32,
    bit_offset: u64,
    flags: DebugFlags,
    member_type: *Metadata,
) *Metadata;
pub extern fn LLVMDIBuilderCreateStructType(
    builder: *DebugBuilder,
    scope: *Metadata,
    name: [*]const u8,
    name_len: usize,
    file: *Metadata,
    line: c_uint,
    bits: u64,
    alignment: u32,
    flags: DebugFlags,
    derived_from: ?*Metadata,
    members: [*]const *Metadata,
    count: c_uint,
    language: c_uint,
    vtable_holder: ?*Metadata,
    id: [*]const u8,
    id_len: usize,
) *Metadata;
pub extern fn LLVMDIBuilderCreateReplaceableCompositeType(
    builder: *DebugBuilder,
    tag: c_uint,
    name: [*]const u8,
    name_len: usize,
    scope: *Metadata,
    file: *Metadata,
    line: c_uint,
    language: c_uint,
    bits: u64,
    alignment: u32,
    flags: DebugFlags,
    id: [*]const u8,
    id_len: usize,
) *Metadata;
pub extern fn LLVMMetadataReplaceAllUsesWith(temporary: *Metadata, by: *Metadata) void;
pub extern fn LLVMDIBuilderCreateExpression(builder: *DebugBuilder, operations: [*]const u64, count: usize) *Metadata;
pub extern fn LLVMDIBuilderCreateAutoVariable(builder: *DebugBuilder, scope: *Metadata, name: [*]const u8, name_len: usize, file: *Metadata, line: c_uint, variable_type: *Metadata, always_preserve: Bool, flags: DebugFlags, alignment: u32) *Metadata;
pub extern fn LLVMDIBuilderCreateParameterVariable(builder: *DebugBuilder, scope: *Metadata, name: [*]const u8, name_len: usize, number: c_uint, file: *Metadata, line: c_uint, variable_type: *Metadata, always_preserve: Bool, flags: DebugFlags) *Metadata;
pub extern fn LLVMDIBuilderInsertDeclareRecordAtEnd(builder: *DebugBuilder, memory: *Value, variable: *Metadata, expression: *Metadata, location: *Metadata, block: *BasicBlock) *DebugRecord;
pub extern fn LLVMDIBuilderCreateGlobalVariableExpression(
    builder: *DebugBuilder,
    scope: *Metadata,
    name: [*]const u8,
    name_len: usize,
    linkage_name: [*]const u8,
    linkage_name_len: usize,
    file: *Metadata,
    line: c_uint,
    variable_type: *Metadata,
    is_local: Bool,
    expression: *Metadata,
    declaration: ?*Metadata,
    alignment: u32,
) *Metadata;
pub extern fn LLVMGlobalSetMetadata(global: *Value, kind: c_uint, metadata: *Metadata) void;
pub extern fn LLVMDIBuilderCreateLexicalBlockFile(builder: *DebugBuilder, scope: *Metadata, file: *Metadata, discriminator: c_uint) *Metadata;
pub extern fn LLVMDIBuilderCreateDebugLocation(context: *Context, line: c_uint, column: c_uint, scope: *Metadata, inlined_at: ?*Metadata) *Metadata;
pub extern fn LLVMSetSubprogram(function: *Value, subprogram: *Metadata) void;
pub extern fn LLVMGetSubprogram(function: *Value) ?*Metadata;
pub extern fn LLVMInstructionGetDebugLoc(instruction: *Value) ?*Metadata;
pub extern fn LLVMInstructionSetDebugLoc(instruction: *Value, location: ?*Metadata) void;
pub extern fn LLVMDILocationGetLine(location: *Metadata) c_uint;
pub extern fn LLVMDILocationGetColumn(location: *Metadata) c_uint;
pub extern fn LLVMDILocationGetScope(location: *Metadata) *Metadata;
pub extern fn LLVMDILocationGetInlinedAt(location: *Metadata) ?*Metadata;

// Error.h
/// Consumes `err`.
pub extern fn LLVMGetErrorMessage(err: *Error) [*:0]u8;
pub extern fn LLVMDisposeErrorMessage(message: [*:0]u8) void;

// Analysis.h
pub extern fn LLVMVerifyModule(module: *Module, action: VerifierFailureAction, message: *?[*:0]u8) Bool;

// BitWriter.h
pub extern fn LLVMWriteBitcodeToMemoryBuffer(module: *Module) *MemoryBuffer;

// Target.h
pub extern fn LLVMGetModuleDataLayout(module: *Module) *TargetData;
pub extern fn LLVMABISizeOfType(layout: *TargetData, value_type: *Type) c_ulonglong;
pub extern fn LLVMABIAlignmentOfType(layout: *TargetData, value_type: *Type) c_uint;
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
