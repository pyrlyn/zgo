package emit

import (
	"bytes"
	"flag"
	"fmt"
	"hash/crc32"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"golang.org/x/tools/go/packages"
	"golang.org/x/tools/txtar"

	"github.com/pyrlyn/zgo/frontend/load"
)

var update = flag.Bool("update", false, "write the golden files")

// testEnv keeps the settings of whoever runs the tests out of them.
func testEnv(extra ...string) []string {
	return append(os.Environ(), append([]string{
		"GOWORK=off", "GOFLAGS=", "CGO_ENABLED=0", "GOTOOLCHAIN=local", "GOOS=linux", "GOARCH=amd64",
	}, extra...)...)
}

// loadFiles loads the package at the root of a module.
func loadFiles(t *testing.T, files []txtar.File, debug bool) *load.Program {
	t.Helper()
	dir := t.TempDir()
	for _, f := range files {
		name := filepath.Join(dir, f.Name)
		if err := os.MkdirAll(filepath.Dir(name), 0o777); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, f.Data, 0o666); err != nil {
			t.Fatal(err)
		}
	}
	return mustLoad(t, load.Config{Dir: dir, Env: testEnv(), Debug: debug}, ".")
}

func mustLoad(t *testing.T, cfg load.Config, patterns ...string) *load.Program {
	t.Helper()
	prog, diags, err := load.Load(cfg, patterns...)
	if err != nil {
		t.Fatal(err)
	}
	if len(diags) > 0 {
		t.Fatalf("the program has errors: %v", diags)
	}
	return prog
}

func mustEncode(t *testing.T, p *Program, pkg *packages.Package) *File {
	t.Helper()
	f, diags := p.Encode(pkg)
	if len(diags) > 0 {
		t.Fatalf("%s does not encode: %v", pkg.PkgPath, diags)
	}
	return f
}

// TestGolden compares the text of small programs with the file want.txt that
// each has at the end. go test ./emit -update writes it. A program that starts
// with -g also has the names of local variables.
func TestGolden(t *testing.T) {
	programs, err := filepath.Glob("testdata/*.txtar")
	if err != nil || len(programs) == 0 {
		t.Fatal("no programs", err)
	}
	for _, program := range programs {
		t.Run(strings.TrimSuffix(filepath.Base(program), ".txtar"), func(t *testing.T) {
			t.Parallel()
			archive, err := txtar.ParseFile(program)
			if err != nil {
				t.Fatal(err)
			}
			files, want := archive.Files, ""
			if last := files[len(files)-1]; last.Name == "want.txt" {
				files, want = files[:len(files)-1], string(last.Data)
			}
			debug := bytes.HasPrefix(archive.Comment, []byte("-g\n"))
			prog := loadFiles(t, files, debug)
			file := mustEncode(t, NewProgram(prog), prog.Packages[0])
			got := file.Text()
			if *update {
				archive.Files = append(slices.Clip(files), txtar.File{Name: "want.txt", Data: []byte(got)})
				if err := os.WriteFile(program, txtar.Format(archive), 0o666); err != nil {
					t.Fatal(err)
				}
			} else if got != want {
				t.Errorf("the text is\n%s", diff(t, want, got))
			}

			// Neither the directory nor another run changes the file.
			again := loadFiles(t, files, debug)
			if !bytes.Equal(file.Encode(), mustEncode(t, NewProgram(again), again.Packages[0]).Encode()) {
				t.Error("the same source in another directory gives other bytes")
			}

			// The code is the same with the names of variables and without.
			other := loadFiles(t, files, !debug)
			if text := mustEncode(t, NewProgram(other), other.Packages[0]).Text(); withoutVariables(text) != withoutVariables(got) {
				t.Errorf("the names of variables change the code\n%s", diff(t, withoutVariables(got), withoutVariables(text)))
			}
		})
	}
}

func withoutVariables(text string) string {
	var code strings.Builder
	for line := range strings.Lines(text) {
		if !strings.HasPrefix(line, "  debug") {
			code.WriteString(line)
		}
	}
	return code.String()
}

