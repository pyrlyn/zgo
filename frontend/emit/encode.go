package emit

import (
	"cmp"
	"fmt"
	"go/ast"
	"go/constant"
	"go/token"
	"go/types"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/tools/go/packages"
	"golang.org/x/tools/go/ssa"
	"golang.org/x/tools/go/types/typeutil"

	"github.com/pyrlyn/zgo/frontend/load"
)

// A Program encodes the packages of a loaded program.
type Program struct {
	load  *load.Program
	ssa   *ssa.Program
	all   []*packages.Package
	infos map[*types.Package]*info
	dirs  map[string]string // of packages, and what the names of their files start with
	names map[string]string // of files
	refs  map[*ssa.Function]map[ssa.Instruction][]*ssa.DebugRef
}

// info is what the encoder needs to know about the source of a package.
type info struct {
	pkg        *packages.Package
	directives load.Directives
	locals     map[token.Pos]localType
}

// localType is a type declared in a function. go/ssa copies those of generic
// functions for every instance, with the same position.
type localType struct {
	number  int
	generic bool
}

// NewProgram builds the SSA form of a program that loaded without diagnostics.
func NewProgram(prog *load.Program) *Program {
	p := &Program{
		load:  prog,
		ssa:   prog.SSA(),
		infos: make(map[*types.Package]*info),
		dirs:  make(map[string]string),
		names: make(map[string]string),
		refs:  make(map[*ssa.Function]map[ssa.Instruction][]*ssa.DebugRef),
	}
	for pkg := range packages.Postorder(prog.Packages) {
		if pkg.Types == types.Unsafe {
			continue
		}
		p.all = append(p.all, pkg)
		p.infos[pkg.Types] = &info{pkg: pkg}
		name := pkg.PkgPath
		if m := pkg.Module; m != nil && m.Version != "" {
			name = m.Path + "@" + m.Version + strings.TrimPrefix(name, m.Path)
		}
		p.dirs[pkg.Dir] = name
	}
	slices.SortStableFunc(p.all, func(a, b *packages.Package) int { return cmp.Compare(a.PkgPath, b.PkgPath) })
	return p
}

// Packages returns the packages of the program and everything they import,
// sorted by path. Package unsafe has no code and is not one of them.
func (p *Program) Packages() []*packages.Package { return p.all }

// Directories returns, for each package with a directory, a line with the
// directory in the names of its source files, a tab, and the real directory.
func (p *Program) Directories() []byte {
	var lines []string
	for dir, name := range p.dirs {
		// A debugger does not need such a directory.
		if dir != "" && !strings.ContainsAny(dir, "\t\n") {
			lines = append(lines, name+"\t"+dir+"\n")
		}
	}
	slices.Sort(lines)
	return []byte(strings.Join(lines, ""))
}

// info returns what is known about a package of the program.
func (p *Program) info(pkg *types.Package) *info {
	i := p.infos[pkg]
	if i.locals != nil {
		return i
	}
	i.directives, _ = load.ReadDirectives(i.pkg) // load reported errors
	i.locals = make(map[token.Pos]localType)
	numbers := make(map[string]int)
	for _, f := range i.pkg.Syntax {
		for _, decl := range f.Decls {
			generic := false
			if decl, ok := decl.(*ast.FuncDecl); ok {
				sig := i.pkg.TypesInfo.Defs[decl.Name].Type().(*types.Signature)
				generic = sig.TypeParams().Len()+sig.RecvTypeParams().Len() > 0
			}
			ast.Inspect(decl, func(n ast.Node) bool {
				spec, ok := n.(*ast.TypeSpec)
				if ok && i.pkg.TypesInfo.Defs[spec.Name].Parent() != pkg.Scope() {
					numbers[spec.Name.Name]++
					i.locals[spec.Name.Pos()] = localType{numbers[spec.Name.Name], generic}
				}
				return true
			})
		}
	}
	return i
}

// position returns the position with the name of the file that go build
// -trimpath gives it: the import path in place of the directory.
func (p *Program) position(pos token.Pos) Position {
	at := p.ssa.Fset.Position(pos)
	if !at.IsValid() {
		return Position{}
	}
	name, ok := p.names[at.Filename]
	if !ok {
		name = filepath.ToSlash(at.Filename)
		for dir := filepath.Dir(at.Filename); dir != filepath.Dir(dir); dir = filepath.Dir(dir) {
			if prefix, ok := p.dirs[dir]; ok {
				name = path.Join(prefix, filepath.ToSlash(at.Filename[len(dir):]))
				break
			}
		}
		p.names[at.Filename] = name
	}
	return Position{name, at.Line, at.Column}
}

