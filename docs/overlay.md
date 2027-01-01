---
title: The standard library overlay
tags:
  - zgo
  - spec
  - stdlib
---

# The standard library overlay

zgo compiles the standard library of the Go toolchain that is installed. Some of its packages belong to the runtime of `gc`.
[overlay](../overlay) has the files that replace them.

- There is a directory for each version of Go, such as `go1.27`, with the directories of the packages in it.
- If the overlay has a package, **all** Go and assembly files of that package are replaced.
- `zgo-front` contains the files, so an installed zgo needs no other directory. An overlay from `GOFLAGS` is applied after them.
- `overlay` is a Go module of its own, because `zgo-front` can only embed files of a module. Its packages are compiled with the
  standard library, and not by themselves.
- A function of zgo's runtime is declared without a body, and its name for the linker starts with `zgo_`:

  ```go
  //go:linkname gosched zgo_gosched
  func gosched()
  ```

  Only the package itself knows that name, so what it exports has to be a function with a body that calls this one.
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

The others have no code yet. The linker reports the name of one that a program calls, such as
`undefined symbol: _runtime.Caller`. Task T39 makes better errors of that.
