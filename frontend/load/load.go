// Package load loads, parses and type-checks Go packages and builds their
// SSA form. The go command finds the packages, so modules, vendoring and
// build constraints work as they do in stock Go.
package load

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"go/build"
	"go/parser"
	"go/token"
	"go/version"
	"io"
	"io/fs"
	"maps"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"

	standard "github.com/pyrlyn/zgo/overlay"
	"golang.org/x/tools/go/packages"
	"golang.org/x/tools/go/ssa"
	"golang.org/x/tools/go/ssa/ssautil"
)

// goVersion is the Go release that zgo supports, in any patch version. The
// standard library sources and the type checker have to come from it.
const goVersion = "go1.27"

// zgoTags are set in every build, so that packages choose pure Go code over
// assembly. See PLAN.md section 11.3.
var zgoTags = []string{"zgo", "purego", "noasm"}

// Config says how to load packages. The zero value loads for the host from
// the current directory.
type Config struct {
	Dir     string   // where to run the go command; "" is the current directory
	Env     []string // its environment, such as GOOS and GOARCH; nil is os.Environ()
	Tags    []string // build tags; nil takes them from GOFLAGS
	Debug   bool     // keep the names of local variables
	Tests   bool     // also load the test variants of the packages
	Overlay string   // a file in the format of go build -overlay; "" takes it from GOFLAGS
}

// A Diagnostic is one error in the loaded source.
type Diagnostic struct {
	Pos token.Position // not valid if the error has no position
	Msg string
}

func (d Diagnostic) String() string {
	if d.Pos.Filename == "" {
		return d.Msg
	}
	return d.Pos.String() + ": " + d.Msg
}

// A Program is the result of loading.
type Program struct {
	GOOS, GOARCH string
	Debug        bool
	Packages     []*packages.Package // those that match the patterns
	overlay      map[string][]byte
}

// ReadFile returns the content of a source file or embedded file.
func (p *Program) ReadFile(name string) ([]byte, error) {
	if data, ok := p.overlay[name]; ok {
		return data, nil
	}
	return os.ReadFile(name)
}

// Load loads the packages that match the patterns, with the syntax and types
// of everything they import. The program is only complete if there are no
// diagnostics. An error means that nothing could be loaded.
func Load(cfg Config, patterns ...string) (*Program, []Diagnostic, error) {
	dir, err := filepath.Abs(cfg.Dir)
	if err != nil {
		return nil, nil, err
	}
	env := cfg.Env
	if env == nil {
		env = os.Environ()
	}
	goenv, err := readGoEnv(dir, env)
	if err != nil {
		return nil, nil, err
	}
	for _, v := range []string{runtime.Version(), goenv.GOVERSION} {
		if err := checkVersion(v); err != nil {
			return nil, nil, err
		}
	}

	// A flag given to go list replaces the same flag in GOFLAGS.
	tags := cfg.Tags
	if tags == nil {
		list, err := goenv.flag("tags")
		if err != nil {
			return nil, nil, err
		}
		tags = strings.FieldsFunc(list, func(r rune) bool { return r == ',' })
	}
	tags = slices.Concat(zgoTags, tags)
	overlayFile := cfg.Overlay
	if overlayFile == "" {
		if overlayFile, err = goenv.flag("overlay"); err != nil {
			return nil, nil, err
		}
	}
	overlay, err := standardOverlay(goenv)
	if err != nil {
		return nil, nil, err
	}
	files, err := readOverlay(dir, overlayFile)
	if err != nil {
		return nil, nil, err
	}
	maps.Copy(overlay, files)

	pkgs, err := packages.Load(&packages.Config{
		Mode: packages.LoadAllSyntax | packages.NeedModule |
			packages.NeedEmbedFiles | packages.NeedForTest,
		Dir: dir,
		// A GOPACKAGESDRIVER would bypass the go command checked above.
		Env:        append(slices.Clip(env), "CGO_ENABLED=0", "GOPACKAGESDRIVER=off"),
		BuildFlags: []string{"-tags=" + strings.Join(tags, ",")},
		Tests:      cfg.Tests,
		Overlay:    overlay,
	}, patterns...)
	if err != nil {
		return nil, nil, err
	}
	if len(pkgs) == 0 {
		return nil, nil, fmt.Errorf("no packages match %s", strings.Join(patterns, " "))
	}

	var diags []Diagnostic
	if goenv.CGO_ENABLED == "1" {
		diags = cgoFiles(pkgs, goenv, tags, overlay)
	}
	diags = append(diags, packageErrors(pkgs, dir)...)
	if len(diags) == 0 { // the compiler checks directives after the types
		diags = directiveErrors(pkgs, goenv.GOROOT)
	}
	if len(diags) == 0 {
		diags = prepare(pkgs)
	}
	for i := range diags {
		d := &diags[i]
		d.Pos.Filename = shortPath(dir, d.Pos.Filename)
		d.Msg = strings.ReplaceAll(d.Msg, dir+string(filepath.Separator), "")
	}
	slices.SortStableFunc(diags, func(a, b Diagnostic) int {
		return cmp.Or(
			cmp.Compare(a.Pos.Filename, b.Pos.Filename),
			cmp.Compare(a.Pos.Line, b.Pos.Line),
			cmp.Compare(a.Pos.Column, b.Pos.Column),
		)
	})
	return &Program{goenv.GOOS, goenv.GOARCH, cfg.Debug, pkgs, overlay}, diags, nil
}

