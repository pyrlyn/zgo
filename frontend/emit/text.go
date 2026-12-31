package emit

import (
	"cmp"
	"fmt"
	"path"
	"slices"
	"strconv"
	"strings"
)

// Text returns the text form of the file. The backend prints the same.
func (f *File) Text() string {
	p := printer{f: f, names: make(map[int]string)}
	fmt.Fprintf(&p, "gsir %d %s/%s\n", version, f.GOOS, f.GOARCH)
	fmt.Fprintf(&p, "package %s %s\n", f.Packages[0].Path, f.Packages[0].Name)
	var imports []string
	for _, pkg := range f.Packages {
		if pkg.Direct {
			imports = append(imports, "import "+pkg.Path+"\n")
		}
	}
	slices.Sort(imports)
	p.WriteString(strings.Join(imports, ""))

	p.group(len(f.Types), func(i int) (string, bool) {
		return p.typ(i + firstType), f.Types[i].Kind == kindNamed
	}, func(i int, name string) {
		t := f.Types[i]
		fmt.Fprintf(&p, "type %s = %s%s\n", name, p.typ(t.Underlying), p.pos(t.Pos, ""))
	})
	p.group(len(f.MethodSets), func(i int) (string, bool) {
		return p.typ(f.MethodSets[i].Type), true
	}, func(i int, name string) {
		fmt.Fprintf(&p, "methods %s:\n", name)
		for _, m := range f.MethodSets[i].Methods {
			fmt.Fprintf(&p, "  %s = @%s\n", p.member(m.Package, m.Name), f.Functions[m.Func].Symbol)
		}
	})
	p.group(len(f.Globals), func(i int) (string, bool) {
		return f.Globals[i].Symbol, f.Globals[i].Defined
	}, func(i int, name string) {
		g := f.Globals[i]
		fmt.Fprintf(&p, "global @%s %s", name, p.typ(f.Types[g.Type-firstType].Elem))
		if g.LinkName != "" {
			fmt.Fprintf(&p, " linkname %s", quote(g.LinkName))
		}
		for _, e := range g.Embeds {
			fmt.Fprintf(&p, " embed %s %s", quote(e.Name), quote(e.Content))
		}
		fmt.Fprintf(&p, "%s\n", p.pos(g.Pos, ""))
	})
	p.group(len(f.Functions), func(i int) (string, bool) {
		return f.Functions[i].Symbol, f.Functions[i].Kind != funcImported || f.Functions[i].Flags != 0
	}, func(i int, _ string) {
		p.function(&f.Functions[i])
	})
	return p.String()
}

type printer struct {
	strings.Builder
	f     *File
	names map[int]string // of types
	local []int          // types of the values of a function
}

// group prints the entries of a table that have a name, sorted by it, each
// after an empty line.
func (p *printer) group(n int, name func(int) (string, bool), print func(int, string)) {
	type entry struct {
		name  string
		index int
	}
	var entries []entry
	for i := range n {
		if name, ok := name(i); ok {
			entries = append(entries, entry{name, i})
		}
	}
	slices.SortFunc(entries, func(a, b entry) int { return cmp.Compare(a.name, b.name) })
	for _, e := range entries {
		p.WriteByte('\n')
		print(e.index, e.name)
	}
}

// pos returns a position to follow other text. It leaves out the name of the
// file that the function around it has.
func (p *printer) pos(at Position, file string) string {
	switch {
	case at.Line == 0:
		return ""
	case at.File == file:
		return fmt.Sprintf("  @%d:%d", at.Line, at.Column)
	}
	return fmt.Sprintf("  @%s:%d:%d", path.Base(at.File), at.Line, at.Column)
}

// member returns the name of a field or method.
func (p *printer) member(pkg int, name string) string {
	if pkg != 0 {
		return p.f.Packages[pkg-1].Path + "." + name
	}
	return name
}

func (p *printer) typ(t int) string {
	if t < firstType {
		return basicNames[t]
	}
	name, ok := p.names[t]
	if !ok {
		name = p.f.typeText(p, &p.f.Types[t-firstType])
		p.names[t] = name
	}
	return name
}

func (p *printer) list(types []int, variadic bool) string {
	list := make([]string, len(types))
	for i, t := range types {
		if variadic && i == len(types)-1 {
			// A string for append([]byte, string...) is not a slice.
			list[i] = "..." + strings.TrimPrefix(p.typ(t), "[]")
		} else {
			list[i] = p.typ(t)
		}
	}
	return "(" + strings.Join(list, ", ") + ")"
}

func (p *printer) signature(t *Type) string {
	s := p.list(t.Params, t.Variadic)
	if len(t.Results) > 0 {
		s += " " + p.list(t.Results, false)
	}
	return s
}

