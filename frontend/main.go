// Command zgo-front loads and type-checks Go packages for the zgo backend.
package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"

	"github.com/pyrlyn/zgo/frontend/emit"
	"github.com/pyrlyn/zgo/frontend/load"
	"golang.org/x/tools/go/packages"
)

const usage = `usage: zgo-front <command>

Commands:
  load [-tags list] [-test] [-overlay file] [packages]
           load packages and everything they import, and report errors;
           GOOS and GOARCH select the target, as for the go command
  encode [-tags list] [-overlay file] [-g] [-text] -o directory [packages]
           load them like that, write each as path.gsir to the directory, and
           print the names of the files of the packages on the command line;
           an upper-case letter in a path becomes ! and the lower-case one;
           -g also writes the names of local variables, for debuggers;
           -text also writes the text form as path.txt
  version  print the version of Go that built zgo-front
`

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) > 0 && (args[0] == "load" || args[0] == "encode") {
		return runLoad(args[0], args[1:], stdout, stderr)
	}
	if len(args) != 1 || args[0] != "version" {
		fmt.Fprint(stderr, usage)
		return 2
	}
	fmt.Fprintf(stdout, "zgo-front built with %s\n", runtime.Version())
	return 0
}

func runLoad(command string, args []string, stdout, stderr io.Writer) int {
	var cfg load.Config
	var out string
	var text bool
	flags := flag.NewFlagSet(command, flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() { fmt.Fprint(stderr, usage) }
	flags.Func("tags", "", func(list string) error {
		cfg.Tags = strings.FieldsFunc(list, func(r rune) bool { return r == ',' })
		return nil
	})
	if command == "encode" {
		flags.StringVar(&out, "o", "", "")
		flags.BoolVar(&text, "text", false, "")
		flags.BoolVar(&cfg.Debug, "g", false, "")
	} else {
		flags.BoolVar(&cfg.Tests, "test", false, "")
	}
	flags.StringVar(&cfg.Overlay, "overlay", "", "")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if command == "encode" && out == "" {
		fmt.Fprint(stderr, usage)
		return 2
	}

	prog, diags, err := load.Load(cfg, flags.Args()...)
	if err == nil && len(diags) == 0 {
		if command == "encode" {
			diags, err = encode(cfg, prog, out, text, stdout)
		} else {
			prog.SSA()
		}
	}
	if err != nil {
		fmt.Fprintf(stderr, "zgo-front: %v\n", err)
		return 1
	}
	for _, d := range diags {
		fmt.Fprintln(stderr, d)
	}
	if len(diags) > 0 {
		return 1
	}
	return 0
}

// directoriesFile is where encode writes [emit.Program.Directories]. No import
// path has a colon.
const directoriesFile = ":directories"

// encode writes the packages of a program to a directory, or nothing if
// there are diagnostics. It prints the files of the packages that were asked for.
//
// A main package also needs package runtime, which has what the runtime of zgo calls.
// If nothing imports that, it is loaded on its own, as the go command accepts no
// other package next to the files of one.
func encode(cfg load.Config, prog *load.Program, dir string, text bool, stdout io.Writer) ([]load.Diagnostic, error) {
	files := make(map[string][]byte)
	var diags []load.Diagnostic
	var dirs []byte
	add := func(prog *load.Program) {
		p := emit.NewProgram(prog)
		for _, pkg := range p.Packages() {
			name := fileName(pkg.PkgPath)
			if files[name+".gsir"] != nil {
				continue
			}
			file, found := p.Encode(pkg)
			diags = append(diags, found...)
			files[name+".gsir"] = file.Encode()
			if text {
				files[name+".txt"] = []byte(file.Text())
			}
		}
		dirs = append(dirs, p.Directories()...)
	}
	add(prog)
	isMain := func(pkg *packages.Package) bool { return pkg.Name == "main" }
	if len(diags) == 0 && files["runtime.gsir"] == nil && slices.ContainsFunc(prog.Packages, isMain) {
		lib, found, err := load.Load(load.Config{Dir: cfg.Dir, Env: cfg.Env, Debug: cfg.Debug}, "runtime")
		if err != nil || len(found) > 0 {
			return found, err
		}
		add(lib)
	}
	if len(diags) > 0 {
		return diags, nil
	}
	for name, data := range files {
		name = filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(name), 0o777); err != nil {
			return nil, err
		}
		if err := os.WriteFile(name, data, 0o666); err != nil {
			return nil, err
		}
	}
	if err := os.WriteFile(filepath.Join(dir, directoriesFile), dirs, 0o666); err != nil {
		return nil, err
	}
	for _, pkg := range prog.Packages {
		fmt.Fprintln(stdout, fileName(pkg.PkgPath)+".gsir")
	}
	return nil, nil
}

// fileName returns the name for the files of a package, without the extension.
// Like the module cache, it keeps paths apart on file systems that ignore the
// case.
func fileName(path string) string {
	var name strings.Builder
	for _, r := range path {
		if r >= 'A' && r <= 'Z' {
			name.WriteByte('!')
			r += 'a' - 'A'
		}
		name.WriteRune(r)
	}
	return filepath.FromSlash(name.String())
}