// Encode returns the GSIR of one of the packages. If there are diagnostics,
// the package has something that GSIR rejects.
func (p *Program) Encode(pkg *packages.Package) (*File, []load.Diagnostic) {
	f := &File{GOOS: p.load.GOOS, GOARCH: p.load.GOARCH}
	e := encoder{
		Program:   p,
		pkg:       pkg.Types,
		sizes:     pkg.TypesSizes,
		file:      f,
		text:      printer{f: f, names: make(map[int]string)},
		packages:  make(map[*types.Package]int),
		types:     make(map[types.Type]int),
		typeKeys:  make(map[string]int),
		constants: make(map[Constant]int),
		globals:   make(map[*ssa.Global]int),
		functions: make(map[*ssa.Function]int),
		symbols:   make(map[string]int),
		instances: make(map[*types.TypeName][]types.Type),
		sets:      make(map[int]bool),
	}
	e.members()
	for len(e.bodies)+len(e.dynamic) > 0 {
		if len(e.bodies) > 0 {
			fn := e.bodies[0]
			e.bodies = e.bodies[1:]
			e.body(fn)
		} else {
			t := e.dynamic[0]
			e.dynamic = e.dynamic[1:]
			e.typeArgs = nil
			e.reach(t, true)
		}
	}
	slices.SortFunc(f.MethodSets, func(a, b MethodSet) int { return cmp.Compare(a.Type, b.Type) })
	return f, e.diags
}

type encoder struct {
	*Program
	pkg   *types.Package
	sizes types.Sizes
	file  *File
	text  printer
	diags []load.Diagnostic

	packages  map[*types.Package]int
	types     map[types.Type]int // several can have the same index
	typeKeys  map[string]int     // by content
	constants map[Constant]int
	globals   map[*ssa.Global]int
	functions map[*ssa.Function]int // several can have the same index
	symbols   map[string]int        // of functions
	bodies    []*ssa.Function       // still to encode

	typeArgs  []types.Type                     // of the function whose body is encoded
	instances map[*types.TypeName][]types.Type // of functions with copies of local types
	dynamic   []types.Type                     // that got into an interface
	reached   typeutil.Map                     // by reflection
	sets      map[int]bool                     // types that have been looked at
}

func (e *encoder) errorf(pos token.Pos, format string, args ...any) {
	e.diags = append(e.diags, load.Diagnostic{Pos: e.ssa.Fset.Position(pos), Msg: fmt.Sprintf(format, args...)})
}

// members enters everything that the package declares. The functions init,
// init#1 and so on have no name that a program can use.
func (e *encoder) members() {
	e.packageIndex(e.pkg)
	imports := slices.Clone(e.pkg.Imports())
	slices.SortFunc(imports, func(a, b *types.Package) int { return cmp.Compare(a.Path(), b.Path()) })
	for _, pkg := range imports {
		if pkg != types.Unsafe {
			e.file.Packages[e.packageIndex(pkg)].Direct = true
		}
	}

	pkg := e.ssa.Package(e.pkg)
	var functions []*ssa.Function
	add := func(fn *ssa.Function) {
		if fn.TypeParams().Len() == 0 {
			functions = append(functions, fn)
		}
	}
	add(pkg.Func("init"))
	for _, f := range e.info(e.pkg).pkg.Syntax {
		for _, decl := range f.Decls {
			if decl, ok := decl.(*ast.FuncDecl); ok && decl.Name.Name != "_" {
				add(e.ssa.FuncValue(e.info(e.pkg).pkg.TypesInfo.Defs[decl.Name].(*types.Func)))
			}
		}
	}
	names := e.pkg.Scope().Names() // sorted
	for _, name := range names {
		if g, ok := pkg.Members[name].(*ssa.Global); ok {
			e.global(g)
		}
	}
	for _, fn := range functions {
		e.function(fn)
	}
	for _, name := range names {
		if obj, ok := e.pkg.Scope().Lookup(name).(*types.TypeName); ok && !obj.IsAlias() {
			if t, ok := obj.Type().(*types.Named); ok && t.TypeParams().Len() == 0 {
				// Other packages use the descriptors that this one makes.
				for _, t := range []types.Type{t, types.NewPointer(t)} {
					e.typ(t)
					e.methodSet(t)
				}
			}
		}
	}
}

