package load

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"go/constant"
	"go/token"
	"go/types"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	standard "github.com/pyrlyn/zgo/overlay"
	"golang.org/x/tools/go/packages"
	"golang.org/x/tools/go/ssa/ssautil"
	"golang.org/x/tools/txtar"
)

// testEnv keeps the settings of whoever runs the tests out of them.
func testEnv(extra ...string) []string {
	return append(os.Environ(), append([]string{
		"GOWORK=off", "GOFLAGS=", "CGO_ENABLED=0", "GOTOOLCHAIN=local", "GOOS=", "GOARCH=",
	}, extra...)...)
}

// writeFiles writes the files of a txtar archive to a new directory.
func writeFiles(t *testing.T, archive string) string {
	t.Helper()
	dir := t.TempDir()
	// go prints real paths, and the temporary directory of macOS is a link.
	dir, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range txtar.Parse([]byte(archive)).Files {
		name := filepath.Join(dir, f.Name)
		if err := os.MkdirAll(filepath.Dir(name), 0o777); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, f.Data, 0o666); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func mustLoad(t *testing.T, cfg Config, patterns ...string) *Program {
	t.Helper()
	prog, diags, err := Load(cfg, patterns...)
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range diags {
		t.Error(d)
	}
	if t.Failed() {
		t.FailNow()
	}
	return prog
}

// errorPosition matches the position of an error, but not those of its
// details, in the output of go build or go vet. The go command prints an
// error about an import after the packages that lead to it.
var errorPosition = regexp.MustCompile(`(?m)^(?:vet: |package .*\n\t)?(?:\./)?([^\s:]+(?::\d+){1,2}): `)

// TestBroken loads programs with errors, and compares the positions with
// those that stock Go reports. Where go build and go vet disagree, because
// the compiler has its own parser and type checker, the program says that go
// vet is the reference. It stops at the first error, so there is only one.
func TestBroken(t *testing.T) {
	programs, err := filepath.Glob("testdata/broken/*.txtar")
	if err != nil {
		t.Fatal(err)
	}
	if len(programs) < 20 {
		t.Errorf("found %d programs, want at least 20", len(programs))
	}
	for _, program := range programs {
		t.Run(strings.TrimSuffix(filepath.Base(program), ".txtar"), func(t *testing.T) {
			t.Parallel()
			archive, err := os.ReadFile(program)
			if err != nil {
				t.Fatal(err)
			}
			text := string(archive)
			if !strings.Contains(text, "-- go.mod --") {
				text += "-- go.mod --\nmodule example.com/broken\n\ngo 1.27\n"
			}
			dir := writeFiles(t, text)

			args := []string{"build", "-gcflags=-e", "./..."} // -e: report every error
			if strings.HasPrefix(text, "Reference: go vet\n") {
				args = []string{"vet", "./..."}
			}
			cmd := exec.Command("go", args...)
			cmd.Dir = dir
			cmd.Env = testEnv()
			out, err := cmd.CombinedOutput()
			if err == nil {
				t.Fatalf("go %s accepts the program", args[0])
			}
			var want []string
			for _, m := range errorPosition.FindAllSubmatch(out, -1) {
				want = append(want, string(m[1]))
			}

			_, diags, err := Load(Config{Dir: dir, Env: testEnv()}, "./...")
			if err != nil {
				t.Fatal(err)
			}
			var got, lines []string
			for _, d := range diags {
				lines = append(lines, d.String())
				if d.Pos.IsValid() {
					got = append(got, d.Pos.String())
				}
			}
			slices.Sort(want)
			want = slices.Compact(want)
			slices.Sort(got)
			if len(diags) == 0 || !slices.Equal(got, want) {
				t.Errorf("positions are %q, want %q\nzgo:\n%s\n\ngo %s:\n%s",
					got, want, strings.Join(lines, "\n"), args[0], out)
			}
		})
	}
}

// writeProxy writes modules to a directory that can serve as GOPROXY. The
// archive holds them as path@version/file.
func writeProxy(t *testing.T, archive string) string {
	t.Helper()
	proxy := t.TempDir()
	modules := make(map[string][]txtar.File)
	for _, f := range txtar.Parse([]byte(archive)).Files {
		i := strings.Index(f.Name, "@")
		j := i + strings.Index(f.Name[i:], "/")
		modules[f.Name[:j]] = append(modules[f.Name[:j]], f)
	}
	for module, files := range modules {
		path, version, _ := strings.Cut(module, "@")
		dir := filepath.Join(proxy, path, "@v")
		if err := os.MkdirAll(dir, 0o777); err != nil {
			t.Fatal(err)
		}
		write := func(ext string, data []byte) {
			if err := os.WriteFile(filepath.Join(dir, version+ext), data, 0o666); err != nil {
				t.Fatal(err)
			}
		}
		var buf bytes.Buffer
		zw := zip.NewWriter(&buf)
		for _, f := range files {
			w, err := zw.Create(f.Name)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := w.Write(f.Data); err != nil {
				t.Fatal(err)
			}
			if f.Name == module+"/go.mod" {
				write(".mod", f.Data)
			}
		}
		if err := zw.Close(); err != nil {
			t.Fatal(err)
		}
		write(".zip", buf.Bytes())
		write(".info", []byte(`{"Version":"`+version+`"}`))
	}
	return "file://" + filepath.ToSlash(proxy)
}

// TestModule loads a module that takes one dependency from a proxy, and that
// one's dependency from a directory, and has files for other builds.
func TestModule(t *testing.T) {
	proxy := writeProxy(t, `
-- example.com/dep@v1.2.0/go.mod --
module example.com/dep

go 1.27

require example.com/inner v1.0.0
-- example.com/dep@v1.2.0/dep.go --
package dep

import "example.com/inner"

func Name() string { return "dep+" + inner.Name }
-- example.com/inner@v1.0.0/go.mod --
module example.com/inner

go 1.27
-- example.com/inner@v1.0.0/inner.go --
package inner

const Name = "from the proxy"
`)
	dir := writeFiles(t, `
-- go.mod --
module example.com/app

go 1.27

require example.com/dep v1.2.0

require example.com/inner v1.0.0 // indirect

replace example.com/inner => ./replaced
-- main.go --
package main

import "example.com/dep"

func main() { println(dep.Name(), os, arch, tag, asm) }
-- os_linux.go --
package main

const os = "linux"
-- os_darwin.go --
package main

const os = "darwin"
-- arch_amd64.go --
package main

const arch = "amd64"
-- arch_other.go --
//go:build !amd64

package main

const arch = "other"
-- tag.go --
//go:build custom && zgo

package main

const tag = true
-- notag.go --
//go:build !custom || !zgo

package main

const tag = false
-- asm.go --
//go:build !purego && !noasm

package main

const asm = true
-- noasm.go --
//go:build purego && noasm

package main

const asm = false
-- ignored.go --
//go:build ignore

package main

broken
-- replaced/go.mod --
module example.com/inner

go 1.27
-- replaced/inner.go --
package inner

const Name = "from the directory"
`)
	for _, tt := range []struct {
		goos, goarch, goflags string
		tags                  []string
	}{
		{"linux", "amd64", "", []string{"custom"}},
		{"darwin", "arm64", "", nil},
		{"linux", "arm64", "-tags=custom ", nil},
		{"linux", "arm64", "-tags=custom ", []string{}}, // replaces GOFLAGS
	} {
		t.Run(tt.goos+"_"+tt.goarch+"_"+strings.Join(tt.tags, "_")+tt.goflags, func(t *testing.T) {
			env := testEnv("GOOS="+tt.goos, "GOARCH="+tt.goarch,
				// A module cache of its own, which the test can remove.
				"GOFLAGS="+tt.goflags+" -mod=mod -modcacherw", "GOMODCACHE="+t.TempDir(),
				"GOPROXY="+proxy, "GONOSUMDB=*", "GONOPROXY=none")
			pkgs := mustLoad(t, Config{Dir: dir, Env: env, Tags: tt.tags}, ".").Packages

			got := make(map[string][]string)
			for p := range packages.Postorder(pkgs) {
				got[p.PkgPath] = p.CompiledGoFiles
			}
			tags := "zgo,purego,noasm"
			custom := slices.Contains(tt.tags, "custom") || tt.tags == nil && tt.goflags != ""
			if custom {
				tags += ",custom"
			}
			cmd := exec.Command("go", "list", "-deps", "-json=ImportPath,Dir,GoFiles", "-tags="+tags, ".")
			cmd.Dir = dir
			cmd.Env = env
			out, err := cmd.Output()
			if err != nil {
				t.Fatal(err)
			}
			want := make(map[string][]string)
			for dec := json.NewDecoder(bytes.NewReader(out)); dec.More(); {
				var p struct {
					ImportPath, Dir string
					GoFiles         []string
				}
				if err := dec.Decode(&p); err != nil {
					t.Fatal(err)
				}
				if !strings.HasPrefix(p.ImportPath, "example.com/") {
					continue // the runtime, which every program needs
				}
				for _, name := range p.GoFiles {
					want[p.ImportPath] = append(want[p.ImportPath], filepath.Join(p.Dir, name))
				}
			}
			if !maps.EqualFunc(got, want, slices.Equal) {
				t.Errorf("files are %q, want %q", got, want)
			}

			scope := pkgs[0].Types.Scope()
			for name, want := range map[string]constant.Value{
				"os":  constant.MakeString(tt.goos),
				"tag": constant.MakeBool(custom),
				"asm": constant.MakeBool(false),
			} {
				if got := constValue(scope, name); !constant.Compare(got, token.EQL, want) {
					t.Errorf("%s = %v, want %v", name, got, want)
				}
			}
			inner := pkgs[0].Imports["example.com/dep"].Imports["example.com/inner"]
			if got := constant.StringVal(constValue(inner.Types.Scope(), "Name")); got != "from the directory" {
				t.Errorf("inner.Name = %q", got)
			}
		})
	}
}

func constValue(scope *types.Scope, name string) constant.Value {
	return scope.Lookup(name).(*types.Const).Val()
}

// TestTargetSizes loads for targets with different sizes and alignments,
// none of which has to be the host.
func TestTargetSizes(t *testing.T) {
	t.Parallel()
	dir := writeFiles(t, `
-- go.mod --
module example.com/sizes

go 1.27
-- sizes.go --
package sizes

import "unsafe"

type T struct {
	b byte
	n int64
}

const (
	Word  = unsafe.Sizeof(uintptr(0))
	Str   = unsafe.Sizeof("")
	Size  = unsafe.Sizeof(T{})
	Align = unsafe.Alignof(T{}.n)
)
-- big/big.go --
package big

var X int = 1 << 40
`)
	for _, tt := range []struct {
		goos, goarch           string
		word, str, size, align int64
		diags                  []string
	}{
		{"linux", "amd64", 8, 16, 16, 8, nil},
		{"darwin", "arm64", 8, 16, 16, 8, nil},
		{"linux", "386", 4, 8, 12, 4, []string{
			"big/big.go:3:13: cannot use 1 << 40 (untyped int constant 1099511627776) as int value in variable declaration (overflows)",
		}},
	} {
		t.Run(tt.goos+"_"+tt.goarch, func(t *testing.T) {
			prog, diags, err := Load(Config{Dir: dir, Env: testEnv("GOOS="+tt.goos, "GOARCH="+tt.goarch)}, ".", "./big")
			if err != nil {
				t.Fatal(err)
			}
			checkDiags(t, diags, tt.diags...)
			if prog.GOOS != tt.goos || prog.GOARCH != tt.goarch {
				t.Errorf("the target is %s/%s", prog.GOOS, prog.GOARCH)
			}
			pkgs := prog.Packages
			i := slices.IndexFunc(pkgs, func(p *packages.Package) bool { return p.Name == "sizes" })
			for name, want := range map[string]int64{
				"Word": tt.word, "Str": tt.str, "Size": tt.size, "Align": tt.align,
			} {
				if got, _ := constant.Int64Val(constValue(pkgs[i].Types.Scope(), name)); got != want {
					t.Errorf("%s = %d, want %d", name, got, want)
				}
			}
			if got := pkgs[i].TypesSizes.Sizeof(types.Typ[types.Uintptr]); got != tt.word {
				t.Errorf("TypesSizes has words of %d bytes, want %d", got, tt.word)
			}
		})
	}
}

func checkDiags(t *testing.T, got []Diagnostic, want ...string) {
	t.Helper()
	var lines []string
	for _, d := range got {
		lines = append(lines, d.String())
	}
	if !slices.Equal(lines, want) {
		t.Errorf("diagnostics are\n%s\nwant\n%s", strings.Join(lines, "\n"), strings.Join(want, "\n"))
	}
}

func TestTestVariants(t *testing.T) {
	t.Parallel()
	dir := writeFiles(t, `
-- go.mod --
module example.com/p

go 1.27
-- p.go --
package p

func f() int { return 1 }
-- p_test.go --
package p

import "testing"

func F() int { return f() }

func TestF(t *testing.T) { f(1) }
-- x_test.go --
package p_test

import (
	"testing"

	"example.com/p"
)

func TestX(t *testing.T) { _ = p.F() }
`)
	cfg := Config{Dir: dir, Env: testEnv()}
	mustLoad(t, cfg)

	cfg.Tests = true
	_, diags, err := Load(cfg)
	if err != nil {
		t.Fatal(err)
	}
	checkDiags(t, diags, "p_test.go:7:30: too many arguments in call to f\n\thave (number)\n\twant ()")

	if err := os.WriteFile(filepath.Join(dir, "p_test.go"),
		[]byte("package p\n\nfunc F() int { return f() }\n"), 0o666); err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, p := range mustLoad(t, cfg).Packages {
		ids = append(ids, p.ID)
	}
	slices.Sort(ids)
	want := []string{"example.com/p", "example.com/p [example.com/p.test]", "example.com/p.test", "example.com/p_test [example.com/p.test]"}
	if !slices.Equal(ids, want) {
		t.Errorf("packages are %q, want %q", ids, want)
	}
}

func TestOverlay(t *testing.T) {
	t.Parallel()
	env := testEnv()
	goenv, err := readGoEnv(".", env)
	if err != nil {
		t.Fatal(err)
	}
	dir := writeFiles(t, `
-- go.mod --
module example.com/app

go 1.27
-- main.go --
package main

import "errors"

func main() { println(replaced(), added(), errors.Added()) }
-- replaced.go --
package main

not Go
-- deleted.go --
package main

func added() int { return 0 }
-- new/replaced.go --
package other

func replaced() int { return 1 }
-- new/added.go --
package main

func added() int { return undefined }
-- new/errors.go --
package errors

func Added() int { return 2 }
-- overlay.json --
{"Replace": {
	"replaced.go": "new/replaced.go",
	"added.go": "new/added.go",
	"deleted.go": "",
	"GOROOT/src/errors/added.go": "new/errors.go"
}}
-- delete.json --
{"Replace": {"go.mod": ""}}
-- missing.json --
{"Replace": {"main.go": "nosuchfile.go"}}
-- syntax.json --
{
`)
	edit := func(name, old, new string) {
		t.Helper()
		name = filepath.Join(dir, name)
		data, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(name, []byte(strings.ReplaceAll(string(data), old, new)), 0o666); err != nil {
			t.Fatal(err)
		}
	}
	edit("overlay.json", "GOROOT", filepath.ToSlash(goenv.GOROOT))
	edit("new/replaced.go", "package other", "package main")

	_, diags, err := Load(Config{Dir: dir, Env: env, Overlay: "overlay.json"})
	if err != nil {
		t.Fatal(err)
	}
	checkDiags(t, diags, "added.go:3:27: undefined: undefined")

	edit("new/added.go", "undefined", "1")
	mustLoad(t, Config{Dir: dir, Env: env, Overlay: "overlay.json"})
	mustLoad(t, Config{Dir: dir, Env: append(env, "GOFLAGS=-overlay=overlay.json")})

	for name, want := range map[string]string{
		"delete.json":  "cannot delete go.mod",
		"missing.json": "nosuchfile.go",
		"syntax.json":  "unexpected end of JSON input",
		"none.json":    "none.json",
	} {
		_, _, err := Load(Config{Dir: dir, Env: env, Overlay: name})
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("with %s, the error is %v, want %q", name, err, want)
		}
	}
}

