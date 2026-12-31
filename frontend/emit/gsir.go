// Package emit writes Go packages as GSIR, the input of the zgo backend.
// docs/gsir.md specifies the format; the names here follow it.
package emit

import (
	"encoding/binary"
	"hash/crc32"
	"math"
)

const (
	magic   = "GSIR"
	version = 1
)

// A File is the GSIR of one package. All tables are in the order in which
// the encoder met their entries.
type File struct {
	GOOS, GOARCH string
	Packages     []Package
	Types        []Type // starts with type firstType
	Constants    []Constant
	Globals      []Global
	Functions    []Function
	MethodSets   []MethodSet
}

type Package struct {
	Path, Name string
	Direct     bool // the package of the file imports it
}

// A Position is the zero value if there is none.
type Position struct {
	File         string
	Line, Column int
}

// The predeclared types. Index 0 is no type.
const (
	typeNone = iota
	typeBool
	typeInt
	typeInt8
	typeInt16
	typeInt32
	typeInt64
	typeUint
	typeUint8
	typeUint16
	typeUint32
	typeUint64
	typeUintptr
	typeFloat32
	typeFloat64
	typeComplex64
	typeComplex128
	typeString
	typeUnsafePointer
	firstType // of the table
)

var basicNames = [firstType]string{
	"_", "bool", "int", "int8", "int16", "int32", "int64",
	"uint", "uint8", "uint16", "uint32", "uint64", "uintptr",
	"float32", "float64", "complex64", "complex128", "string", "unsafe.Pointer",
}

const (
	kindPointer = iota + 1
	kindSlice
	kindArray
	kindMap
	kindChan
	kindStruct
	kindFunc
	kindInterface
	kindNamed
	kindTuple
	kindRange
	kindDeferStack
)

type Type struct {
	Kind      int
	Elem, Key int
	Len       int64
	Dir       int
	Fields    []Field
	Params    []int // also the parts of a tuple
	Results   []int
	Variadic  bool
	Methods   []Method

	// Of a named type.
	Package    int // index + 1, 0 for error
	Name       string
	Local      int
	Args       []int
	Underlying int
	Pos        Position
}

type Field struct {
	Name     string
	Package  int // index + 1, 0 if exported
	Type     int
	Embedded bool
	Tag      string
}

type Method struct {
	Name    string
	Package int // index + 1, 0 if exported
	Type    int // of an interface
	Func    int // of a method set
}

// A Constant has the value nil (the zero value), bool, string, int64, uint64,
// float64 or [2]float64, as the underlying type decides.
type Constant struct {
	Type  int
	Value any
}

type Global struct {
	Symbol   string
	Package  int
	Type     int
	Defined  bool
	LinkName string
	Embeds   []Embed
	Pos      Position
}

type Embed struct{ Name, Content string }

const (
	funcImported = iota
	funcDefined
	funcShared
	funcExternal
)

const (
	flagNoEscape = 1 << iota
	flagUintptrEscapes
	flagLoopBody
	flagWrapper
)

type Function struct {
	Symbol   string
	Package  int
	Kind     int
	Flags    int
	Type     int
	LinkName string
	Pos      Position
	Params   []string
	Free     []Variable
	Parent   int // index + 1, or 0
	Recover  int
	Blocks   [][]Instruction
}

type Variable struct {
	Name string
	Type int
}

type MethodSet struct {
	Type    int
	Methods []Method
}

// An Operand is 0 for none, or an index and what it is an index of.
type Operand uint64

const (
	operandLocal = iota
	operandConstant
	operandGlobal
	operandFunction
)

func operand(kind, index int) Operand { return Operand(index<<2|kind) + 1 }

func (o Operand) split() (kind, index int) { return int(o-1) & 3, int(o-1) >> 2 }

// An Op is the code of an instruction.
type Op uint8

