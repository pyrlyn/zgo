---
title: Signals and faults
tags:
  - zgo
  - spec
  - runtime
---

# Signals and faults

[signal.zig](../runtime/signal.zig) gives a program the signals that stock Go gives it, and ends it in the same way for the others. Packages
`os/signal` and `os` reach it through [signal.go](../overlay/go1.27/runtime/signal.go) of the [[overlay#Package runtime|overlay]].

## What a signal does

The runtime sets one handler for nearly all signals when the program starts, like stock Go. Without package `os/signal`:

| Signal | Effect |
| --- | --- |
| `SIGHUP`, `SIGINT`, `SIGTERM` | The program ends by that signal. `SIGHUP` and `SIGINT` stay ignored if they were at the start, as with `nohup`. |
| `SIGQUIT`, `SIGABRT`, `SIGILL`, `SIGTRAP`, `SIGBUS`, `SIGFPE`, `SIGSEGV`, `SIGSYS` | The program prints the signal and the calls of all goroutines, and exits with code 2. |
| `SIGTSTP`, `SIGTTIN`, `SIGTTOU`, `SIGCONT` | That of the system: there is no handler. |
| others, such as `SIGUSR1` and `SIGPIPE` | none |

After a write to a standard output that nobody reads, package `os` calls a function here which ends the program by `SIGPIPE`.

The handler runs on a stack of the thread, because those of goroutines are [[goroutines#Overflow|too small]].

## Package os/signal

`signal_enable`, `signal_disable` and `signal_ignore` change what the program wants. The handler sets a bit for the signal and wakes the
goroutine in `signal_recv`. A signal that comes twice before the goroutine has seen it arrives once.

A handler can interrupt a thread anywhere, so it cannot use the scheduler. That is why the goroutine in `signal_recv` keeps a thread, like in a
[[goroutines#Scheduler|system call that waits]], and the handler needs only atomic operations and a futex. As in stock Go, a program that
receives signals never has a deadlock.

## Faults

Compiled code [[abi#Checks|compares each pointer with nil]], and no panic needs a signal. A `SIGSEGV` or `SIGBUS` has one of these reasons:

| Where | Why | What the program prints |
| --- | --- | --- |
| the guard of a stack | a goroutine has used its whole [[goroutines#Overflow\|stack]] | `fatal error: stack overflow` |
| compiled code | package `unsafe` has made a bad address | `unexpected fault address` and `fatal error: fault` |
| C and the runtime | a bad address | the signal and the address |

None of them is a panic, and the exit code is 2. A program cannot recover, as nobody knows what the code had done before.

`debug.SetPanicOnFault` has no effect. In stock Go it makes a panic of a fault in Go code, and landing pads only cover calls here.

## Tests

[test/signals](../test/signals) sends signals to the same programs from stock Go and from zgo, and compares what they print and how they end.
`zig build signals` runs it. [test/calls](../test/calls) has the system calls.