func diff(t *testing.T, want, got string) string {
	dir := t.TempDir()
	for name, text := range map[string]string{"want": want, "got": got} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o666); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command("diff", "-u", "want", "got")
	cmd.Dir = dir
	out, _ := cmd.CombinedOutput() // fails if they differ
	return string(out)
}

// TestExamples checks the examples in docs/gsir.md: the text of each has to
// be in that of the package that all the Go code there makes.
func TestExamples(t *testing.T) {
	const name = "../../docs/gsir.md"
	note, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	_, examples, _ := strings.Cut(string(note), "\n## Examples\n")
	source := []string{"package ex\n"}
	var texts []string
	for i, block := range strings.Split(examples, "\n```") {
		if code, ok := strings.CutPrefix(block, "go\n"); ok {
			source = append(source, code+"\n")
		} else if i%2 == 1 {
			texts = append(texts, strings.TrimPrefix(block, "\n"))
		}
	}
	if len(source) < 7 || len(texts) < 10 {
		t.Fatalf("found %d pieces of code and %d of text", len(source), len(texts))
	}
	prog := loadFiles(t, []txtar.File{
		{Name: "go.mod", Data: []byte("module ex\n\ngo 1.27\n")},
		{Name: "ex.go", Data: []byte(strings.Join(source, "\n"))},
	}, false)
	all := mustEncode(t, NewProgram(prog), prog.Packages[0]).Text()
	for _, text := range texts {
		if !strings.Contains(all, text+"\n") {
			t.Errorf("not in the output:\n%s", text)
		}
	}
	if t.Failed() {
		t.Logf("the output is\n%s", all)
	}
}

// TestGraph encodes net/http and everything it imports, twice.
func TestGraph(t *testing.T) {
	for _, target := range []string{"linux/amd64", "darwin/arm64"} {
		t.Run(target, func(t *testing.T) {
			t.Parallel()
			goos, goarch, _ := strings.Cut(target, "/")
			env := testEnv("GOOS="+goos, "GOARCH="+goarch)
			sums := make(map[string]uint32)
			for range 2 {
				p := NewProgram(mustLoad(t, load.Config{Env: env}, "net/http"))
				var l linker
				for _, pkg := range p.Packages() {
					file := mustEncode(t, p, pkg)
					l.add(file)
					sum := crc32.ChecksumIEEE(file.Encode())
					if first, ok := sums[pkg.PkgPath]; ok && sum != first {
						t.Errorf("%s encodes differently the second time", pkg.PkgPath)
					}
					sums[pkg.PkgPath] = sum
				}
				l.check(t)
			}
			for _, path := range []string{"runtime", "reflect", "crypto/tls", "net/http"} {
				if sums[path] == 0 {
					t.Errorf("%s is not in the graph", path)
				}
			}
			if sums["unsafe"] != 0 {
				t.Error("unsafe has a file")
			}
		})
	}
}

// A linker checks that the files of a program fit together.
type linker struct {
	defined, used, shared map[string]string
	errors                []string
}

func (l *linker) add(f *File) {
	if l.defined == nil {
		l.defined, l.used, l.shared = make(map[string]string), make(map[string]string), make(map[string]string)
	}
	path := f.Packages[0].Path
	define := func(symbol, text string) {
		if other, ok := l.defined[symbol]; ok {
			l.errors = append(l.errors, fmt.Sprintf("%s is in %s and %s", symbol, other, path))
		}
		l.defined[symbol] = text
	}
	same := func(symbol, text string) {
		if other, ok := l.shared[symbol]; ok && other != text {
			l.errors = append(l.errors, fmt.Sprintf("%s in %s is\n%snot\n%s", symbol, path, text, other))
		}
		l.shared[symbol] = text
	}
	for _, g := range f.Globals {
		p := printer{f: f, names: make(map[int]string)}
		if g.Defined {
			define(g.Symbol, p.typ(g.Type))
		} else {
			l.used[g.Symbol] = p.typ(g.Type)
		}
	}
	for i := range f.Functions {
		p := printer{f: f, names: make(map[int]string)}
		fn := &f.Functions[i]
		switch fn.Kind {
		case funcShared:
			p.function(fn)
			same(fn.Symbol, p.String())
		case funcImported:
			l.used[fn.Symbol] = p.typ(fn.Type)
		default:
			define(fn.Symbol, p.typ(fn.Type))
		}
	}
	for _, set := range f.MethodSets {
		p := printer{f: f, names: make(map[int]string)}
		text := ""
		for _, m := range set.Methods {
			text += p.member(m.Package, m.Name) + " " + f.Functions[m.Func].Symbol + "\n"
		}
		same("methods "+p.typ(set.Type), text)
	}
	for i, t := range f.Types {
		if t.Kind == kindNamed {
			p := printer{f: f, names: make(map[int]string)}
			same("type "+p.typ(i+firstType), p.typ(t.Underlying)+"\n")
		}
	}
}

