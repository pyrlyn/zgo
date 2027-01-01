---
title: The standard library overlay
tags:
  - zgo
  - spec
  - stdlib
---

# The standard library overlay

zgo compiles the standard library of the Go toolchain that is installed. Some of its packages belong to the runtime of `gc`.
Others have functions in assembly. [overlay](../overlay) has the files that replace them.

- There is a directory for each version of Go, such as `go1.27`, with the directories of the packages in it.
- Its [manifest.json](../overlay/go1.27/manifest.json) has the reason for everything that zgo changes:
  - `packages`: **all** Go and assembly files of these packages are replaced.
  - `files`: single files of other packages, which are replaced or new.
  - `deleted`: files of other packages that go away.
- zgo builds no assembly. A file that only declares functions of assembly is replaced by one that has them in Go.
- `zgo-front` contains the files, so an installed zgo needs no other directory. An overlay from `GOFLAGS` is applied after them.
- `overlay` is a Go module of its own, because `zgo-front` can only embed files of a module. Its packages are compiled with the
  standard library, and not by themselves.
- A function of zgo's runtime is declared without a body, and its name for the linker starts with `zgo_`:

  ```go
  //go:linkname gosched zgo_gosched
  func gosched()
  ```

  Only the package itself knows that name, so what it exports has to be a function with a body that calls this one. A test
  checks that the runtime has all of them. Generated code calls other functions of the runtime, as an overlay function with
  the same name would give it a second signature.
- A name that starts with `llvm.` is an intrinsic function of LLVM, and the call becomes an instruction where the
  processor has one:

  ```go
  //go:linkname sqrt llvm.sqrt.f64
  func sqrt(x float64) float64
  ```
- A name such as `atomic:add.i32` is an atomic operation, which is an instruction too ([[sync#Atomic operations]]).
- `zgo dump missing` lists the functions that have no code yet ([[Usage]]).
- Files that have parts of Go's sources keep its copyright line, and the license is in
  [overlay/go1.27/LICENSE](../overlay/go1.27/LICENSE).

## Package runtime

It has everything that stock Go exports, with the same types, because other packages of the standard library use it. A test
of `zgo-front` compares them. These work:

- `GOMAXPROCS`, `SetDefaultGOMAXPROCS`, `NumCPU`, `NumGoroutine`, `Gosched`, `LockOSThread` and `UnlockOSThread`: see
  [[goroutines#Scheduler]].
- `GOOS`, `GOARCH`, `Compiler` and `Version`. `Compiler` is `gc`, like the build tag that is set.
- What the packages `time` and `internal/poll` need for [[timers]].
- `entersyscall` and `exitsyscall`, which package `syscall` needs: see [[goroutines#Scheduler]].
- What the packages `os/signal` and `os` need for [[signals]].
- `KeepAlive` and `Pinner`. The latter takes any value, and not only pointers.
- Random numbers, and the copy of a map that package `maps` needs.
- `Callers`, `Caller`, `CallersFrames` and `FuncForPC`: see [[abi#Stack traces]].
- What `internal/godebug` needs. It reads `GODEBUG` once, when the program starts. zgo does not know the settings that `go build`
  takes from `go.mod` and from `//go:debug` lines, and does not count the uses of a setting, as there are no metrics yet.
- The errors with which `math/bits` panics, and the memory that `internal/bytealg` needs.

The others have no code yet, and a program that calls one cannot be built.

## Other packages

| Package | Difference |
| --- | --- |
| `internal/abi` | The new type `Descriptor` is what [[arc#Descriptors|zgo knows about a type]]. The types of `gc` are still there, because package `reflect` cannot be compiled without them. It does not work yet. |
| `internal/bytealg` | `IndexByte` and `Compare` call zgo's runtime. The others are Go code. |
| `internal/chacha8rand` | The function that is assembly in stock Go calls the one in Go. |
| `internal/cpu` | Finds no features of the processor, because only assembly uses them. |
| `internal/reflectlite` | Reads the descriptors of zgo. It has all functions that `errors`, `sort` and `context` use. If a program has this package, descriptors have the [[arc#Descriptors|data for reflection]]. |
| `internal/sync` | Semaphores of zgo's runtime. `HashTrieMap`, which is `sync.Map`, is a [[sync#Pool and Map|map with a mutex]]. |
| `internal/synctest` | There are no bubbles, so package `testing/synctest` does not work. |
| `math` | `Sqrt`, `Floor`, `Ceil` and `Trunc` are instructions, and `FMA` is one on arm64. `gc` makes one instruction of `x*y + z` on arm64, and zgo does not, so the last digit of other functions can differ. |
| `math/big` | The functions that are assembly in stock Go call those in Go, which are slower. The package cannot be linked before `fmt`, which it needs. |
| `strings` | A `Builder` has its own address to find out that it was copied. Here that is a number, because a reference to itself would be a cycle. |
| `sync` | [[sync#Semaphores|Semaphores of zgo's runtime]]. `Pool` is a [[sync#Pool and Map|slice with a mutex]]. |
| `sync/atomic` | [[sync#Atomic operations|Instructions]], and functions of the runtime for [[sync#References that change|references]]. |
