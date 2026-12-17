// Command zgo-front loads and type-checks Go packages for the zgo backend.
//
// Writing them as GSIR is task T07. Until then it only reports errors.
package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"

	"github.com/pyrlyn/zgo/frontend/load"
)

const usage = `usage: zgo-front <command>

Commands:
  load [-tags list] [-test] [-overlay file] [packages]
           load packages and everything they import, and report errors;
           GOOS and GOARCH select the target, as for the go command
  version  print the version of Go that built zgo-front
`

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) > 0 && args[0] == "load" {
		return runLoad(args[1:], stderr)
	}
	if len(args) != 1 || args[0] != "version" {
		fmt.Fprint(stderr, usage)
		return 2
	}
	fmt.Fprintf(stdout, "zgo-front built with %s\n", runtime.Version())
	return 0
}

func runLoad(args []string, stderr io.Writer) int {
	var cfg load.Config
	flags := flag.NewFlagSet("load", flag.ContinueOnError)
	flags.SetOutput(stderr)
	flags.Usage = func() { fmt.Fprint(stderr, usage) }
	flags.Func("tags", "", func(list string) error {
		cfg.Tags = strings.FieldsFunc(list, func(r rune) bool { return r == ',' })
		return nil
	})
	flags.BoolVar(&cfg.Tests, "test", false, "")
	flags.StringVar(&cfg.Overlay, "overlay", "", "")
	if err := flags.Parse(args); err != nil {
		return 2
	}

	pkgs, diags, err := load.Load(cfg, flags.Args()...)
	if err != nil {
		fmt.Fprintf(stderr, "zgo-front: %v\n", err)
		return 1
	}
	if len(diags) > 0 {
		for _, d := range diags {
			fmt.Fprintln(stderr, d)
		}
		return 1
	}
	load.SSA(pkgs)
	return 0
}