func (f *File) typeText(p *printer, t *Type) string {
	switch t.Kind {
	case kindPointer:
		return "*" + p.typ(t.Elem)
	case kindSlice:
		return "[]" + p.typ(t.Elem)
	case kindArray:
		return fmt.Sprintf("[%d]%s", t.Len, p.typ(t.Elem))
	case kindMap:
		return "map[" + p.typ(t.Key) + "]" + p.typ(t.Elem)
	case kindChan:
		return [...]string{"chan ", "chan<- ", "<-chan "}[t.Dir] + "(" + p.typ(t.Elem) + ")"
	case kindStruct:
		fields := make([]string, len(t.Fields))
		for i, field := range t.Fields {
			if field.Embedded {
				fields[i] = "embed "
			}
			fields[i] += p.member(field.Package, field.Name) + " " + p.typ(field.Type)
			if field.Tag != "" {
				fields[i] += " " + quote(field.Tag)
			}
		}
		return "struct{" + strings.Join(fields, "; ") + "}"
	case kindFunc:
		return "func" + p.signature(t)
	case kindInterface:
		methods := make([]string, len(t.Methods))
		for i, m := range t.Methods {
			methods[i] = p.member(m.Package, m.Name) + p.signature(&f.Types[m.Type-firstType])
		}
		return "interface{" + strings.Join(methods, "; ") + "}"
	case kindNamed:
		name := p.member(t.Package, t.Name)
		if t.Local != 0 {
			name += "#" + strconv.Itoa(t.Local)
		}
		return name + p.args(t.Args)
	case kindTuple:
		return p.list(t.Params, false)
	case kindRange:
		return "rangeiter"
	}
	return "deferstack"
}

// valueType returns the type of an operand that is not a function.
func (p *printer) valueType(o Operand) int {
	switch kind, i := o.split(); kind {
	case operandLocal:
		return p.local[i]
	case operandConstant:
		return p.f.Constants[i].Type
	default:
		return p.f.Globals[i].Type
	}
}

// args returns type arguments in brackets.
func (p *printer) args(types []int) string {
	if len(types) == 0 {
		return ""
	}
	s := p.list(types, false)
	return "[" + s[1:len(s)-1] + "]"
}

func quote(s string) string {
	b := []byte{'"'}
	for i := range len(s) {
		switch c := s[i]; {
		case c == '"' || c == '\\':
			b = append(b, '\\', c)
		case c == '\n':
			b = append(b, `\n`...)
		case c == '\t':
			b = append(b, `\t`...)
		case c >= ' ' && c < 0x7f:
			b = append(b, c)
		default:
			b = fmt.Appendf(b, `\x%02x`, c)
		}
	}
	return string(append(b, '"'))
}

func (p *printer) constant(c Constant) string {
	bits := 64
	if u := p.f.underlying(c.Type); u == typeFloat32 || u == typeComplex64 {
		bits = 32
	}
	// strconv writes the exponent with at least two digits and a sign.
	float := func(f float64) string {
		mantissa, exponent, _ := strings.Cut(strconv.FormatFloat(f, 'e', -1, bits), "e")
		n, _ := strconv.Atoi(exponent)
		return mantissa + "e" + strconv.Itoa(n)
	}
	var s string
	switch v := c.Value.(type) {
	case nil:
		return "zero(" + p.typ(c.Type) + ")"
	case bool:
		s = strconv.FormatBool(v)
	case string:
		s = quote(v)
	case int64:
		s = strconv.FormatInt(v, 10)
	case uint64:
		s = strconv.FormatUint(v, 10)
	case float64:
		s = float(v)
	case [2]float64:
		s = float(v[0]) + ", " + float(v[1])
	}
	if c.Type == typeInt || c.Type == typeString || c.Type == typeBool {
		return s
	}
	return p.typ(c.Type) + "(" + s + ")"
}

func (p *printer) operand(o Operand) string {
	if o == 0 {
		return "_"
	}
	switch kind, i := o.split(); kind {
	case operandLocal:
		return "t" + strconv.Itoa(i)
	case operandConstant:
		return p.constant(p.f.Constants[i])
	case operandGlobal:
		return "@" + p.f.Globals[i].Symbol
	default:
		return "@" + p.f.Functions[i].Symbol
	}
}

func (p *printer) operands(list []Operand) string {
	s := make([]string, len(list))
	for i, o := range list {
		s[i] = p.operand(o)
	}
	return strings.Join(s, ", ")
}

