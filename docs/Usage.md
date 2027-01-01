---
title: Usage
tags:
  - zgo
  - guide
---

# Usage

> [!warning]
> zgo compiles a small part of Go so far. The commands below are all that exist. The planned
> command line (`zgo run`, `zgo test`, `zgo env`, more of `zgo build` and `zgo dump`) is in
> [PLAN.md, section 12.1](../PLAN.md#121-driver).

There are no releases and no install step. Build from source as [[Build]] describes; the
programs are then in `zig-out/bin`.

## zgo

```
Usage: zgo <command>

Commands:
  build [-o file] [-O0|-O1|-O2|-O3] [-g] [-m] [-rcdebug] [-stack=size] [package or files]
           make an executable from a main package and what it imports;
           the default is -O2 and the package in the current directory
           -g keeps what a debugger needs
           -m prints which objects of the package are on the stack, and
              why the others are on the heap
           -rcdebug finds wrong counts of references while the program runs
           -stack sets the size of the stacks of goroutines
  dump gsir [packages]
           print what the frontend makes of the packages, as text;
           GOOS and GOARCH select the target, as for the go command
  dump missing [packages]
           print the functions and variables that the packages and their
           imports declare, and that zgo does not have
  dump mir [packages or file]
           print the MIR of the packages with the counts of references;
           a file with the text of MIR, which ends in .mir, is checked
  help     print this help
  version  print the versions of zgo and of the toolchain that built it
```

`zgo version` prints four lines: `zgo`, `zig`, `llvm` and `go`, each followed by a version. The
LLVM version is that of the library the process runs with.

`zgo build` compiles a package `main` and everything it imports for the host. The executable goes to the current
directory, with the name that stock Go gives it: the last part of the import path, or the name of the first file
without `.go`. It needs `zig` on `PATH`, whose `zig cc` links the program. There is no cache yet, so each build compiles
everything. What zgo does not support yet is an error with the position in the source:

```
example.com/hello/main.go:9:2: makemap is not supported yet
```

The linker finds out which functions a program needs that stock Go has in assembly or in its runtime. Those that zgo does
not have are errors, too:

```
runtime/missing.go:45:6: runtime.Caller has no implementation in zgo
```

That includes everything that needs `os` or `fmt`, so a program can only write to stderr, with `print` and `println`.
[[Modules#Lowering and code generation]] lists what works.

With `-m` it writes to stderr where the objects of the package `main` are, one line for each place that makes some:

```
example.com/graphs/main.go:37:13: example.com/graphs.graph is on the stack
example.com/graphs/main.go:39:32: example.com/graphs.vertex is on the heap: stored in memory that stays at example.com/graphs/main.go:39:17
```

[[mir#Objects in the frame]] says how zgo decides. Two kinds of objects are missing, as with `go build -gcflags=-m`: the larger
arrays that `append` makes, and everything that the compiler has added.

With `-g` a debugger can stop on a line of the source and show the backtrace, also through calls that LLVM has inlined.
On Linux the information is in the executable. On macOS `dsymutil`, which comes with Xcode and its command line tools,
puts it into `OUTPUT.dSYM` next to it. Functions have the names of `runtime.FuncForPC` (`main.(*T).Method`,
`main.f.func1`), and `-O0` keeps the code in the order of the source.

Variables are in it too: parameters, those of a function and of the functions around it, and those of packages, by their names
alone. Debuggers show them as in C. A string is a struct with `str` and `len`, a slice one with `array`, `len` and `cap`, an
interface a pair of pointers, and a map, channel or function one pointer. After `-O1` and above many have no value:

```bash
zgo build -O0 -g -o hello .
lldb -o 'breakpoint set -f main.go -l 9' -o run -o 'frame variable' hello
gdb -ex 'break main.go:9' -ex run -ex 'info locals' hello
```

With `-rcdebug` the program checks the counts of references, and every address before it uses it. It ends with exit code 2
at the first use of an object that is freed, and prints where that happens, where the object was made and where it lost its
last reference. When it comes to its end, it reports the objects that are left. Reference cycles are among them, which zgo does
not free yet, but they do not change the exit code. This is for mistakes of zgo, of `unsafe` and of C, and the program is a lot slower and needs more memory:

```
fatal error: rcdebug: release of a freed object
```

[[arc#Debugging]] says what it finds.

A program that a panic ends prints the stack trace that stock Go prints, also without `-g` and after LLVM has inlined calls.
The arguments of functions are not in it, only `(...)`:

```
panic: runtime error: index out of range [5] with length 2

goroutine 1 [running]:
main.(*list).at(...)
	/home/me/hello/main.go:7
main.main(...)
	/home/me/hello/main.go:15 +0x44
```

A goroutine has a stack of 256 KiB, and that of `main` has 8 MiB. `-stack=1MiB` chooses another size for a program, and
`ZGOSTACK=1MiB` in the environment for one run, from 64 KiB to 1 GiB. A stack does not grow: a goroutine that needs more ends the
program with the error `stack overflow` of stock Go. [[goroutines]] has the details.

`GOMAXPROCS=4` in the environment sets how many goroutines can run at the same time, as in stock Go. The default is the number
of CPUs.

`zgo dump gsir` runs the `zgo-front` next to it on the packages, checks the [[gsir|GSIR]] files and
prints their text form. Without packages it takes the one in the current directory, as the go
command does. Build tags and an overlay come from `GOFLAGS`.

`zgo dump missing` prints the lines of these errors for all packages that the given ones import, whether a program would need
the functions or not. [[overlay]] is where zgo gets new ones.

`zgo dump mir` prints the text form of [[mir|MIR]] of the packages for the host, as the backend gets it: with all counts. If it
gets a file whose name ends in `.mir` instead, it reads the text, checks it and prints it.

| Exit code | Meaning |
| --- | --- |
| 0 | The command ran. |
| 1 | `build` or `dump` failed: the source has errors or something that zgo does not support, or `zgo-front` did not run or wrote a wrong file, the text of MIR is wrong, or the program could not be linked. |
| 2 | No command, an unknown command, or an unexpected argument. The message goes to stderr. |

## zgo-front

```
usage: zgo-front <command>

Commands:
  load [-tags list] [-test] [-overlay file] [packages]
           load packages and everything they import, and report errors;
           GOOS and GOARCH select the target, as for the go command
  encode [-tags list] [-overlay file] [-text] -o directory [packages]
           load them like that, write each as path.gsir to the directory, and
           print the names of the files of the packages on the command line;
           an upper-case letter in a path becomes ! and the lower-case one;
           -text also writes the text form as path.txt
  version  print the version of Go that built zgo-front
```

`zgo-front load` loads and type-checks the packages, prints one line per error to stderr and
builds the SSA form if there are none. It writes no output file. `zgo-front encode` also writes a
[[gsir|GSIR]] file for each package and everything it imports. If there is an error, it writes none. The file `:directories`
has a line for each directory with source files: its name in the positions of GSIR, a tab, and its path.

| Flag | Meaning |
| --- | --- |
| `-tags list` | Build tags, separated by commas. Without it they come from `GOFLAGS`. The tags `zgo`, `purego` and `noasm` are always set. |
| `-test` | Also load the test variants of the packages. Only for `load`. |
| `-overlay file` | A file in the format of `go build -overlay`. Without it, it comes from `GOFLAGS`. |
| `-text` | Also write the text form of each package. Only for `encode`. |
| `-o directory` | Where `encode` writes the files. It makes directories that do not exist. |

| Exit code | Meaning |
| --- | --- |
| 0 | The packages loaded without errors, and `encode` wrote all files. |
| 1 | The source has errors, nothing could be loaded, or a file could not be written. |
| 2 | Wrong usage. |

It needs the `go` command of Go 1.27 on `PATH`, in any patch version. With cgo enabled in the
environment, a file that stock Go would compile with cgo is an error with the message
`cgo is not supported yet; set CGO_ENABLED=0 to build without this file`.

## Run-pass tests

```
mise run test                 # all tests
mise run test -- map          # map.go, or every program with "map" in its name
mise run test -- test/run/map.go
```

[[test/README|Tests]] explains how to write a program for `test/run`, the directives it can
carry and what each kind of failure means.

## arc-cost

The benchmark of [[arc-cost|the T04 spike]]. Run it through the build:

```
zig build bench-arc-cost
zig build bench-heap
zig build arc-cost -- report samples.tsv
```

`bench-arc-cost` runs the full benchmark with 10 samples and prints them as tab-separated
values. `bench-heap` does the same for the workloads that compare the [[heap]] with other allocators. `arc-cost -- <arguments>` passes the arguments to the program:

```
usage: arc-cost bench <go program> <samples> <small|full|heap>
       arc-cost report <samples.tsv>
       arc-cost one <workload> <variant> <a> <b>
       arc-cost counts
```

| Command | What it does |
| --- | --- |
| `bench` | Runs every workload in every variant, each in its own process, and prints the raw samples. |
| `report` | Prints such samples as Markdown tables. |
| `one` | Runs one variant: prints its checksum, wall and CPU nanoseconds, and peak resident bytes. |
| `counts` | Prints allocations and count operations for each workload. |

The samples behind the published results are in [docs/spikes/arc-cost](spikes/arc-cost).