// SSA builds the SSA form of a program that loaded without diagnostics. Every
// generic function in use is instantiated. The function init of a package only
// initializes that package, once.
func (p *Program) SSA() *ssa.Program {
	mode := ssa.InstantiateGenerics | ssa.BareInits
	if p.Debug {
		mode |= ssa.GlobalDebug
	}
	prog, _ := ssautil.AllPackages(p.Packages, mode)
	prog.Build()
	return prog
}

// goEnv holds the settings of the go command, named as go env names them.
type goEnv struct {
	GOVERSION, GOROOT, GOOS, GOARCH, GOFLAGS, CGO_ENABLED string
}

func readGoEnv(dir string, env []string) (goEnv, error) {
	var e goEnv
	cmd := exec.Command("go", "env", "-json",
		"GOVERSION", "GOROOT", "GOOS", "GOARCH", "GOFLAGS", "CGO_ENABLED")
	cmd.Dir = dir
	cmd.Env = env
	out, err := cmd.Output()
	if err != nil {
		if exit, ok := errors.AsType[*exec.ExitError](err); ok {
			err = fmt.Errorf("%w: %s", err, strings.TrimSpace(string(exit.Stderr)))
		}
		return e, fmt.Errorf("go env: %w", err)
	}
	if err := json.Unmarshal(out, &e); err != nil {
		return e, fmt.Errorf("go env: %w", err)
	}
	return e, nil
}

// flag returns the value of a flag in GOFLAGS, or "".
func (e goEnv) flag(name string) (string, error) {
	value := ""
	for _, f := range strings.Fields(e.GOFLAGS) {
		if strings.ContainsAny(f, `'"`) {
			return "", fmt.Errorf("quotes in GOFLAGS are not supported: %s", e.GOFLAGS)
		}
		f = strings.TrimPrefix(strings.TrimPrefix(f, "-"), "-")
		if v, ok := strings.CutPrefix(f, name+"="); ok {
			value = v
		}
	}
	return value, nil
}

func checkVersion(v string) error {
	// An experiment follows the version after a space.
	release, _, _ := strings.Cut(v, " ")
	if version.Lang(release) != goVersion {
		return fmt.Errorf("zgo needs %s, but this is %s", goVersion, v)
	}
	return nil
}

// deleted is the content of a file that is not there. go/packages cannot delete
// one, but a file that no build selects has the same effect.
var deleted = []byte("//go:build ignore\n\npackage ignore\n")