func (p *printer) function(fn *Function) {
	p.local = nil
	declare := func(name string, t int) string {
		p.local = append(p.local, t)
		return fmt.Sprintf("t%d %s %s", len(p.local)-1, p.typ(t), quote(name))
	}
	signature := p.f.Types[fn.Type-firstType]
	params := make([]string, len(fn.Params))
	for i, name := range fn.Params {
		params[i] = declare(name, signature.Params[i])
	}
	fmt.Fprintf(p, "func @%s(%s)", fn.Symbol, strings.Join(params, ", "))
	if len(signature.Results) > 0 {
		p.WriteString(" " + p.list(signature.Results, false))
	}
	if len(fn.Free) > 0 {
		free := make([]string, len(fn.Free))
		for i, v := range fn.Free {
			free[i] = declare(v.Name, v.Type)
		}
		fmt.Fprintf(p, " free [%s]", strings.Join(free, ", "))
	}
	p.WriteString([...]string{" imported", "", " shared", " external"}[fn.Kind])
	if fn.Flags&flagNoEscape != 0 {
		p.WriteString(" noescape")
	}
	if fn.Flags&flagUintptrEscapes != 0 {
		p.WriteString(" uintptrescapes")
	}
	if fn.Flags&flagWrapper != 0 {
		p.WriteString(" wrapper")
	}
	if fn.LinkName != "" {
		p.WriteString(" linkname " + quote(fn.LinkName))
	}
	if fn.Flags&flagLoopBody != 0 {
		p.WriteString(" loopbody of @" + p.f.Functions[fn.Parent-1].Symbol)
	}
	if fn.Recover != 0 {
		fmt.Fprintf(p, " recover b%d", fn.Recover)
	}
	if fn.Kind == funcExternal || fn.Kind == funcImported {
		p.WriteString(p.pos(fn.Pos, "") + "\n")
		return
	}
	p.WriteString(" {" + p.pos(fn.Pos, "") + "\n")
	n := len(p.local)
	for _, block := range fn.Blocks {
		for i := range block {
			if block[i].Type != 0 {
				p.local = append(p.local, block[i].Type)
			}
		}
	}
	for i, block := range fn.Blocks {
		fmt.Fprintf(p, "b%d:\n", i)
		for j := range block {
			in := &block[j]
			p.WriteString("  ")
			if in.Type != 0 {
				fmt.Fprintf(p, "t%d = ", n)
				n++
			}
			p.instruction(in)
			if in.Type != 0 {
				p.WriteString(" : " + p.typ(in.Type))
			}
			p.WriteString(p.pos(in.Pos, fn.Pos.File) + "\n")
		}
	}
	p.WriteString("}\n")
}

func (p *printer) instruction(in *Instruction) {
	p.WriteString(opNames[in.Op])
	arg := func(i int) string { return p.operand(in.Args[i]) }
	switch in.Op {
	case opLocal, opNew:
		fmt.Fprintf(p, " %s %s", p.typ(p.f.Types[in.Type-firstType].Elem), quote(in.Name))
	case opPhi:
		edges := make([]string, len(in.Args))
		for i := range in.Args {
			edges[i] = fmt.Sprintf("b%d: %s", in.Blocks[i], arg(i))
		}
		fmt.Fprintf(p, " [%s] %s", strings.Join(edges, ", "), quote(in.Name))
	case opDebugRef, opDebugAddr:
		fmt.Fprintf(p, " %s, %s", arg(0), quote(in.Name))
		for i, at := range []Position{in.Decl, in.From, in.To} {
			if at.Line > 0 {
				p.WriteString([]string{" ", " in ", "-"}[i] + strings.TrimSpace(p.pos(at, in.Decl.File)))
			}
		}
	case opTypeAssert, opTypeAssertOk:
		fmt.Fprintf(p, " %s, %s", arg(0), p.typ(in.Assert))
	case opMakeClosure:
		fmt.Fprintf(p, " %s [%s]", arg(0), p.operands(in.Args[1:]))
	case opSlice:
		fmt.Fprintf(p, " %s [%s:%s:%s]", arg(0), arg(1), arg(2), arg(3))
	case opFieldAddr, opField, opExtract:
		fmt.Fprintf(p, " %s, #%d", arg(0), in.Index)
	case opSelect, opTrySelect:
		var cases []string
		for i := 0; i < len(in.Args); i += 2 {
			if in.Args[i+1] != 0 {
				cases = append(cases, "send "+arg(i)+", "+arg(i+1))
			} else {
				cases = append(cases, "recv "+arg(i))
			}
		}
		fmt.Fprintf(p, " [%s]", strings.Join(cases, "; "))
	case opCall, opGo, opDefer:
		switch in.Callee {
		case calleeValue:
			p.WriteString(" " + p.operand(in.Value))
		case calleeInvoke:
			m := p.f.Types[p.f.underlying(p.valueType(in.Value))-firstType].Methods[in.Target]
			fmt.Fprintf(p, " invoke %s.%s", p.operand(in.Value), p.member(m.Package, m.Name))
		case calleeBuiltin:
			p.WriteString(" builtin " + builtins[in.Target-1])
		}
		fmt.Fprintf(p, "(%s)", p.operands(in.Args))
		if in.Stack != 0 {
			p.WriteString(" on " + p.operand(in.Stack))
		}
	case opJump:
		fmt.Fprintf(p, " b%d", in.Blocks[0])
	case opIf:
		fmt.Fprintf(p, " %s, b%d, b%d", arg(0), in.Blocks[0], in.Blocks[1])
	default:
		if len(in.Args) > 0 {
			p.WriteString(" " + p.operands(in.Args))
		}
	}
}
