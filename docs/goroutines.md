---
title: Goroutines and their stacks
tags:
  - zgo
  - spec
  - runtime
---

# Goroutines

[runtime/sched](../runtime/sched) gives each goroutine a stack and runs many of them on few threads. Programs can start
goroutines, wait forever with `select {}`, and use the functions of [[overlay#Package runtime|package runtime]] for the scheduler.
They wait for each other with [[channels]] and the types of package [[sync]], and for time and files with [[timers]].

## Scheduler

[scheduler.zig](../runtime/sched/scheduler.zig) has the model of stock Go: goroutines, threads, and `GOMAXPROCS`
**processors**. A thread needs a processor to run goroutines, so no more than that many run at the same time. The environment variable
`GOMAXPROCS` sets their number, and so does the function. The default is the number of CPUs. More than 1024 never run.

- Each processor has a queue for 256 goroutines, a place for the one that got ready last, which runs next, and
  [[arc#Counts|what allocates and frees objects]]. The queue needs no lock.
- A queue that is full moves half of its goroutines to a list that all share. Every 61st turn of a processor is for that list.
- A thread without work takes half of the queue of another processor. If there is nothing anywhere, it gives its processor back and
  sleeps. At most half of the busy threads look for work at the same time.
- A goroutine that gets ready wakes one thread if a processor is idle and no thread looks for work. That one wakes the next
  if it finds something.
- `park` takes a function that the thread calls after the goroutine has stopped, such as one that unlocks a channel. So
  nothing can wake the goroutine before its registers are stored.

**Locked threads.** After `LockOSThread` only one thread runs the goroutine, and it runs no other. When the goroutine stops, the thread gives
its processor to another thread and waits. Who finds the goroutine in a queue gives the processor back to it, so each switch needs two
changes of the thread. The thread ends with the goroutine. Functions `init` run in the first thread of the process, and `main` does too if one of
them has called `LockOSThread`. A new thread can inherit what a locked one has changed, such as its namespace on Linux. Stock Go has
a thread for that which starts the others, and zgo has not.

**System calls.** Package `syscall` calls `entersyscall` before a call that can wait, and `exitsyscall` after it. The thread and the
goroutine stay in the call, and another thread can take the processor. Until then the call costs two writes and an atomic
exchange. The thread that looks for goroutines that [[#Preemption|run for too long]] also looks for such calls, every 20 µs at
first and less often while it finds none, up to every 10 ms. It takes the processor if it sees the same call twice and a goroutine
waits, or after 10 ms. `beginWaitingCall` is for calls that are known to wait, and gives the processor away at once.
After the call, the goroutine goes on with its processor, or with an idle one. If there is none, it waits in the shared list.

So a program has a thread for each call that waits. Files and sockets for which [[timers#Files|kqueue or epoll]] can wait need none.

**Fewer processors.** `GOMAXPROCS` returns when no more threads have a processor than it allows. The others move their goroutines to the shared
list at the next poll.

**The end.** When `main` returns, the program ends, and the other goroutines with it. When no goroutine can run and there is
no [[timers#Who waits|timer, no file]] and no system call to wait for, nothing can wake one: the program prints the error of stock Go with the calls of each goroutine, and exits with code 2.

```
fatal error: all goroutines are asleep - deadlock!

goroutine 1 [select (no cases)]:
main.main(...)
	/home/me/hello/main.go:9 +0x64
```

Numbers of goroutines differ from those in stock Go, which has some of its own. The first one is 1 in both.

**The `go` statement** makes a [[closures|record]] like that of a `defer`, with the function and the values of its operands.
The record belongs to the new goroutine, which makes the call and releases it. `go` of a nil function ends the program at
the statement if the call has no arguments and no results. Otherwise the new goroutine panics. gc does the same.

## Preemption

A goroutine that never waits must not keep the others waiting. Compiled code polls one variable, `zgo_late_processors`:

- where a loop begins again, and
- at the start of a function that can call itself. It is enough that one function in each cycle of calls polls. Those that
  call a function value or a method of an interface do, and those that call a function whose name is not behind their own.

[polls.zig](../src/mir/polls.zig) adds a `yield` to these places after the [[mir#Counting|counts]]. Every 10 ms a thread looks for
processors whose goroutine was the same one the last time, while others wait. It marks them, and the next poll lets the others
run. So a goroutine runs for 10 to 20 ms.

No count is placed for a `yield`: what a function has borrowed can only change if another goroutine writes to it without
synchronization, which is a data race. What synchronizes is a call, and the counts are right for those.

**The cost** is a load and a branch for each poll. In a function that polls, LLVM also keeps its values in other registers, so a frame
can be larger. The table has the best of five runs in seconds on a Mac with an M3 Max, which did other work too, so only large
differences mean something:

| Program | No polls | Polls | Go 1.27.1 |
| --- | --- | --- | --- |
| `fib`, a function that calls itself | 0.68 | 0.57 | 0.50 |
| collatz, a loop with a loop in it | 0.38 | 0.37 | 0.55 |
| sieve | 0.21 | 0.22 | 0.18 |
| sum over a slice | 0.23 | 0.95 | 0.94 |
| product of matrices | 0.11 | 0.42 | 0.32 |

LLVM cannot use vector instructions for a loop with a poll. Such loops, like the last two, take as long as those of stock Go, which
has no vector instructions for them either.

## Cost of goroutines

`zig build scheduler-cost` prints it:

| What | Time |
| --- | --- |
| to let others run | 35 ns |
| to start a goroutine that ends | 432 ns |
| to wake a goroutine and wait for its answer | 170 ns |

Those are from the same Mac with 8 processors, on 1 January 2027, while it did other work. The second one was between 67 ns and
432 ns in different runs.

## Stacks

- A stack is a fixed range of addresses, 256 KiB unless the program chooses another size. The system gives memory to a page of
  it when something first uses the page.
- A stack **never moves and never grows**, so an address in it stays valid. Stock Go moves its stacks, as its garbage
  collector knows every pointer to them.
- `zgo build -stack=SIZE` sets the size for a program, and the environment variable `ZGOSTACK` for one run. Both take sizes from
  64 KiB to 1 GiB, such as `512KiB`. The goroutine of `main` has at least 8 MiB.
- A variable of more than 16 KiB is on the heap, so that it does not fill a small stack. Values that are not variables, such as
  an array that a function returns, stay in the stack at any size.
- `Pool` keeps the stacks of goroutines that have ended, and uses the last one first. All but 256 of the free ones
  give their memory back.

## Overflow

Below each stack is a **guard** of 64 KiB, which nothing can read or write. The code of a function with a large frame touches
it at least every 32 KiB (`probe-stack` in LLVM), so no frame can skip the guard. The fault runs the [[signals|handler of signals]] on a stack of its own.
It calls [overflow.zig](../runtime/sched/overflow.zig), which prints what stock Go prints and ends the program with the exit code 2:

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

The trace has the first 50 and the last 50 calls, as in stock Go. [[signals#Faults]] has the other faults.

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