func TestCgo(t *testing.T) {
	t.Parallel()
	dir := writeFiles(t, `
-- go.mod --
module example.com/app

go 1.27
-- main.go --
package main

import (
	_ "net"
	_ "os/user"
)

func main() {}
-- dropped.go --
package main

import "C"

func init() { println("not dropped") }
-- tagged.go --
//go:build cgo

package main

import "C"
-- other_plan9.go --
package main

import "C"
`)
	for enabled, want := range map[string][]string{
		"1": {"dropped.go:3:8: cgo is not supported yet; set CGO_ENABLED=0 to build without this file"},
		"0": nil,
	} {
		_, diags, err := Load(Config{Dir: dir, Env: testEnv("CGO_ENABLED=" + enabled)})
		if err != nil {
			t.Fatal(err)
		}
		checkDiags(t, diags, want...)
	}
}

func TestGoVersion(t *testing.T) {
	for v, ok := range map[string]bool{
		"go1.27": true, "go1.27.1": true, "go1.27.9": true, "go1.27rc1": true,
		"go1.27.1 X:nojsonv2": true,
		"go1.26.9":            false, "go1.28": false, "go1.28rc1": false, "go1.2": false, "go2.27": false,
		"devel go1.28-abcdef": false, "": false,
	} {
		if err := checkVersion(v); (err == nil) != ok {
			t.Errorf("checkVersion(%q) = %v", v, err)
		}
	}

	// Load checks the go command that it finds, before it loads anything.
	bin := t.TempDir()
	script := "#!/bin/sh\n[ \"$1\" = env ] || exit 9\necho '{\"GOVERSION\": \"go1.26.4\"}'\n"
	if err := os.WriteFile(filepath.Join(bin, "go"), []byte(script), 0o777); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	_, _, err := Load(Config{})
	if want := "zgo needs go1.27, but this is go1.26.4"; err == nil || err.Error() != want {
		t.Errorf("the error is %v, want %s", err, want)
	}
}