func (e *encoder) packageIndex(pkg *types.Package) int {
	i, ok := e.packages[pkg]
	if !ok {
		i = len(e.file.Packages)
		e.packages[pkg] = i
		e.file.Packages = append(e.file.Packages, Package{Path: pkg.Path(), Name: pkg.Name()})
	}
	return i
}

// member returns the package of a field or method as the file has it.
func (e *encoder) member(obj types.Object) int {
	if obj.Exported() {
		return 0
	}
	return e.packageIndex(obj.Pkg()) + 1
}

// typ returns the index of a type.
func (e *encoder) typ(t types.Type) int {
	t = types.Unalias(t)
	i, ok := e.types[t]
	if !ok {
		i = e.newType(t)
		e.types[t] = i
	}
	return i
}

func (e *encoder) newType(t types.Type) int {
	switch t := t.(type) {
	case *types.Basic:
		return basicType(t)
	case *types.Named:
		return e.named(t)
	case *types.Pointer:
		return e.intern(Type{Kind: kindPointer, Elem: e.typ(t.Elem())})
	case *types.Slice:
		return e.intern(Type{Kind: kindSlice, Elem: e.typ(t.Elem())})
	case *types.Array:
		return e.intern(Type{Kind: kindArray, Len: t.Len(), Elem: e.typ(t.Elem())})
	case *types.Map:
		return e.intern(Type{Kind: kindMap, Key: e.typ(t.Key()), Elem: e.typ(t.Elem())})
	case *types.Chan:
		return e.intern(Type{Kind: kindChan, Dir: int(t.Dir()), Elem: e.typ(t.Elem())})
	case *types.Struct:
		fields := make([]Field, t.NumFields())
		for i := range fields {
			f := t.Field(i)
			fields[i] = Field{f.Name(), e.member(f), e.typ(f.Type()), f.Embedded(), t.Tag(i)}
		}
		return e.intern(Type{Kind: kindStruct, Fields: fields})
	case *types.Signature:
		return e.signature(t, nil)
	case *types.Interface:
		methods := make([]Method, t.NumMethods())
		for i := range methods {
			m := t.Method(i)
			methods[i] = Method{Name: m.Name(), Package: e.member(m), Type: e.signature(m.Signature(), nil)}
		}
		e.sortMethods(methods)
		return e.intern(Type{Kind: kindInterface, Methods: methods})
	case *types.Tuple:
		return e.intern(Type{Kind: kindTuple, Params: e.tuple(nil, t)})
	}
	panic(fmt.Sprintf("GSIR has no type for %T %v", t, t))
}

func basicType(t *types.Basic) int {
	switch t = types.Default(t).(*types.Basic); t.Kind() {
	case types.Invalid:
		return typeNone
	case types.UnsafePointer, types.UntypedNil:
		// go/ssa compares two constants as untyped nil: switch (*int)(nil) { case nil: }.
		return typeUnsafePointer
	}
	if i := slices.Index(basicNames[:], types.Typ[t.Kind()].Name()); i > 0 {
		return i
	}
	panic(fmt.Sprintf("GSIR has no type for %v", t))
}

// intern returns the index of the type with this content.
func (e *encoder) intern(t Type) int {
	key := fmt.Sprintf("%#v", t)
	i, ok := e.typeKeys[key]
	if !ok {
		i = firstType + len(e.file.Types)
		e.typeKeys[key] = i
		e.file.Types = append(e.file.Types, t)
	}
	return i
}

func (e *encoder) tuple(list []int, t *types.Tuple) []int {
	for v := range t.Variables() {
		list = append(list, e.typ(v.Type()))
	}
	return list
}

// signature returns the index of a function type with the receiver, if there
// is one, as the first parameter.
func (e *encoder) signature(sig *types.Signature, recv *types.Var) int {
	var params []int
	if recv != nil {
		params = append(params, e.typ(recv.Type()))
	}
	return e.intern(Type{
		Kind:     kindFunc,
		Params:   e.tuple(params, sig.Params()),
		Results:  e.tuple(nil, sig.Results()),
		Variadic: sig.Variadic(),
	})
}