// A manifest says what the overlay replaces, and has the reason for each.
type manifest struct {
	Packages map[string]string // All Go and assembly files of these go away.
	Files    map[string]string // of other packages
	Deleted  map[string]string
}

func readManifest() (m manifest, err error) {
	data, err := standard.Files.ReadFile(goVersion + "/manifest.json")
	if err == nil {
		err = json.Unmarshal(data, &m)
	}
	return m, err
}

// standardOverlay returns the files of the standard library that zgo replaces.
func standardOverlay(goenv goEnv) (map[string][]byte, error) {
	m, err := readManifest()
	if err != nil {
		return nil, err
	}
	files := make(map[string][]byte)
	source := func(name string) string { return filepath.Join(goenv.GOROOT, "src", filepath.FromSlash(name)) }
	for name := range m.Deleted {
		files[source(name)] = deleted
	}
	for pkg := range m.Packages {
		old, err := os.ReadDir(source(pkg))
		if err != nil {
			return nil, err
		}
		for _, file := range old {
			if ext := filepath.Ext(file.Name()); ext == ".go" || ext == ".s" {
				files[source(path.Join(pkg, file.Name()))] = deleted
			}
		}
	}
	err = fs.WalkDir(standard.Files, goVersion, func(name string, entry fs.DirEntry, err error) error {
		if err != nil || path.Ext(name) != ".go" {
			return err
		}
		files[source(strings.TrimPrefix(name, goVersion+"/"))], err = standard.Files.ReadFile(name)
		return err
	})
	files[source("runtime/version.go")] = fmt.Appendf(nil, "package runtime\n\nconst version = %q\n", goenv.GOVERSION)
	return files, err
}

// readOverlay returns the contents that replace the files named in an overlay
// file, or nil if there is none.
func readOverlay(dir, name string) (map[string][]byte, error) {
	if name == "" {
		return nil, nil
	}
	abs := func(name string) string {
		if filepath.IsAbs(name) {
			return filepath.Clean(name)
		}
		return filepath.Join(dir, name)
	}
	data, err := os.ReadFile(abs(name))
	if err != nil {
		return nil, fmt.Errorf("overlay: %w", err)
	}
	var file struct{ Replace map[string]string }
	if err := json.Unmarshal(data, &file); err != nil {
		return nil, fmt.Errorf("overlay %s: %w", name, err)
	}
	overlay := make(map[string][]byte, len(file.Replace))
	for from, to := range file.Replace {
		if to != "" {
			if overlay[abs(from)], err = os.ReadFile(abs(to)); err != nil {
				return nil, fmt.Errorf("overlay %s: %w", name, err)
			}
			continue
		}
		// An empty replacement deletes the file.
		if ext := filepath.Ext(from); ext != ".go" && ext != ".s" {
			return nil, fmt.Errorf("overlay %s: cannot delete %s: only .go and .s files", name, from)
		}
		overlay[abs(from)] = deleted
	}
	return overlay, nil
}

// cgoFiles reports the files that stock Go would compile with cgo. Without
// cgo the go command leaves them out, which could change what the program
// does. A file with a cgo build constraint is not reported: its package says
// what to do without cgo. The standard library works without cgo.
func cgoFiles(pkgs []*packages.Package, goenv goEnv, tags []string, overlay map[string][]byte) []Diagnostic {
	ctxt := build.Default
	ctxt.GOOS = goenv.GOOS
	ctxt.GOARCH = goenv.GOARCH
	ctxt.BuildTags = tags
	ctxt.CgoEnabled = false
	ctxt.OpenFile = func(name string) (io.ReadCloser, error) {
		if data, ok := overlay[name]; ok {
			return io.NopCloser(strings.NewReader(string(data))), nil
		}
		return os.Open(name)
	}
	goroot := filepath.Join(goenv.GOROOT, "src") + string(filepath.Separator)

	var diags []Diagnostic
	seen := make(map[string]bool) // test variants share files
	for p := range packages.Postorder(pkgs) {
		for _, name := range p.IgnoredFiles {
			if filepath.Ext(name) != ".go" || seen[name] || strings.HasPrefix(name, goroot) {
				continue
			}
			seen[name] = true
			if ok, err := ctxt.MatchFile(filepath.Split(name)); !ok || err != nil {
				continue // left out by a build constraint
			}
			var src any
			if data, ok := overlay[name]; ok {
				src = data
			}
			fset := token.NewFileSet()
			f, err := parser.ParseFile(fset, name, src, parser.ImportsOnly)
			if err != nil {
				continue // the go command reports it
			}
			for _, imp := range f.Imports {
				if path, err := strconv.Unquote(imp.Path.Value); err == nil && path == "C" {
					diags = append(diags, Diagnostic{
						Pos: fset.Position(imp.Pos()),
						Msg: "cgo is not supported yet; set CGO_ENABLED=0 to build without this file",
					})
				}
			}
		}
	}
	return diags
}