// TestSSA builds this package, with its tests and dependencies.
func TestSSA(t *testing.T) {
	t.Parallel()
	prog := mustLoad(t, Config{Env: testEnv(), Tests: true}, ".").SSA()
	instances := 0
	for f := range ssautil.AllFunctions(prog) {
		if len(f.TypeArgs()) > 0 && f.Blocks != nil {
			instances++
		}
	}
	if instances == 0 {
		t.Error("no generic function was instantiated")
	}
}

func TestCgoRawImport(t *testing.T) {
	t.Parallel()
	dir := writeFiles(t, `
-- go.mod --
module example.com/app

go 1.27
-- main.go --
package main

func main() {}
-- raw.go --
package main

import `+"`C`"+`

func init() { println("raw cgo") }
`)
	_, diags, err := Load(Config{Dir: dir, Env: testEnv("CGO_ENABLED=1")})
	if err != nil {
		t.Fatal(err)
	}
	checkDiags(t, diags, "raw.go:3:8: cgo is not supported yet; set CGO_ENABLED=0 to build without this file")
}

// TestGenericMethodExpr checks that the method expressions that go/ssa panics
// on are errors, and that it builds the others.
func TestGenericMethodExpr(t *testing.T) {
	t.Parallel()
	dir := writeFiles(t, `-- go.mod --
module m

go 1.27
-- m.go --
package m

type plain struct{}

func (plain) M[T any]() {}

type box[A any] struct{}

func (*box[A]) M[T any]() {}

func F[A any]() {
	_ = plain.M[A]
	_ = (*box[A]).M[int]
	type local struct{ plain }
	_ = local.M[A]
}

func G() {
	_ = (*box[int]).M[int]
	F[int]()
}
`)
	prog, diags, err := Load(Config{Dir: dir, Env: testEnv()}, ".")
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, d := range diags {
		got = append(got, d.Pos.String())
		if !strings.Contains(d.Msg, "is not supported yet") {
			t.Errorf("the message is %q", d.Msg)
		}
	}
	if want := []string{"m.go:13:16", "m.go:15:12"}; !slices.Equal(got, want) {
		t.Errorf("the errors are at %v, want %v", got, want)
	}

	source := filepath.Join(dir, "m.go")
	text, err := os.ReadFile(source)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(text), "\n")
	lines[12], lines[14] = "", "_ = local{}"
	if err := os.WriteFile(source, []byte(strings.Join(lines, "\n")), 0o666); err != nil {
		t.Fatal(err)
	}
	if prog, diags, err = Load(Config{Dir: dir, Env: testEnv()}, "."); err != nil || len(diags) > 0 {
		t.Fatal(diags, err)
	}
	prog.SSA()
}