const (
	opLocal           Op = 1
	opNew             Op = 2
	opLoad            Op = 3
	opStore           Op = 4
	opPhi             Op = 5
	opDebugRef        Op = 6
	opDebugAddr       Op = 7
	opAdd             Op = 16
	opSub             Op = 17
	opMul             Op = 18
	opQuo             Op = 19
	opRem             Op = 20
	opAnd             Op = 21
	opOr              Op = 22
	opXor             Op = 23
	opAndNot          Op = 24
	opShl             Op = 25
	opShr             Op = 26
	opEql             Op = 27
	opNeq             Op = 28
	opLss             Op = 29
	opLeq             Op = 30
	opGtr             Op = 31
	opGeq             Op = 32
	opNot             Op = 33
	opNeg             Op = 34
	opCom             Op = 35
	opChangeType      Op = 48
	opConvert         Op = 49
	opChangeInterface Op = 50
	opSliceToArray    Op = 51
	opMakeInterface   Op = 52
	opTypeAssert      Op = 53
	opTypeAssertOk    Op = 54
	opMakeClosure     Op = 64
	opMakeSlice       Op = 65
	opMakeMap         Op = 66
	opMakeChan        Op = 67
	opSlice           Op = 68
	opFieldAddr       Op = 69
	opField           Op = 70
	opIndexAddr       Op = 71
	opIndex           Op = 72
	opExtract         Op = 73
	opLookup          Op = 80
	opLookupOk        Op = 81
	opMapUpdate       Op = 82
	opRange           Op = 83
	opNext            Op = 84
	opRecv            Op = 96
	opRecvOk          Op = 97
	opSend            Op = 98
	opSelect          Op = 99
	opTrySelect       Op = 100
	opCall            Op = 112
	opGo              Op = 113
	opDefer           Op = 114
	opRunDefers       Op = 115
	opJump            Op = 128
	opIf              Op = 129
	opReturn          Op = 130
	opPanic           Op = 131
	opPanicRange      Op = 132
)

var opNames = [256]string{
	opLocal: "local", opNew: "new", opLoad: "load", opStore: "store", opPhi: "phi",
	opDebugRef: "debugref", opDebugAddr: "debugaddr",
	opAdd: "add", opSub: "sub", opMul: "mul", opQuo: "quo", opRem: "rem",
	opAnd: "and", opOr: "or", opXor: "xor", opAndNot: "andnot", opShl: "shl", opShr: "shr",
	opEql: "eql", opNeq: "neq", opLss: "lss", opLeq: "leq", opGtr: "gtr", opGeq: "geq",
	opNot: "not", opNeg: "neg", opCom: "com",
	opChangeType: "changetype", opConvert: "convert", opChangeInterface: "changeinterface",
	opSliceToArray: "slicetoarray", opMakeInterface: "makeinterface",
	opTypeAssert: "typeassert", opTypeAssertOk: "typeassertok",
	opMakeClosure: "makeclosure", opMakeSlice: "makeslice", opMakeMap: "makemap", opMakeChan: "makechan",
	opSlice: "slice", opFieldAddr: "fieldaddr", opField: "field", opIndexAddr: "indexaddr", opIndex: "index",
	opExtract: "extract", opLookup: "lookup", opLookupOk: "lookupok", opMapUpdate: "mapupdate",
	opRange: "range", opNext: "next", opRecv: "recv", opRecvOk: "recvok", opSend: "send",
	opSelect: "select", opTrySelect: "trysel", opCall: "call", opGo: "go", opDefer: "defer",
	opRunDefers: "rundefers", opJump: "jump", opIf: "if", opReturn: "return", opPanic: "panic",
	opPanicRange: "panicrange",
}

// builtins are numbered from 1.
var builtins = []string{
	"append", "cap", "clear", "close", "complex", "copy", "delete", "imag", "len", "max", "min",
	"panic", "print", "println", "real", "recover", "add", "slicefrom", "slicedata", "stringfrom",
	"stringdata", "wrapnilchk", "deferstack",
}

const (
	calleeValue = iota
	calleeInvoke
	calleeBuiltin
)

type Instruction struct {
	Op   Op
	Pos  Position
	Type int // 0 if there is no result

	// Args holds the operands in the order of the specification. Those of a
	// select are pairs of channel and value, those of a phi belong to Blocks.
	Args   []Operand
	Name   string // of local, new, phi and those for debuggers
	Blocks []int  // of phi and the terminators
	Index  int    // of a field or a part of a tuple
	Assert int    // the type of a typeassert

	Callee int // calleeValue, calleeInvoke or calleeBuiltin
	Target int // the method or builtin of a call
	Value  Operand
	Stack  Operand // of a defer

	// Of the variable that debugref and debugaddr are about: where its name is
	// in the declaration, and where it can be seen if not in the whole function.
	Decl, From, To Position
}

// Encode returns the bytes of the file.
func (f *File) Encode() []byte {
	w := writer{strings: map[string]int{"": 0}, list: []string{""}, files: map[string]int{}}
	target := w.section(func() {
		for _, s := range []string{f.GOOS, f.GOARCH} {
			w.uint(len(s))
			w.buf = append(w.buf, s...)
		}
	})
	rest := [][]byte{
		w.section(func() { w.packages(f) }),
		w.section(func() { w.types(f) }),
		w.section(func() { w.constants(f) }),
		w.section(func() { w.globals(f) }),
		w.section(func() { w.functions(f) }),
		w.section(func() { w.methodSets(f) }),
	}
	files := w.section(func() {
		w.uint(len(w.fileList))
		for _, name := range w.fileList {
			w.string(name)
		}
	})
	strings := w.section(func() {
		w.uint(len(w.list))
		for _, s := range w.list {
			w.uint(len(s))
			w.buf = append(w.buf, s...)
		}
	})

	w.buf = append([]byte(magic), version)
	for _, section := range append([][]byte{target, strings, files}, rest...) {
		w.uint(len(section))
		w.buf = append(w.buf, section...)
	}
	return binary.LittleEndian.AppendUint32(w.buf, crc32.ChecksumIEEE(w.buf))
}

