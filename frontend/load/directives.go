package load

import (
	"cmp"
	"go/ast"
	"go/token"
	"go/types"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/tools/go/packages"
)

// Directives are the compiler directives of a package that change what its
// functions and variables mean.
type Directives struct {
	LinkNames      map[types.Object]string // of //go:linkname with two names
	NoEscape       map[types.Object]bool
	UintptrEscapes map[types.Object]bool     // or keeps them alive
	Embeds         map[types.Object][]string // names in the package's directory, sorted
}

// directive is a comment like //go:name args.
type directive struct {
	pos        token.Pos // after the slashes, as stock Go reports it
	name, args string
}

// ReadDirectives returns the directives of a package without type errors. It
// reports the misuse that stock Go reports.
func ReadDirectives(p *packages.Package) (Directives, []Diagnostic) {
	r := directiveReader{
		pkg: p,
		Directives: Directives{
			LinkNames:      make(map[types.Object]string),
			NoEscape:       make(map[types.Object]bool),
			UintptrEscapes: make(map[types.Object]bool),
			Embeds:         make(map[types.Object][]string),
		},
	}
	seen := make(map[types.Object]bool)
	for _, f := range p.Syntax {
		r.file(f, seen)
	}
	return r.Directives, r.diags
}

type directiveReader struct {
	Directives
	pkg   *packages.Package
	diags []Diagnostic
}

func (r *directiveReader) errorf(pos token.Pos, msg string) {
	r.diags = append(r.diags, Diagnostic{Pos: r.pkg.Fset.Position(pos), Msg: msg})
}

func (r *directiveReader) file(f *ast.File, linked map[types.Object]bool) {
	directives := r.comments(f)
	if len(directives) == 0 {
		return
	}
	imports := func(path string) bool {
		return slices.ContainsFunc(f.Imports, func(s *ast.ImportSpec) bool {
			return s.Path.Value == strconv.Quote(path) || s.Path.Value == "`"+path+"`"
		})
	}

	// Link names say themselves what they belong to.
	directives = slices.DeleteFunc(directives, func(d directive) bool {
		if d.name != "linkname" && d.name != "linknamestd" {
			return false
		}
		args := strings.Fields(d.args)
		if len(args) != 1 && len(args) != 2 {
			r.errorf(d.pos, "usage: //go:"+d.name+" localname [linkname]")
			return true
		}
		obj := r.pkg.Types.Scope().Lookup(args[0])
		_, isFunc := obj.(*types.Func)
		_, isVar := obj.(*types.Var)
		switch {
		case !imports("unsafe"):
			r.errorf(d.pos, "//go:"+d.name+` only allowed in Go files that import "unsafe"`)
		case len(args) == 2 && strings.Contains(args[1], "[") && strings.Contains(args[1], "]"):
			r.errorf(d.pos, "//go:"+d.name+" reference of an instantiation is not allowed")
		case !isFunc && !isVar:
			r.errorf(d.pos, "//go:"+d.name+" must refer to declared function or variable")
		case linked[obj]:
			r.errorf(d.pos, "duplicate //go:"+d.name+" for "+args[0])
		default:
			linked[obj] = true
			r.LinkNames[obj] = strings.Join(args[1:], "")
		}
		return true
	})

	// The others belong to the declaration that follows. take returns those
	// before pos, and reports those that are not in names.
	take := func(pos token.Pos, names ...string) (taken []directive) {
		for len(directives) > 0 && directives[0].pos < pos {
			d := directives[0]
			directives = directives[1:]
			switch {
			case slices.Contains(names, d.name):
				taken = append(taken, d)
			case d.name == "embed":
				r.errorf(d.pos, "misplaced go:embed directive")
			default:
				r.errorf(d.pos, "misplaced compiler directive")
			}
		}
		return taken
	}
	take(f.Name.Pos())
	for _, decl := range f.Decls {
		switch decl := decl.(type) {
		case *ast.GenDecl:
			if decl.Lparen.IsValid() {
				take(decl.Lparen)
			}
			for _, spec := range decl.Specs {
				if spec, ok := spec.(*ast.ValueSpec); ok && decl.Tok == token.VAR {
					if embeds := take(spec.Pos(), "embed"); len(embeds) > 0 {
						r.embed(spec, embeds, imports("embed"))
					}
				}
				take(spec.End())
			}
		case *ast.FuncDecl:
			start := decl.Name.Pos()
			if decl.Recv != nil {
				start = decl.Recv.Pos()
			}
			obj := r.pkg.TypesInfo.Defs[decl.Name]
			for _, d := range take(start, "noescape", "uintptrescapes", "uintptrkeepalive") {
				if d.name != "noescape" {
					r.UintptrEscapes[obj] = true
				} else if r.NoEscape[obj] = true; decl.Body != nil {
					r.errorf(start, "can only use //go:noescape with external func implementations")
				}
			}
		}
		take(decl.End())
	}
	take(f.FileEnd)
}

// comments returns the directives of a file that this package knows, and
// reports those that share their line with code.
func (r *directiveReader) comments(f *ast.File) []directive {
	var list []directive
	for _, group := range f.Comments {
		for _, c := range group.List {
			text, ok := strings.CutPrefix(c.Text, "//go:")
			if !ok {
				continue
			}
			name, args, hasArgs := strings.Cut(text, " ")
			switch name {
			case "linkname", "linknamestd":
				if !hasArgs {
					continue // unknown to stock Go too
				}
			case "embed", "noescape", "uintptrescapes", "uintptrkeepalive":
			default:
				continue
			}
			list = append(list, directive{c.Pos() + 2, name, args})
		}
	}
	if len(list) == 0 {
		return nil
	}

	line := func(pos token.Pos) int { return r.pkg.Fset.PositionFor(pos, false).Line }
	code := make(map[int]token.Pos) // the first code of a line
	ast.Inspect(f, func(n ast.Node) bool {
		switch n.(type) {
		case nil, *ast.File:
			return true
		case *ast.CommentGroup:
			return false
		}
		for _, pos := range []token.Pos{n.Pos(), n.End() - 1} {
			if first, ok := code[line(pos)]; !ok || pos < first {
				code[line(pos)] = pos
			}
		}
		return true
	})
	return slices.DeleteFunc(list, func(d directive) bool {
		first, ok := code[line(d.pos)]
		if !ok || first > d.pos {
			return false
		}
		r.errorf(d.pos, "misplaced compiler directive")
		return true
	})
}