// TestRuntime compares what package runtime of the overlay exports with stock Go.
func TestRuntime(t *testing.T) {
	t.Parallel()
	program := mustLoad(t, Config{Env: testEnv()}, "runtime")
	stock, err := packages.Load(&packages.Config{Mode: packages.LoadTypes, Env: testEnv()}, "runtime")
	if err != nil {
		t.Fatal(err)
	}
	got, want := exported(program.Packages[0].Types), exported(stock[0].Types)
	if got != want {
		t.Errorf("the overlay has\n%s\nand stock Go has\n%s", got, want)
	}
}

// TestManifest checks that the overlay has the files that its manifest gives reasons for,
// and that Go has those that go away.
func TestManifest(t *testing.T) {
	t.Parallel()
	m, err := readManifest()
	if err != nil {
		t.Fatal(err)
	}
	goenv, err := readGoEnv(".", testEnv())
	if err != nil {
		t.Fatal(err)
	}
	var files []string
	err = fs.WalkDir(standard.Files, goVersion, func(name string, _ fs.DirEntry, err error) error {
		name = strings.TrimPrefix(name, goVersion+"/")
		if path.Ext(name) == ".go" && m.Packages[path.Dir(name)] == "" {
			files = append(files, name)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if want := slices.Sorted(maps.Keys(m.Files)); !slices.Equal(files, want) {
		t.Errorf("the overlay has the files %q, and the manifest %q", files, want)
	}
	for name := range m.Deleted {
		if _, err := os.Stat(filepath.Join(goenv.GOROOT, "src", name)); err != nil {
			t.Error(err)
		}
	}
	for _, reasons := range []map[string]string{m.Packages, m.Files, m.Deleted} {
		for name, reason := range reasons {
			if reason == "" {
				t.Errorf("there is no reason for %s", name)
			}
		}
	}
}

// TestRuntimeNames checks that zgo's runtime has each function that the overlay declares.
func TestRuntimeNames(t *testing.T) {
	t.Parallel()
	var exported strings.Builder
	runtime := filepath.Join("..", "..", "runtime")
	err := filepath.WalkDir(runtime, func(name string, _ fs.DirEntry, err error) error {
		if err != nil || filepath.Ext(name) != ".zig" {
			return err
		}
		text, err := os.ReadFile(name)
		exported.Write(text)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	// One with a body is there for the runtime.
	declaration := regexp.MustCompile(`(?m)^//go:linkname \w+ (zgo_\w+)\nfunc .*[^{}\n]$`)
	count := 0
	err = fs.WalkDir(standard.Files, goVersion, func(name string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		text, err := standard.Files.ReadFile(name)
		for _, match := range declaration.FindAllSubmatch(text, -1) {
			count++
			if !strings.Contains(exported.String(), "export fn "+string(match[1])+"(") {
				t.Errorf("%s: the runtime does not export %s", name, match[1])
			}
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	if count < 20 {
		t.Errorf("there are only %d declarations", count)
	}
}

// exported describes what other packages can use of a package, a line for each.
func exported(p *types.Package) string {
	var lines []string
	qualifier := types.RelativeTo(p)
	for _, name := range p.Scope().Names() {
		object := p.Scope().Lookup(name)
		if !object.Exported() {
			continue
		}
		named, ok := object.(*types.TypeName)
		if !ok {
			lines = append(lines, types.ObjectString(object, qualifier))
			continue
		}
		lines = append(lines, "type "+name)
		if fields, ok := named.Type().Underlying().(*types.Struct); ok {
			for field := range fields.Fields() {
				if field.Exported() {
					lines = append(lines, "  "+types.ObjectString(field, qualifier))
				}
			}
		}
		for selection := range types.NewMethodSet(types.NewPointer(named.Type())).Methods() {
			if method := selection.Obj(); method.Exported() {
				lines = append(lines, "  "+types.ObjectString(method, qualifier))
			}
		}
	}
	return strings.Join(lines, "\n")
}