func (e *encoder) sortMethods(methods []Method) {
	path := func(m Method) string {
		if m.Package == 0 {
			return ""
		}
		return e.file.Packages[m.Package-1].Path
	}
	slices.SortFunc(methods, func(a, b Method) int {
		return cmp.Or(cmp.Compare(a.Name, b.Name), cmp.Compare(path(a), path(b)))
	})
}

func (e *encoder) named(t *types.Named) int {
	obj := t.Obj()
	named := Type{Kind: kindNamed, Name: obj.Name()}
	if pkg := obj.Pkg(); pkg != nil {
		if pkg.Path() == "$ssa" { // types of go/ssa itself
			return e.intern(Type{Kind: map[string]int{"rangeIter": kindRange, "deferStack": kindDeferStack}[obj.Name()]})
		}
		named.Package = e.packageIndex(pkg) + 1
		if obj.Parent() != pkg.Scope() {
			local := e.info(pkg).locals[obj.Pos()]
			named.Local = local.number
			if local.generic {
				// The copy for an instance is only met in its body, or
				// after that as part of something else.
				if e.instances[obj] == nil {
					e.instances[obj] = e.typeArgs
				}
				for _, arg := range e.instances[obj] {
					named.Args = append(named.Args, e.typ(arg))
				}
			}
			if named.Local == 0 || local.generic && named.Args == nil {
				panic(fmt.Sprintf("%v: the function of type %s is not known", e.position(obj.Pos()), obj.Name()))
			}
		}
	}
	for arg := range t.TypeArgs().Types() {
		named.Args = append(named.Args, e.typ(arg))
	}
	i := e.intern(named)
	entry := func() *Type { return &e.file.Types[i-firstType] }
	if entry().Underlying == typeNone {
		e.types[t] = i // the underlying type can refer to it
		entry().Pos = e.position(obj.Pos())
		underlying := e.typ(t.Underlying())
		entry().Underlying = underlying
	}
	return i
}

func (e *encoder) global(g *ssa.Global) int {
	i, ok := e.globals[g]
	if ok {
		return i
	}
	obj := g.Object()
	entry := Global{
		Symbol:  g.Pkg.Pkg.Path() + "." + g.Name(),
		Package: e.packageIndex(g.Pkg.Pkg),
		Type:    e.typ(g.Type()),
		Defined: g.Pkg.Pkg == e.pkg,
		Pos:     e.position(g.Pos()),
	}
	if entry.Defined {
		info := e.info(e.pkg)
		entry.LinkName = info.directives.LinkNames[obj]
		for _, name := range info.directives.Embeds[obj] {
			content, err := e.load.ReadFile(filepath.Join(info.pkg.Dir, filepath.FromSlash(name)))
			if err != nil {
				e.errorf(g.Pos(), "go:embed: %v", err)
			}
			entry.Embeds = append(entry.Embeds, Embed{name, string(content)})
		}
	}
	i = len(e.file.Globals)
	e.globals[g] = i
	e.file.Globals = append(e.file.Globals, entry)
	return i
}