type writer struct {
	buf      []byte
	strings  map[string]int
	list     []string
	files    map[string]int
	fileList []string
}

func (w *writer) section(fill func()) []byte {
	outer := w.buf
	w.buf = nil
	fill()
	section := w.buf
	w.buf = outer
	return section
}

func (w *writer) byte(b int)   { w.buf = append(w.buf, byte(b)) }
func (w *writer) uint(n int)   { w.buf = binary.AppendUvarint(w.buf, uint64(n)) }
func (w *writer) op(o Operand) { w.buf = binary.AppendUvarint(w.buf, uint64(o)) }
func (w *writer) float(f float64) {
	w.buf = binary.LittleEndian.AppendUint64(w.buf, math.Float64bits(f))
}
func (w *writer) float32(f float64) {
	w.buf = binary.LittleEndian.AppendUint32(w.buf, math.Float32bits(float32(f)))
}

func (w *writer) bool(b bool) {
	if b {
		w.byte(1)
	} else {
		w.byte(0)
	}
}

func (w *writer) string(s string) {
	i, ok := w.strings[s]
	if !ok {
		i = len(w.list)
		w.strings[s] = i
		w.list = append(w.list, s)
	}
	w.uint(i)
}

func (w *writer) uints(list []int) {
	w.uint(len(list))
	for _, n := range list {
		w.uint(n)
	}
}

func (w *writer) pos(p Position) {
	if p.Line == 0 {
		w.uint(0)
		return
	}
	i, ok := w.files[p.File]
	if !ok {
		i = len(w.fileList)
		w.files[p.File] = i
		w.fileList = append(w.fileList, p.File)
	}
	w.uint(i + 1)
	w.uint(p.Line)
	w.uint(p.Column)
}

func (w *writer) packages(f *File) {
	w.uint(len(f.Packages))
	for _, p := range f.Packages {
		w.string(p.Path)
		w.string(p.Name)
		w.bool(p.Direct)
	}
}

func (w *writer) types(f *File) {
	w.uint(len(f.Types))
	for i := range f.Types {
		w.typ(&f.Types[i])
	}
}

func (w *writer) typ(t *Type) {
	w.byte(t.Kind)
	switch t.Kind {
	case kindPointer, kindSlice:
		w.uint(t.Elem)
	case kindArray:
		w.uint(int(t.Len))
		w.uint(t.Elem)
	case kindMap:
		w.uint(t.Key)
		w.uint(t.Elem)
	case kindChan:
		w.uint(t.Dir)
		w.uint(t.Elem)
	case kindStruct:
		w.uint(len(t.Fields))
		for _, field := range t.Fields {
			w.string(field.Name)
			w.uint(field.Package)
			w.uint(field.Type)
			w.bool(field.Embedded)
			w.string(field.Tag)
		}
	case kindFunc:
		w.uints(t.Params)
		w.uints(t.Results)
		w.bool(t.Variadic)
	case kindInterface:
		w.uint(len(t.Methods))
		for _, m := range t.Methods {
			w.string(m.Name)
			w.uint(m.Package)
			w.uint(m.Type)
		}
	case kindNamed:
		w.uint(t.Package)
		w.string(t.Name)
		w.uint(t.Local)
		w.uints(t.Args)
		w.uint(t.Underlying)
		w.pos(t.Pos)
	case kindTuple:
		w.uints(t.Params)
	}
}

func (w *writer) constants(f *File) {
	w.uint(len(f.Constants))
	for _, c := range f.Constants {
		w.uint(c.Type)
		switch v := c.Value.(type) {
		case bool:
			w.bool(v)
		case string:
			w.string(v)
		case int64:
			w.buf = appendVarint(w.buf, v)
		case uint64:
			w.buf = binary.AppendUvarint(w.buf, v)
		case float64:
			if f.underlying(c.Type) == typeFloat32 {
				w.float32(v)
			} else {
				w.float(v)
			}
		case [2]float64:
			for _, part := range v {
				if f.underlying(c.Type) == typeComplex64 {
					w.float32(part)
				} else {
					w.float(part)
				}
			}
		}
	}
}

