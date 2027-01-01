// Command std makes programs of the tests that Go's standard library has, for zgo's harness.
//
//	std <directory>
//
// The files come from the Go toolchain that is installed. The ones in testdata replace package
// testing and others that zgo cannot compile yet.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"go/ast"
	"go/build"
	"go/format"
	"go/parser"
	"go/token"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: std <directory>")
		os.Exit(2)
	}
	if err := run(os.Args[1]); err != nil {
		fmt.Fprintln(os.Stderr, "std:", err)
		os.Exit(1)
	}
}

// shims are the packages that replace others, with the directory of each.
var shims = map[string]string{
	"fmt": "fmt", "internal/asan": "asan", "internal/msan": "asan", "internal/race": "asan",
	"internal/testenv": "testenv", "io/fs": "fs", "os": "os", "reflect": "reflect", "testing": "testing",
}

// shimPrefix is that of their import paths.
const shimPrefix = "zgotest/"

func run(out string) error {
	out, err := filepath.Abs(out)
	if err != nil {
		return err
	}
	if err := os.RemoveAll(out); err != nil {
		return err
	}
	g := generator{out: out, replace: map[string]string{}}
	for _, dir := range shims {
		files, err := filepath.Glob(filepath.Join("testdata", dir, "*.go"))
		if err != nil {
			return err
		}
		for _, name := range files {
			if name, err = filepath.Abs(name); err != nil {
				return err
			}
			g.replace[filepath.Join(build.Default.GOROOT, "src", shimPrefix, dir, filepath.Base(name))] = name
		}
	}
	for _, p := range packages {
		if err := g.program(p); err != nil {
			return fmt.Errorf("%s: %w", p.path, err)
		}
	}
	data, err := json.MarshalIndent(map[string]any{"Replace": g.replace}, "", "\t")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(out, "overlay.json"), data, 0o666)
}

type generator struct {
	out string
	// replace is the overlay with the packages of testdata, and with what the tests need of the
	// packages that they test.
	replace map[string]string
}

// program makes the program with the tests of a package.
func (g *generator) program(p testedPackage) error {
	dir := filepath.Join(build.Default.GOROOT, "src", p.path)
	pkg, err := build.Default.ImportDir(dir, 0)
	if err != nil {
		return err
	}
	name := strings.ReplaceAll(p.path, "/", "_")
	out := filepath.Join(g.out, name)
	if err := os.MkdirAll(filepath.Join(out, "inside"), 0o777); err != nil {
		return err
	}

	isExcluded := func(name string) bool { return p.excludedFiles[name] != "" }
	pkg.TestGoFiles = slices.DeleteFunc(pkg.TestGoFiles, isExcluded)
	pkg.XTestGoFiles = slices.DeleteFunc(pkg.XTestGoFiles, isExcluded)

	excluded := maps.Clone(p.excluded)
	outside, err := parse(dir, pkg.XTestGoFiles)
	if err != nil {
		return err
	}
	tests := outside.keepTests(excluded, nil)
	inside, err := parse(dir, pkg.TestGoFiles)
	if err != nil {
		return err
	}
	testsInside := inside.keepTests(excluded, outside.identifiers())
	for name := range excluded {
		return fmt.Errorf("there is no test %s to exclude", name)
	}

	for name, file := range outside.files {
		file.Name.Name = "main"
		if err := outside.write(filepath.Join(out, name), file); err != nil {
			return err
		}
	}
	for name, file := range inside.files {
		to := filepath.Join(out, "inside", name)
		if err := inside.write(to, file); err != nil {
			return err
		}
		g.replace[filepath.Join(dir, "zgo_"+strings.TrimSuffix(name, "_test.go")+".go")] = to
	}

	// The tests in the package itself have to be there for main.
	const list = "ZgoTests"
	imports, first := "", ""
	if len(testsInside) > 0 {
		imports = fmt.Sprintf("\ttested %q\n", p.path)
		first = "\ttesting.Main(tested." + list + ")\n"
		to := filepath.Join(out, "inside", "list.go")
		g.replace[filepath.Join(dir, "zgo_list.go")] = to
		text := fmt.Sprintf("package %s\n\nimport %q\n\nvar %s = %s\n", pkg.Name, shimPrefix+"testing", list, listOf(testsInside))
		if err := os.WriteFile(to, []byte(text), 0o666); err != nil {
			return err
		}
	}
	directives := "// stderr\n"
	if p.isCyclic {
		directives += "// cyclic\n"
	}
	text := directives + fmt.Sprintf("\npackage main\n\nimport (\n%s\t%q\n)\n\nfunc main() {\n%s\ttesting.Main(%s)\n}\n",
		imports, shimPrefix+"testing", first, listOf(tests))
	return errors.Join(
		os.WriteFile(filepath.Join(out, "main.go"), []byte(text), 0o666),
		os.WriteFile(filepath.Join(out, "go.mod"), []byte("module std/"+name+"\n\ngo "+goVersion+"\n"), 0o666),
	)
}

// listOf returns an expression with the tests.
func listOf(tests []string) string {
	var text strings.Builder
	text.WriteString("[]testing.InternalTest{\n")
	for _, name := range tests {
		fmt.Fprintf(&text, "\t\t{%q, %s},\n", name, name)
	}
	text.WriteString("\t}")
	return text.String()
}

// goVersion is the version of the language in the programs.
const goVersion = "1.27"

// source has the test files of a package.
type source struct {
	set   *token.FileSet
	files map[string]*ast.File
}