// function returns the index of a function.
func (e *encoder) function(fn *ssa.Function) int {
	i, ok := e.functions[fn]
	if ok {
		return i
	}
	symbol := e.symbol(fn)
	if i, ok = e.symbols[symbol]; ok {
		// go/ssa makes equal functions for a method that is bound twice.
		e.functions[fn] = i
		return i
	}

	entry := Function{
		Symbol: symbol,
		Type:   e.signature(fn.Signature, fn.Signature.Recv()),
		Pos:    e.position(fn.Pos()),
	}
	if recv := fn.Signature.Recv(); recv != nil {
		entry.Params = append(entry.Params, recv.Name())
	}
	for v := range fn.Signature.Params().Variables() {
		entry.Params = append(entry.Params, v.Name())
	}
	if fn.Syntax() != nil {
		// Equal signatures of generic functions have the names of any of them.
		for i, v := range fn.Params {
			entry.Params[i] = v.Object().Name()
		}
	}
	for _, v := range fn.FreeVars {
		entry.Free = append(entry.Free, Variable{v.Name(), e.typ(v.Type())})
	}
	if fn.Parent() != nil {
		entry.Parent = e.function(fn.Parent()) + 1
		if _, ok := fn.Syntax().(*ast.RangeStmt); ok {
			entry.Flags |= flagLoopBody
		}
	}

	if wrapper.MatchString(fn.Synthetic) {
		entry.Flags |= flagWrapper
	}

	outer := fn
	for outer.Parent() != nil {
		outer = outer.Parent()
	}
	switch {
	case outer.Pkg == nil:
		entry.Kind = funcShared
	case outer.Pkg.Pkg != e.pkg:
		entry.Kind = funcImported
	case fn.Blocks == nil:
		entry.Kind = funcExternal
	default:
		entry.Kind = funcDefined
	}
	obj := fn.Object()
	if obj == nil && outer.Object() != nil {
		obj = outer.Object()
	}
	switch {
	case outer.Pkg != nil:
		entry.Package = e.packageIndex(outer.Pkg.Pkg) + 1
	case obj.Pkg() != nil: // not of error.Error
		entry.Package = e.packageIndex(obj.Pkg()) + 1
	}
	if fn == outer && fn.Pkg != nil && obj != nil {
		directives := e.info(fn.Pkg.Pkg).directives
		if directives.NoEscape[obj] {
			entry.Flags |= flagNoEscape
		}
		if directives.UintptrEscapes[obj] {
			entry.Flags |= flagUintptrEscapes
		}
		if entry.Kind != funcImported {
			entry.LinkName = directives.LinkNames[obj]
		}
	}

	i = len(e.file.Functions)
	e.functions[fn] = i
	e.symbols[symbol] = i
	e.file.Functions = append(e.file.Functions, entry)
	if entry.Kind == funcDefined || entry.Kind == funcShared {
		e.bodies = append(e.bodies, fn)
	}
	return i
}

// wrapper matches how go/ssa describes functions that only call a method.
var wrapper = regexp.MustCompile("^(wrapper|thunk|bound method wrapper) for ")

// symbol returns the name of a function, which is unique in the program.
func (e *encoder) symbol(fn *ssa.Function) string {
	if parent := fn.Parent(); parent != nil {
		return e.symbol(parent) + "$" + strconv.Itoa(slices.Index(parent.AnonFuncs, fn)+1)
	}
	obj, ok := fn.Object().(*types.Func)
	if !ok || obj.Name() == "init" && obj.Signature().Recv() == nil {
		return fn.Pkg.Pkg.Path() + "." + fn.Name()
	}

	var suffix string
	if all, own := fn.TypeArgs(), obj.Signature().TypeParams().Len(); own > 0 {
		var args []int
		for _, arg := range all[len(all)-own:] {
			args = append(args, e.typ(arg))
		}
		suffix = e.text.args(args)
	}
	var recv types.Type
	switch {
	case strings.HasSuffix(fn.Name(), "$bound"):
		recv = fn.FreeVars[0].Type()
		suffix += "$bound"
	case strings.HasSuffix(fn.Name(), "$thunk"):
		recv = fn.Signature.Params().At(0).Type()
		suffix += "$thunk"
	case fn.Signature.Recv() != nil:
		recv = fn.Signature.Recv().Type()
	default:
		return obj.Pkg().Path() + "." + obj.Name() + suffix
	}

	// Two packages can each have a method m that the receiver gets by
	// embedding.
	name := obj.Name()
	if !obj.Exported() && packageOf(recv) != obj.Pkg() {
		name = obj.Pkg().Path() + "." + name
	}
	return "(" + e.text.typ(e.typ(recv)) + ")." + name + suffix
}

// packageOf returns the package that declares the type of a receiver.
func packageOf(recv types.Type) *types.Package {
	recv = types.Unalias(recv)
	if p, ok := recv.(*types.Pointer); ok {
		recv = types.Unalias(p.Elem())
	}
	if t, ok := recv.(*types.Named); ok {
		return t.Obj().Pkg()
	}
	return nil
}

