# Tests

`test/run` holds Go programs that stock Go and zgo must run alike. The harness,
`test/harness.zig`, builds each one with `go` and with zgo at every optimization
level, runs the results, and compares the exit code and stdout. At the highest
level it does so again with `zgo build -rcdebug`, which finds wrong counts of
references.

```
mise run test                 # all tests
mise run test -- map          # map.go, or every program with "map" in its name
mise run test -- test/run/map.go
```

A failure comes with a command that repeats it. The built programs stay in
`zig-out/test-run`.

## Tests of Go's standard library

`zig build std-tests` runs tests that the Go toolchain has for its own packages, and `-- strings` selects one package.
[std](std) makes a program of the tests of each package in `packages.go`, in `zig-out/std-tests`, and the harness
compares them like those in `test/run`.

- zgo cannot compile `testing`, `fmt`, `reflect`, `os` and `io/fs` yet. `std/testdata` has small packages that the tests import
  instead.
- Benchmarks, fuzz tests and examples are left out, and `packages.go` has the reason for each test that is.
- `testing.AllocsPerRun` always returns 0, so nothing checks how many objects a function makes.

## Programs

A program is a Go file, or a directory that is a module with a `main.go`. It
gets no arguments and an empty stdin, has 10 seconds to finish, and runs at the
same time as others, so it must not depend on timing or on shared files.

## Directives

Comments above the package clause of the file, or of `main.go`, can hold one
directive per line:

| Directive | Meaning |
| --- | --- |
| `// exit: 2` | The expected exit code. The default is 0. |
| `// opt: 0 2` | The optimization levels, from 0 to 3. The default is `0 2`. |
| `// stderr` | Compare stderr too. `println` writes to it, so a program that does and ends with 0 needs this. With another exit code, a difference in stderr is allowed without it. In a stack trace, only the functions, files and lines count, and which goroutine is the first. For functions of the runtime, such as `panic` and `sync.runtime_notifyListWait`, the file does not count. |
| `// processors: 1` | The value of `GOMAXPROCS`. The default is that of the machine. |
| `// cyclic` | The program leaks reference cycles, and `-rcdebug` must report them. All others fail if objects are left when they end, which `ZGODEBUG=leakcheck=1` finds too. |
| `// unsupported: <reason>` | `zgo build` must refuse the program with a message. |
| `// differs: <reason>` | zgo behaves differently on purpose (`PLAN.md`, section 10). Its output must match `<program>.stdout` and, with `// stderr`, `<program>.stderr`; for example, `map.go.stdout`. |

An unknown `// word:` line and a malformed directive are errors, so that a typo
cannot weaken a test. For the same reason, a line of prose there must not start
with the name of a directive.

## Failures

| Failure | Meaning |
| --- | --- |
| build failed | zgo refused the program, or wrote nothing that runs. |
| wrong output, wrong stderr, wrong exit code | The program ended, but not as it does with Go. |
| hang | zgo or the program did not end before the timeout. |
| crash | A signal ended zgo or the program. |
| leak | `-rcdebug` has a report about objects that are left. |
| stale marker | An `unsupported` program builds, a `differs` program behaves like Go, or a `cyclic` one leaves no cycles. Remove the marker. |
| bad test | The directives are wrong, or stock Go does not do what they say. |