// packageErrors returns the errors that loading left in the packages and in
// everything they import, leaving out those that can follow from an earlier
// one. Like go build, it reports type errors only in a package that was found
// and parsed, and whose imports have no errors. Like go vet, it reports one
// syntax error for each file.
func packageErrors(pkgs []*packages.Package, dir string) []Diagnostic {
	position := func(s string) token.Position {
		pos := parsePosition(s)
		if pos.IsValid() && !filepath.IsAbs(pos.Filename) {
			pos.Filename = filepath.Join(dir, pos.Filename)
		}
		return pos
	}

	var diags []Diagnostic
	failed := make(map[*packages.Package]bool)
	seen := make(map[Diagnostic]bool)  // test variants repeat errors
	notParsed := make(map[string]bool) // files with a syntax error
	for p := range packages.Postorder(pkgs) {
		skipTypes := false
		for _, imp := range p.Imports {
			skipTypes = skipTypes || failed[imp]
		}
		failed[p] = skipTypes || len(p.Errors) > 0
		for _, e := range p.Errors {
			skipTypes = skipTypes || e.Kind != packages.TypeError
		}

		var found []Diagnostic
		for _, e := range p.Errors { // in the order list, parse, type
			d := Diagnostic{Pos: position(e.Pos), Msg: e.Msg}
			switch e.Kind {
			case packages.ParseError:
				if notParsed[d.Pos.Filename] {
					continue
				}
				notParsed[d.Pos.Filename] = true
				// The go command may have reported the same error.
				if slices.ContainsFunc(found, func(f Diagnostic) bool { return f.Pos == d.Pos }) {
					continue
				}
			case packages.TypeError:
				if skipTypes {
					continue
				}
				// go/types reports the details of an error as more errors.
				if detail, ok := strings.CutPrefix(d.Msg, "\t"); ok && len(found) > 0 {
					found[len(found)-1].Msg += "\n\t" + d.Pos.String() + ": " + detail
					continue
				}
			}
			if !d.Pos.IsValid() {
				d.Msg = p.ID + ": " + d.Msg
			}
			found = append(found, d)
		}
		for _, d := range found {
			if !seen[d] {
				seen[d] = true
				diags = append(diags, d)
			}
		}
	}
	return diags
}

// parsePosition parses "file:line:col" or "file:line". Anything else has no
// position.
func parsePosition(s string) token.Position {
	var nums []int
	for len(nums) < 2 {
		i := strings.LastIndexByte(s, ':')
		if i < 0 {
			break
		}
		n, err := strconv.Atoi(s[i+1:])
		if err != nil {
			break
		}
		nums = append(nums, n)
		s = s[:i]
	}
	switch len(nums) {
	case 1:
		return token.Position{Filename: s, Line: nums[0]}
	case 2:
		return token.Position{Filename: s, Line: nums[1], Column: nums[0]}
	}
	return token.Position{}
}

// shortPath returns name relative to dir if that is shorter, as go does.
func shortPath(dir, name string) string {
	if rel, err := filepath.Rel(dir, name); err == nil && len(rel) < len(name) {
		return rel
	}
	return name
}