// reach enters the method sets of a type in an interface, and of the types
// that a program can get from it by reflection. A type is not accessible if
// reflection does not give it itself, such as the underlying type of another.
func (e *encoder) reach(t types.Type, accessible bool) {
	t = types.Unalias(t)
	if accessible {
		if e.reached.Set(t, true) != nil {
			return
		}
		if !e.declared(t) {
			e.methodSet(t)
		}
		for sel := range e.ssa.MethodSets.MethodSet(t).Methods() {
			if sig := sel.Type().(*types.Signature); sig.TypeParams().Len() == 0 {
				e.reach(sig.Params(), false)
				e.reach(sig.Results(), false)
			}
		}
	}
	switch t := t.(type) {
	case *types.Named:
		e.reach(types.NewPointer(t), true)
		e.reach(t.Underlying(), false)
	case *types.Map:
		e.reach(t.Key(), true)
		e.reach(t.Elem(), true)
	case interface{ Elem() types.Type }: // pointer, slice, array and channel
		e.reach(t.Elem(), true)
	case *types.Struct:
		for f := range t.Fields() {
			e.reach(f.Type(), true)
		}
	case *types.Signature:
		e.reach(t.Params(), false)
		e.reach(t.Results(), false)
	case *types.Tuple:
		for v := range t.Variables() {
			e.reach(v.Type(), true)
		}
	}
}

// declared reports whether the method set of a type is in the file of the
// package that declares it.
func (e *encoder) declared(t types.Type) bool {
	if p, ok := t.(*types.Pointer); ok {
		t = types.Unalias(p.Elem())
	}
	named, ok := t.(*types.Named)
	if !ok || named.TypeArgs().Len() > 0 {
		return false
	}
	obj := named.Obj()
	return obj.Pkg() == nil || obj.Parent() == obj.Pkg().Scope()
}

// methodSet enters the methods of a type that is not an interface.
func (e *encoder) methodSet(t types.Type) {
	set := e.ssa.MethodSets.MethodSet(t)
	if set.Len() == 0 || types.IsInterface(t) {
		return
	}
	i := e.typ(t)
	if e.sets[i] {
		return
	}
	e.sets[i] = true
	var methods []Method
	for sel := range set.Methods() {
		// No interface has a generic method.
		if fn := e.ssa.MethodValue(sel); fn != nil {
			methods = append(methods, Method{Name: sel.Obj().Name(), Package: e.member(sel.Obj()), Func: e.function(fn)})
		}
	}
	if len(methods) > 0 {
		e.sortMethods(methods)
		e.file.MethodSets = append(e.file.MethodSets, MethodSet{i, methods})
	}
}

// constant returns the index of a constant, rounded to its type.
func (e *encoder) constant(c *ssa.Const, pos token.Pos) int {
	return e.constantOf(e.typ(c.Type()), c.Value, pos)
}

func (e *encoder) constantOf(t int, value constant.Value, pos token.Pos) int {
	entry := Constant{Type: t}
	basic := e.file.underlying(t)
	if value == nil && basic == typeUnsafePointer {
		value = constant.MakeInt64(0)
	}
	ok := value == nil
	switch {
	case value == nil:
		if basic < firstType {
			ok = false
		}
	case basic == typeBool:
		ok = value.Kind() == constant.Bool
		entry.Value = ok && constant.BoolVal(value)
	case basic == typeString:
		if ok = value.Kind() == constant.String; ok {
			entry.Value = constant.StringVal(value)
		}
	case basic >= typeInt && basic <= typeInt64:
		entry.Value, ok = constant.Int64Val(constant.ToInt(value))
	case basic >= typeUint && basic <= typeUintptr || basic == typeUnsafePointer:
		entry.Value, ok = constant.Uint64Val(constant.ToInt(value))
	case basic == typeFloat32, basic == typeFloat64:
		value = constant.ToFloat(value) // from a complex constant too
		entry.Value, ok = float(value, basic == typeFloat32), value.Kind() != constant.Unknown
	case basic == typeComplex64, basic == typeComplex128:
		single := basic == typeComplex64
		entry.Value = [2]float64{float(constant.Real(value), single), float(constant.Imag(value), single)}
		ok = value.Kind() != constant.Unknown
	}
	if !ok {
		e.errorf(pos, "GSIR has no constant %v of type %s", value, e.text.typ(t))
	}
	i, ok := e.constants[entry]
	if !ok {
		i = len(e.file.Constants)
		e.constants[entry] = i
		e.file.Constants = append(e.file.Constants, entry)
	}
	return i
}

func float(value constant.Value, single bool) float64 {
	if single {
		f, _ := constant.Float32Val(value)
		return float64(f)
	}
	f, _ := constant.Float64Val(value)
	return f
}