func (l *linker) check(t *testing.T) {
	t.Helper()
	for symbol, typ := range l.used {
		if l.defined[symbol] != typ {
			l.errors = append(l.errors, fmt.Sprintf("%s has the type %q where it is used, and %q in its package", symbol, typ, l.defined[symbol]))
		}
	}
	for symbol := range l.shared {
		if _, ok := l.defined[symbol]; ok {
			l.errors = append(l.errors, symbol+" is shared and defined")
		}
	}
	if len(l.shared) < 1000 || len(l.used) < 1000 {
		t.Errorf("only %d shared and %d imported entries", len(l.shared), len(l.used))
	}
	slices.Sort(l.errors)
	for _, err := range l.errors[:min(10, len(l.errors))] {
		t.Error(err)
	}
	if len(l.errors) > 10 {
		t.Errorf("and %d more", len(l.errors)-10)
	}
}

// TestBytes compares the file of a small package with one written by hand
// from docs/gsir.md.
func TestBytes(t *testing.T) {
	prog := loadFiles(t, []txtar.File{
		{Name: "go.mod", Data: []byte("module m\n\ngo 1.27\n")},
		{Name: "m.go", Data: []byte("package m\n\nvar V int8\n\nfunc F(x int8) { V = x + -100 }\n")},
	}, false)
	got := mustEncode(t, NewProgram(prog), prog.Packages[0]).Encode()
	want := slices.Concat(
		[]byte("GSIR"), []byte{1},
		[]byte{12}, []byte("\x05linux\x05amd64"),
		[]byte{28, 7}, []byte("\x00\x01m\x03m.V\x06m.init\x03m.F\x01x\x06m/m.go"), // 0 to 6
		[]byte{2, 1, 6},       // files: m/m.go
		[]byte{4, 1, 1, 1, 0}, // packages: m m, not imported
		[]byte{12, 3, // types
			1, 3, // 19: *int8
			7, 0, 0, 0, // 20: func()
			7, 1, 3, 0, 0, // 21: func(int8)
		},
		[]byte{4, 1, 3, 0x9c, 0x7f},               // constants: int8 -100
		[]byte{10, 1, 2, 0, 19, 1, 0, 0, 1, 3, 5}, // globals: m.V, defined, at 3:5
		[]byte{47, 2, // functions
			3, 1, 1, 0, 20, 0, 0, 0, 0, // m.init, defined, no flags, link name, position, free variables or parent
			4, 1, 1, 0, 21, 0, 1, 5, 6, 5, 0, 0, // m.F at 5:6, parameter x
			5, 0, 1, 1, // the body of m.init: no recover block, one block with one instruction
			130, 0, // return
			18, 0, 1, 3, // the body of m.F
			16, 1, 5, 24, 3, 1, 2, // t1 = add t0, constant 0 : int8 at 5:24
			4, 1, 5, 18, 3, 5, // store global 0, t1 at 5:18
			130, 0,
		},
		[]byte{1, 0}, // method sets
	)
	sum := crc32.ChecksumIEEE(want)
	want = append(want, byte(sum), byte(sum>>8), byte(sum>>16), byte(sum>>24))
	if !bytes.Equal(got, want) {
		t.Errorf("the file is\n%v\nwant\n%v", fmt.Sprint(got), fmt.Sprint(want))
	}
}