func parse(dir string, names []string) (source, error) {
	s := source{token.NewFileSet(), map[string]*ast.File{}}
	for _, name := range names {
		// Examples print with package fmt.
		if strings.HasPrefix(name, "example_") {
			continue
		}
		file, err := parser.ParseFile(s.set, filepath.Join(dir, name), nil, parser.SkipObjectResolution|parser.ParseComments)
		if err != nil {
			return s, err
		}
		s.files[strings.TrimSuffix(name, "_test.go")+"_tests.go"] = file
	}
	return s, nil
}

// testNames returns the names of the tests in the order of the files.
func (s source) testNames() (names []string) {
	for _, file := range slices.Sorted(maps.Keys(s.files)) {
		for _, decl := range s.files[file].Decls {
			if f, ok := decl.(*ast.FuncDecl); ok && f.Recv == nil && strings.HasPrefix(f.Name.Name, "Test") && f.Name.Name != "TestMain" {
				names = append(names, f.Name.Name)
			}
		}
	}
	return names
}

// keepTests removes everything that no test needs, such as benchmarks, and returns the names
// of the tests. Names that others use stay too. It removes the excluded tests from the map.
func (s source) keepTests(excluded map[string]string, others map[string]bool) []string {
	tests := slices.DeleteFunc(s.testNames(), func(name string) bool {
		_, is := excluded[name]
		delete(excluded, name)
		return is
	})

	// What each name of the package refers to. Names of fields and of variables in functions
	// can be there too, which only keeps too much.
	uses := map[string][]ast.Node{}
	for _, file := range s.files {
		for _, decl := range file.Decls {
			names := declared(decl)
			for _, name := range names {
				uses[name] = append(uses[name], decl)
			}
		}
	}
	needed := map[ast.Node]bool{}
	var need func(name string)
	need = func(name string) {
		for _, decl := range uses[name] {
			if needed[decl] {
				continue
			}
			needed[decl] = true
			ast.Inspect(decl, func(n ast.Node) bool {
				if id, ok := n.(*ast.Ident); ok {
					need(id.Name)
				}
				return true
			})
		}
	}
	for name := range others {
		need(name)
	}
	need("init")
	need("_")
	for _, name := range tests {
		need(name)
	}

	for name, file := range s.files {
		file.Decls = slices.DeleteFunc(file.Decls, func(decl ast.Decl) bool {
			g, ok := decl.(*ast.GenDecl)
			return !needed[decl] && !(ok && g.Tok == token.IMPORT)
		})
		if !slices.ContainsFunc(file.Decls, func(decl ast.Decl) bool { return needed[decl] }) {
			delete(s.files, name)
		}
	}
	return tests
}

// identifiers returns all names in the files.
func (s source) identifiers() map[string]bool {
	names := map[string]bool{}
	for _, file := range s.files {
		ast.Inspect(file, func(n ast.Node) bool {
			if id, ok := n.(*ast.Ident); ok {
				names[id.Name] = true
			}
			return true
		})
	}
	return names
}

// declared returns the names that a declaration is for. A method belongs to its type.
func declared(decl ast.Decl) (names []string) {
	switch d := decl.(type) {
	case *ast.FuncDecl:
		if d.Recv == nil {
			return []string{d.Name.Name}
		}
		t := d.Recv.List[0].Type
		for {
			switch x := t.(type) {
			case *ast.StarExpr:
				t = x.X
			case *ast.IndexExpr:
				t = x.X
			case *ast.IndexListExpr:
				t = x.X
			case *ast.Ident:
				return []string{x.Name}
			}
		}
	case *ast.GenDecl:
		for _, spec := range d.Specs {
			switch spec := spec.(type) {
			case *ast.ValueSpec:
				for _, id := range spec.Names {
					names = append(names, id.Name)
				}
			case *ast.TypeSpec:
				names = append(names, spec.Name.Name)
			}
		}
	}
	return names
}

// write writes a file with the imports that it needs.
func (s source) write(name string, file *ast.File) error {
	used := map[string]bool{}
	ast.Inspect(file, func(n ast.Node) bool {
		if e, ok := n.(*ast.SelectorExpr); ok {
			if id, ok := e.X.(*ast.Ident); ok {
				used[id.Name] = true
			}
		}
		return true
	})
	// Comments of what is gone stay, except for those before the package clause: they can say
	// for which systems the file is, and the programs are made for this one.
	file.Comments = slices.DeleteFunc(file.Comments, func(c *ast.CommentGroup) bool { return c.Pos() < file.Package })
	file.Doc = nil

	var imports []string
	for _, spec := range file.Imports {
		importPath, err := strconv.Unquote(spec.Path.Value)
		if err != nil {
			return err
		}
		local := path.Base(importPath)
		if local == "v2" {
			local = path.Base(path.Dir(importPath))
		}
		if spec.Name != nil {
			local = spec.Name.Name
		}
		if local != "." && local != "_" && !used[local] {
			continue
		}
		if dir, ok := shims[importPath]; ok {
			importPath = shimPrefix + dir
		}
		imports = append(imports, local+" "+strconv.Quote(importPath))
	}
	file.Decls = slices.DeleteFunc(file.Decls, func(decl ast.Decl) bool {
		g, ok := decl.(*ast.GenDecl)
		return ok && g.Tok == token.IMPORT
	})
	file.Imports = nil

	var text strings.Builder
	fmt.Fprintf(&text, "package %s\n\nimport (\n", file.Name.Name)
	for _, i := range imports {
		text.WriteString(i + "\n")
	}
	text.WriteString(")\n")
	for _, decl := range file.Decls {
		text.WriteString("\n")
		if err := format.Node(&text, s.set, decl); err != nil {
			return err
		}
		text.WriteString("\n")
	}
	data, err := format.Source([]byte(text.String()))
	if err != nil {
		return err
	}
	if err := os.WriteFile(name, data, 0o666); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	return nil
}
