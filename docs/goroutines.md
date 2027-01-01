---
title: Goroutines and their stacks
tags:
  - zgo
  - spec
  - runtime
---

# Goroutines and their stacks

[runtime/sched](../runtime/sched) gives each goroutine a stack and switches between them. There is no scheduler yet
(T31), and the `go` statement is not supported, so a program has one goroutine: the one of `main`.

## Stacks

- A stack is a fixed range of addresses, 256 KiB unless the program chooses another size. The system gives memory to a page of
  it when something first uses the page.
- A stack **never moves and never grows**, so an address in it stays valid. Stock Go moves its stacks, as its garbage
  collector knows every pointer to them.
- `zgo build -stack=SIZE` sets the size for a program, and the environment variable `ZGOSTACK` for one run. Both take sizes from
  64 KiB to 1 GiB, such as `512KiB`. The goroutine of `main` has at least 8 MiB.
- A variable of more than 16 KiB is on the heap, so that it does not fill a small stack. Values that are not variables, such as
  an array that a function returns, stay in the stack at any size.
- `Pool` keeps the stacks of goroutines that have ended, and uses the last one first. All but 16 of the free ones
  give their memory back.

## Overflow

Below each stack is a **guard** of 64 KiB, which nothing can read or write. The code of a function with a large frame touches
it at least every 32 KiB (`probe-stack` in LLVM), so no frame can skip the guard. The fault runs a handler on a stack of its own
([overflow.zig](../runtime/sched/overflow.zig)), which prints what stock Go prints and ends the program with the exit code 2:

```
runtime: goroutine stack exceeds 8388608-byte limit
runtime: sp=0x105847ff0 stack=[0x105848000, 0x106048000]
fatal error: stack overflow

goroutine 1 [running]:
main.deep(...)
	/home/me/hello/main.go:17 +0x24
...262023 frames elided...
main.main(...)
	/home/me/hello/main.go:63 +0x17c
```

The trace has the first 50 and the last 50 calls, as in stock Go. Every other fault of memory ends the program with its
signal, until T43 makes panics of them.

## The switch

`resume` leaves the stack of the thread and goes on in the goroutine, and `park` goes back. Both call one function of
assembly, which stores the registers that a function must not change in the stack that it leaves, and the stack pointer in
the goroutine. The goroutine itself is at the highest addresses of its stack.

The first frame of a goroutine is that of `run`. Its return address is 0, which is where debuggers stop.
[test/goroutines/debug.sh](../test/goroutines/debug.sh) checks it with LLDB and GDB after a switch.

The switch of Zig's standard library (`std.Io.fiber`) does not work here: on AArch64 the code around it can expect a value in
`x30`, which the switch changes. That was seen with Zig 0.17.1 and `ReleaseSafe`.

## Many goroutines

[test/goroutines](../test/goroutines/main.zig) parks 100,000 goroutines. `zig build goroutines` prints what they cost, and CI runs it
on both systems:

| System | Parked | Memory for each |
| --- | --- | --- |
| macOS, arm64, pages of 16 KiB | 100,000 | 16,553 bytes |
| Linux, x86_64, pages of 4 KiB | 100,000 | 4,096 bytes |

That is one page for the first frames and the goroutine. What the kernel needs for the process is not in it. The numbers are
from a Mac with an M3 Max and from a runner of GitHub with Ubuntu 24.04, both of 1 January 2027.

**Linux before 6.13** allows fewer. A process can have 65,530 mappings (`vm.max_map_count`), and a guard of `mprotect`
divides one, so each goroutine needs two: the limit is about 32,000. Since 6.13 a guard can be a part of the mapping
(`MADV_GUARD_INSTALL`), and the runtime uses that when it works. `Pool.take` has an error of its own for the limit,
`TooManyMappings`.
