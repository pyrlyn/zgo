---
title: Modules
tags:
  - zgo
  - module
---

# Modules

One section per part of the repository that holds code. The last section lists the directories
that are placeholders. [[Architecture]] shows how the parts are meant to fit together.

## zgo driver

- **Path:** [src/main.zig](../src/main.zig), [src/build.zig](../src/build.zig), [src/dump.zig](../src/dump.zig),
  [src/front.zig](../src/front.zig), [src/missing.zig](../src/missing.zig)
- **Purpose:** the `zgo` command line. It has the commands `build`, `dump`, `help` and `version`.
- **Entry points:** `main` sets up buffered stdout and stderr; `run` handles one command line and
  returns the exit code, which keeps it testable without a process. `Front.run` in `front.zig` runs `zgo-front` with
  a new directory for its files, and `Front.deinit` removes the directory. `build.run` makes an object from each
  package in there, one after the other, and one with the function `zgo_main`, which initializes the packages in
  the [[gsir#Packages|order of stock Go]] and calls `main.main`. `zig cc` links them with `libzgort.a`. If a symbol is missing, `Symbols` in `missing.zig`
  says where the source declares it.
- **Depends on:** the GSIR reader, lowering and code generation; the `zgo-front` next to the executable,
  `../lib/libzgort.a` and the `zig` on `PATH` at run time; the LLVM
  binding, for the LLVM version; and the `versions` options module that
  [build.zig](../build.zig) generates with the zgo version (from
  [build.zig.zon](../build.zig.zon)) and the Go version (from `go env GOVERSION` in `frontend`).

## LLVM binding

- **Path:** [src/codegen/llvm](../src/codegen/llvm)
- **Purpose:** access to the LLVM 22 C API.
- **Files:** `c.zig` declares the subset of the C API that zgo uses, by hand. `llvm.zig` is the
  typed wrapper that other files use.
- **Entry points in `llvm.zig`:**
  - `version()`: the version of the LLVM library the process runs with.
  - `Context`: one per worker thread; records LLVM's message when a call fails.
  - `TargetMachine`: a target triple (the host by default), CPU, features and optimization level.
  - `Module`: `addFunction`, `verify`, `runPasses` (a pipeline in the syntax of `opt -passes`),
    `writeObject`, `writeBitcode`, `writeText`.
  - `Builder`: `startBlock`, `ret`, `alloca`, `load`, `store`.
  - `functionType`, `constInt`.
- **Ownership:** every type with a `deinit` owns an LLVM handle. Release builders and modules
  first, then the target machine, then the context.
- **Depends on:** the LLVM shared libraries that `llvm-config` describes, and libc.
- **Tests:** in `llvm.zig`. One builds a module that returns 42, links it with `zig cc` and runs
  it. Others cover invalid IR, invalid inline assembly, pass pipelines, bitcode and object files
  for `arm64-apple-macosx`, `x86_64-apple-macosx`, `aarch64-linux-gnu` and `x86_64-linux-gnu`.

## zgo-front

- **Path:** [frontend](../frontend), a Go module (`github.com/pyrlyn/zgo/frontend`).
- **Purpose:** loads and type-checks Go packages, and writes them as [[gsir|GSIR]] for the backend.
- **Entry points:**
  - [frontend/main.go](../frontend/main.go): the commands `load`, `encode` and `version`; see [[Usage]].
  - [frontend/load/load.go](../frontend/load/load.go): package `load`.
    - `Config`: directory, environment, build tags, test variants and an overlay file.
    - `Load(cfg, patterns...)`: returns a `Program` with the packages, the syntax and types of
      everything they import, and a sorted list of `Diagnostic` values. The program is complete
      only if there are no diagnostics. `gossa.go` then changes the syntax trees where `go/ssa`
      would build something else than the language says ([[go-ssa-audit]]).
    - `Program.SSA()`: builds the SSA form of the packages and of everything they import.
    - `ReadDirectives(pkg)`: what `//go:linkname`, `//go:noescape`, `//go:uintptrescapes` and
      `//go:embed` say about the functions and variables of a package.
  - [frontend/emit](../frontend/emit): package `emit`. `gsir.go` has the contents of a file and
    writes them, `text.go` prints them, `encode.go` and `body.go` make them from `go/ssa`.
    - `NewProgram(prog)` and `Program.Packages()`: every package that needs a file.
    - `Program.Encode(pkg)`: returns a `File` and what GSIR rejects.
    - `File.Encode()` and `File.Text()`: the bytes and the text form.
- **Behaviour worth knowing:**
  - Type errors are reported only in a package that was found and parsed and whose imports have
    no errors, as `go build` does. One syntax error is reported for each file.
  - The files of [[overlay]] replace those of the standard library.
  - The overlay file has the format of `go build -overlay`. An empty replacement deletes a file,
    which is supported for `.go` and `.s` files only.
  - Tags and the overlay come from `GOFLAGS` when the configuration does not set them. Quotes in
    `GOFLAGS` are not supported.
- **Depends on:** `golang.org/x/tools` (`go/packages`, `go/ssa`) and the `go` command at run time.
- **Tests:** [frontend/load/load_test.go](../frontend/load/load_test.go) and
  [frontend/main_test.go](../frontend/main_test.go). The `txtar` files in
  [frontend/load/testdata/broken](../frontend/load/testdata/broken) are programs with errors.
  Those in [frontend/emit/testdata](../frontend/emit/testdata) end with the text form they should
  have; `go test ./emit -update` writes it. Other tests encode `net/http` with everything it imports
  twice for Linux x86_64 and macOS arm64, check that the files agree with each other, and compare
  [[gsir]] with `go/ssa` and with the output for its examples.

## GSIR reader

- **Path:** [src/gsir](../src/gsir)
- **Purpose:** reads the files of `zgo-front`, which [[gsir]] specifies. A file is untrusted input.
- **Entry points in `gsir.zig`:** the types of the contents (`File`, `Type`, `Function`,
  `Instruction` and others), and
  - `decode(arena, bytes, problem)`: returns a `File`, which refers to `bytes`. Every index in it
    is inside its table.
  - `verify(arena, gpa, file, problem)`: checks everything else. Later stages can rely on it.
  - `writeText(gpa, file, writer)`: prints a verified file in the same text form as `File.Text` of
    the frontend.
  - A bad file is `error.BadGsir`, and `problem` says where and why.
- **Files:** `decode.zig` finds the parts of an entry from the Zig types, so the order of the
  fields in `gsir.zig` is the order in the file. `verify.zig` and `text.zig` are the other two.
- **Depends on:** the Zig standard library only.
- **Tests:** `test.zig`. They run `zgo-front` on the programs in
  [frontend/emit/testdata](../frontend/emit/testdata) and on `net/http` with everything it imports
  and compare the text; damage the files in thousands of ways; and break each rule of the verifier.

## Layouts and type descriptors

- **Path:** [src/lower/layout.zig](../src/lower/layout.zig), [src/lower/symbol.zig](../src/lower/symbol.zig),
  [src/codegen/llvm/descriptor.zig](../src/codegen/llvm/descriptor.zig)
- **Purpose:** size, alignment, offsets and references of Go types as stock Go has them, and the descriptors and itabs that the
  runtime reads. [[arc]] specifies both.
- **Entry points:** `Layouts.init` computes those of a verified GSIR file; `of` and `pointers` return them.
  `Symbols` has the names of descriptors and itabs, and says which module writes them.
  `Descriptors.get` returns the address of a descriptor in an LLVM module, `addItab` writes an itab, and `finish` the
  contents of the descriptors.
- **Depends on:** the GSIR reader, the LLVM binding and `runtime/abi.zig`.
- **Tests:** in `layout.zig`, and `descriptor_test.zig` with the programs in [test/layout](../test/layout), which compares
  1,200 generated types with stock Go for four targets.

## Lowering and code generation

- **Path:** [src/lower/lower.zig](../src/lower/lower.zig), [src/lower/closure.zig](../src/lower/closure.zig),
  [src/mir/static.zig](../src/mir/static.zig),
  [src/codegen/llvm/function.zig](../src/codegen/llvm/function.zig),
  [src/codegen/llvm/object.zig](../src/codegen/llvm/object.zig)
- **Purpose:** the functions and variables of a package, from GSIR to [[mir|MIR]] and from there to LLVM IR. [[abi]] specifies how
  they call each other.
- **Entry points:** `lower(arena, gpa, file, problem)` returns the MIR module of a verified GSIR file, the types whose
  descriptors and itabs it needs, and whether `path.init` has something to do. For that function it calls `static.evaluate`, which
  moves the values of package-level variables to [[mir#Static data|static data]].
  `generate(module, gpa, mir_module, debug, problem)` adds the functions and data of a verified MIR module to an LLVM module.
  `object.make` does all that LLVM has to do for a MIR module, and returns the bytes of the object file.
- **Behaviour worth knowing:** both support numbers, control flow, direct calls, memory, package-level variables, `print`, arrays, structs, strings, slices,
  closures, function values, interfaces and `defer` so far. Anything else is `error.Unsupported`, and `problem` names it, in lowering with the
  position in the source. Nothing counts references yet.
- **Debug information:** [title.zig](../src/lower/title.zig) gives functions the names of `gc`, as if that inlined nothing.
  [debug.zig](../src/codegen/llvm/debug.zig) makes DWARF 4 from them and from the positions of MIR. Its language is C99, because LLDB
  skips the functions of a language that it does not know, such as Go. Positions have the paths of `-trimpath`; `zgo-front encode`
  writes the real directories to the file `:directories`, which has them for the DWARF. Without `-g`
  the linker for macOS removes it, and a Linux program keeps the lines.
  With `-g` lowering copies each variable to memory of its own in the frame when it gets a value, because SSA has no variables.
  LLVM's passes make values of that memory again. [debug_type.zig](../src/codegen/llvm/debug_type.zig) describes the types.
- **Stack traces:** after LLVM's passes, `Debug.numberCalls` gives each place with a call in a function a number, and
  LLVM writes these numbers into the line table as discriminators. [lines.zig](../src/codegen/llvm/lines.zig) reads them back
  from the object, and [table.zig](../src/codegen/llvm/table.zig) makes a second object with the
  [[abi#Stack traces|tables of the runtime]].
- **Depends on:** the GSIR reader, type layouts, MIR and the LLVM binding.
- **Tests:** in `lower.zig`, and `function_test.zig`, which compiles the packages of three programs, runs them with and
  without LLVM's optimizations, and compares what they print with stock Go. [test/scalars](../test/scalars) has every
  operator for every type of number with values such as the smallest and the largest, which are about 300,000 results.
  [test/checks](../test/checks) has everything that can panic, and starts a process for each call.
  [test/data](../test/data) works with strings, slices, structs and arrays, and prints about 5,000 results.
  `lines.zig` reads the objects of three targets. `title.zig` compares the names with those that [test/names](../test/names) prints when stock Go builds it, and
  [test/debug](../test/debug) stops in LLDB and GDB, whichever can start a program, at `-O0` and `-O2`, and reads variables at `-O0`.
  [test/rcdebug](../test/rcdebug) makes each mistake that `-rcdebug` finds.
  [test/bench/counts](../test/bench/counts) has programs whose [[counts|counts of references]] are compared with a table.

## Runtime

- **Path:** [runtime](../runtime)
- **Purpose:** the part of a compiled program that is not Go.
- **Files:** `entry.zig` is the root of the static library `libzgort.a`, with the function `main` and the arguments of the
  program. `runtime.zig` has everything else, and is the root of the tests. `abi.zig` declares what the compiler and the runtime share, and is also a module
  of the compiler. `compare.zig` has the comparisons and hashes to which type descriptors refer, `interface.zig` finds and keeps itabs, `arithmetic.zig` has the
  division of complex numbers, `memory.zig` new objects, `rc/objects.zig` [[arc#Counts|their counts]], `rcdebug.zig` and `rc/debug.zig` [[arc#Debugging|the checks of them]], and
  `alloc/heap.zig` the memory for them, which [[heap]] describes, `slice.zig` and `string.zig` what Go does with slices
  and strings, `atomic.zig` [[sync#References that change|references that several threads change]], `print.zig` the builtins `print` and `println`, `panic.zig` panics, `recover` and `Goexit`, `reflection.zig` what packages need for values of any type, and
  `trace.zig` its stack trace. `sched/` has the stacks of [[goroutines]], the switch between them, the scheduler and the [[sync#Semaphores|semaphores]], `chan/` has [[channels]], `map/` has [[maps]], for which `random.zig` makes random numbers, and `timer/` and `netpoll/` have [[timers]]. `signal.zig` has [[signals]].
- **Depends on:** the Zig standard library, and libc for the start of the program.
- **Tests:** in the files, and the programs of [test/run](../test/run) and [test/entry](../test/entry).
  [test/stack](../test/stack) overflows stacks, [test/goroutines](../test/goroutines) parks 100,000 goroutines, and
  [test/scheduler](../test/scheduler) lets many of them pass objects through channels, semaphores and shared references in several threads, and
  [test/network](../test/network) lets them sleep and use TCP. [test/calls](../test/calls) lets them wait in calls of the system, and
  [test/signals](../test/signals) sends signals to programs.

## MIR

- **Path:** [src/mir](../src/mir), and [src/graph.zig](../src/graph.zig) for GSIR too
- **Purpose:** the form of a program in which references are counted, which [[mir]] describes. `ownership.zig` places
  [[mir#Counting|the counts]], `escape.zig` puts [[mir#Objects in the frame|objects in the frame]], and `borrow.zig` finds out [[mir#Counts that are not needed|where none are needed]].
  `unwind.zig` finds the functions that [[mir#Panics|no panic leaves]].
- **Entry points in `mir.zig`:** the types of the contents (`Module`, `Function`, `Op` and others),
  `Builder`, and
  - `parse(arena, text, problem)` and `write(module, writer)`: the text form.
  - `verify(gpa, module, problem)`: checks the rules of the note.
  - `runPasses(gpa, module, passes, problem)`: runs passes, with the verifier between them in a debug
    build.
  - `Liveness`: which values are used later. `Graph` and `Loops` in `graph.zig` have the dominators
    and the loops.
  - A bad module or text is `error.BadMir`, and `problem` says where and why.
- **Files:** `text.zig` finds the syntax of an operation from its Zig type. `match.zig` compares a
  text with the patterns of a golden test.
- **Depends on:** the Zig standard library only.
- **Tests:** `test.zig`, with the texts in `testdata`. They print and read random modules, break each
  rule of the verifier, and compare the analyses with their definitions on random functions.

## Run-pass harness

- **Path:** [test/harness.zig](../test/harness.zig), with the programs in
  [test/run](../test/run).
- **Purpose:** builds each program with stock Go and with `zgo build -O<level> -o <exe>`, runs
  the results and compares exit code, stdout and, on request, stderr.
- **Entry point:** `main`, called as `harness <zgo> <work directory> <programs directory>
  [filter]`. The build runs it through the `test-run` step.
- **Details:** it checks the programs in parallel, each in its own process group. A build has 180
  seconds and a run 10 seconds. It clears `GOFLAGS` and sets `GOWORK=off` and
  `GOTOOLCHAIN=local`, so that the caller's settings do not change the reference build. If the directory has an
  `overlay.json`, all programs are built with it.
- **Go's own tests:** [test/std](../test/std) is a Go program that makes such a directory of the tests of the standard library, and the
  `std-tests` step runs it and then the harness.
- **Depends on:** the Zig standard library only, and the `go` command at run time.
- [[test/README|Tests]] describes the programs, the directives and the failure kinds.

## ARC cost benchmark

- **Path:** [test/bench/arc-cost](../test/bench/arc-cost)
- **Purpose:** the measurements of task T04, and those of the runtime's [[heap]].
- **Files:** `heap.zig` holds the run-time part (size-class slabs, three ways to find an object
  from an interior pointer, the object header, counts and an iterative drop). `workloads.zig`
  holds the workloads, `objects.zig` those that compare allocators, `main.go` the same algorithms on the stock Go runtime, and `main.zig` the
  driver with the commands `bench`, `report`, `one` and `counts`.
- **Depends on:** the Zig standard library and libc; `main.go` on the Go standard library.
- [[arc-cost]] explains the method and the results. [[Usage#arc-cost]] shows how to run it.

## Placeholders

These directories hold only a `.gitkeep` file. Their intended contents are in
[PLAN.md, section 12.2](../PLAN.md#122-planned-layout).

| Directory | Planned contents |
| --- | --- |
| `src/analysis` | Cycle types, devirtualization |
| `src/arc` | Retain and release insertion, optimizer, balance checker |
| `src/link` | Linking, which `src/build.zig` leaves to `zig cc` so far |
| `runtime/{cycle,iface,reflect,os}` | The Zig runtime |
| `third_party/goroot` | A pinned `GOROOT/src` snapshot, or a fetched one |
| `test/{golden,diff,gotest,fuzz}` | Further test suites |