// embed finds the files for a variable among those that the go command found
// for the whole package.
func (r *directiveReader) embed(spec *ast.ValueSpec, directives []directive, imported bool) {
	pos := directives[0].pos
	switch {
	case !imported:
		r.errorf(pos, `go:embed requires import "embed" (or import _ "embed", if package is not used)`)
		return
	case len(spec.Names) > 1:
		r.errorf(pos, "go:embed cannot apply to multiple vars")
		return
	case spec.Values != nil:
		r.errorf(pos, "go:embed cannot apply to var with initializer")
		return
	}

	var files []string
	for _, d := range directives {
		patterns := embedPatterns(d.args)
		if len(patterns) == 0 {
			r.errorf(d.pos, "usage: //go:embed pattern...")
		}
		for _, name := range r.pkg.EmbedFiles {
			rel, err := filepath.Rel(r.pkg.Dir, name)
			if err != nil {
				continue // not on the drive of the package
			}
			rel = filepath.ToSlash(rel)
			if slices.ContainsFunc(patterns, func(p string) bool { return embeds(p, rel) }) {
				files = append(files, rel)
			}
		}
	}
	slices.Sort(files)
	files = slices.Compact(files)

	obj := r.pkg.TypesInfo.Defs[spec.Names[0]]
	if obj == nil {
		return // _ has no object
	}
	named, _ := types.Unalias(obj.Type()).(*types.Named)
	switch t := obj.Type().Underlying().(type) {
	case *types.Struct:
		if named != nil && named.Obj().Name() == "FS" && named.Obj().Pkg().Path() == "embed" {
			r.Embeds[obj] = files
			return
		}
	case *types.Basic, *types.Slice:
		elem, _ := t.(*types.Slice)
		if t == types.Typ[types.String] || elem != nil && types.Identical(elem.Elem().Underlying(), types.Typ[types.Byte]) {
			if len(files) > 1 {
				r.errorf(spec.Pos(), "invalid go:embed: multiple files for type "+obj.Type().String())
			}
			r.Embeds[obj] = files
			return
		}
	}
	r.errorf(spec.Pos(), "go:embed cannot apply to var of type "+obj.Type().String())
}

// embedPatterns splits the arguments of go:embed. The go command has already
// reported those that are malformed.
func embedPatterns(args string) (patterns []string) {
	for args = strings.TrimSpace(args); args != ""; args = strings.TrimSpace(args) {
		if quoted, err := strconv.QuotedPrefix(args); err == nil && args[0] != '\'' {
			pattern, _ := strconv.Unquote(quoted)
			patterns = append(patterns, pattern)
			args = args[len(quoted):]
			continue
		}
		pattern := strings.Fields(args)[0]
		patterns = append(patterns, pattern)
		args = args[len(pattern):]
	}
	return patterns
}

// embeds reports whether a pattern of go:embed selects a file. One that names
// a directory selects what is in it, except names that start with . or _.
func embeds(pattern, file string) bool {
	pattern, all := strings.CutPrefix(pattern, "all:")
	for dir := file; dir != "."; dir = path.Dir(dir) {
		if ok, _ := path.Match(pattern, dir); ok {
			rest := strings.Split(strings.TrimPrefix(file[len(dir):], "/"), "/")
			return all || !slices.ContainsFunc(rest, func(elem string) bool {
				return strings.HasPrefix(elem, ".") || strings.HasPrefix(elem, "_")
			})
		}
	}
	return false
}

// directiveErrors reports the misuse of directives, and functions without a
// body that nothing can provide. The standard library is not checked.
func directiveErrors(pkgs []*packages.Package, goroot string) []Diagnostic {
	goroot = filepath.Join(goroot, "src") + string(filepath.Separator)
	var diags []Diagnostic
	seen := make(map[Diagnostic]bool) // test variants repeat errors
	for p := range packages.Postorder(pkgs) {
		if strings.HasPrefix(p.Dir, goroot) {
			continue
		}
		directives, found := ReadDirectives(p)
		assembly := slices.ContainsFunc(p.OtherFiles, func(name string) bool {
			return !strings.HasPrefix(filepath.Ext(name), ".h")
		})
		for _, f := range p.Syntax {
			for _, decl := range f.Decls {
				decl, ok := decl.(*ast.FuncDecl)
				if !ok || decl.Body != nil || assembly {
					continue
				}
				if _, ok := directives.LinkNames[p.TypesInfo.Defs[decl.Name]]; !ok {
					pos := decl.Name.Pos()
					if decl.Recv != nil {
						pos = decl.Recv.Pos()
					}
					found = append(found, Diagnostic{Pos: p.Fset.Position(pos), Msg: "missing function body"})
				}
			}
		}
		slices.SortStableFunc(found, func(a, b Diagnostic) int { return cmp.Compare(a.Pos.Offset, b.Pos.Offset) })
		for _, d := range found {
			if !seen[d] {
				seen[d] = true
				diags = append(diags, d)
			}
		}
	}
	return diags
}