// appendVarint appends signed LEB128. The one of encoding/binary is zigzag.
func appendVarint(buf []byte, v int64) []byte {
	for {
		b := byte(v & 0x7f)
		v >>= 7
		if v == 0 && b&0x40 == 0 || v == -1 && b&0x40 != 0 {
			return append(buf, b)
		}
		buf = append(buf, b|0x80)
	}
}

func (w *writer) globals(f *File) {
	w.uint(len(f.Globals))
	for _, g := range f.Globals {
		w.string(g.Symbol)
		w.uint(g.Package)
		w.uint(g.Type)
		w.bool(g.Defined)
		w.string(g.LinkName)
		w.uint(len(g.Embeds))
		for _, e := range g.Embeds {
			w.string(e.Name)
			w.string(e.Content)
		}
		w.pos(g.Pos)
	}
}

func (w *writer) functions(f *File) {
	w.uint(len(f.Functions))
	for i := range f.Functions {
		fn := &f.Functions[i]
		w.string(fn.Symbol)
		w.uint(fn.Package)
		w.byte(fn.Kind)
		w.byte(fn.Flags)
		w.uint(fn.Type)
		w.string(fn.LinkName)
		w.pos(fn.Pos)
		for _, name := range fn.Params {
			w.string(name)
		}
		w.uint(len(fn.Free))
		for _, v := range fn.Free {
			w.string(v.Name)
			w.uint(v.Type)
		}
		w.uint(fn.Parent)
	}
	for i := range f.Functions {
		fn := &f.Functions[i]
		if fn.Kind != funcDefined && fn.Kind != funcShared {
			continue
		}
		body := w.section(func() {
			w.uint(fn.Recover)
			w.uint(len(fn.Blocks))
			for _, block := range fn.Blocks {
				w.uint(len(block))
				for j := range block {
					w.instruction(&block[j])
				}
			}
		})
		w.uint(len(body))
		w.buf = append(w.buf, body...)
	}
}

func (w *writer) instruction(in *Instruction) {
	w.byte(int(in.Op))
	w.pos(in.Pos)
	if in.Op.hasResult() {
		w.uint(in.Type)
	}
	switch in.Op {
	case opLocal, opNew:
		w.string(in.Name)
	case opPhi:
		w.string(in.Name)
		w.uint(len(in.Args))
		for i, arg := range in.Args {
			w.uint(in.Blocks[i])
			w.op(arg)
		}
	case opDebugRef, opDebugAddr:
		w.op(in.Args[0])
		w.string(in.Name)
		w.pos(in.Decl)
		w.pos(in.From)
		w.pos(in.To)
	case opSelect, opTrySelect:
		w.uint(len(in.Args) / 2)
		for i := 0; i < len(in.Args); i += 2 {
			w.bool(in.Args[i+1] != 0)
			w.op(in.Args[i])
			if in.Args[i+1] != 0 {
				w.op(in.Args[i+1])
			}
		}
	case opCall, opGo, opDefer:
		w.byte(in.Callee)
		if in.Callee != calleeBuiltin {
			w.op(in.Value)
		}
		if in.Callee != calleeValue {
			w.uint(in.Target)
		}
		w.uint(len(in.Args))
		for _, arg := range in.Args {
			w.op(arg)
		}
		if in.Op == opDefer {
			w.op(in.Stack)
		}
	default:
		for _, arg := range in.Args {
			w.op(arg)
		}
		switch in.Op {
		case opFieldAddr, opField, opExtract:
			w.uint(in.Index)
		case opTypeAssert, opTypeAssertOk:
			w.uint(in.Assert)
		case opJump, opIf:
			for _, b := range in.Blocks {
				w.uint(b)
			}
		}
	}
}

// hasResult reports whether a result type follows the position. That of a
// call is 0 if there is no result.
func (op Op) hasResult() bool {
	switch op {
	case opStore, opDebugRef, opDebugAddr, opMapUpdate, opSend, opGo, opDefer, opRunDefers, opJump, opIf, opReturn, opPanic, opPanicRange:
		return false
	}
	return true
}

func (w *writer) methodSets(f *File) {
	w.uint(len(f.MethodSets))
	for _, set := range f.MethodSets {
		w.uint(set.Type)
		w.uint(len(set.Methods))
		for _, m := range set.Methods {
			w.string(m.Name)
			w.uint(m.Package)
			w.uint(m.Func)
		}
	}
}

// underlying returns the index of the underlying type.
func (f *File) underlying(t int) int {
	if t >= firstType && f.Types[t-firstType].Kind == kindNamed {
		return f.Types[t-firstType].Underlying
	}
	return t
}
