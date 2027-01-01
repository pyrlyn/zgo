---
title: Timers and network polling
tags:
  - zgo
  - spec
  - runtime
---

# Timers and network polling

A goroutine that sleeps or waits for a socket is parked like one that waits for a [[channels|channel]], and needs no thread.
[runtime/timer](../runtime/timer) has the time, and [runtime/netpoll](../runtime/netpoll) the files. The packages `time` and `internal/poll` reach both
through [time.go](../overlay/go1.27/runtime/time.go) and [netpoll.go](../overlay/go1.27/runtime/netpoll.go) of the [[overlay#Package runtime|overlay]].

## The queue

[queue.zig](../runtime/timer/queue.zig) has what is to happen in an ordered tree. Each processor of the [[goroutines#Scheduler|scheduler]] has one,
with a lock and the time of its first timer, which can be read without the lock.

- A timer is always in the queue of the processor that made it. So one lock is enough for the timer and the queue.
- A thread looks at the time of its queue before it takes the next goroutine. When it has none, it looks at the queues of the
  others, too. It also does so at every 61st turn and when its goroutine has run for too long.
- What is due runs on the stack of the thread. It makes a goroutine ready, or calls a function of package `time`, which
  starts a goroutine or sends to a channel without waiting.

Stock Go has a heap with four children for each node, and only notes that a timer has changed. Its timers move between processors.

## Who waits

When nothing can run, one thread without a processor waits for the first timer and for all files at the same time, in `kevent` or
`epoll_wait`. Who adds an earlier timer interrupts it. The thread that looks for goroutines that [[goroutines#Preemption|run for too long]] does the same without
waiting every 10 ms, for programs whose processors are all busy. It starts with the first timer or file.

A program in which no goroutine can run has no deadlock while there is a timer or a goroutine that waits for a file.

## Timers of a program

[timer.zig](../runtime/timer/timer.zig) is behind `time.Timer` and `time.Ticker`, with the rules of Go 1.23:

- **The channel looks empty.** `len` and `cap` are 0.
- **No old values.** After `Stop` or `Reset`, nobody receives a value from before.
- **One or the other.** A timer does what it has to, or `Stop` or `Reset` returns true. In stock Go 1.27.1 both a `Stop` and
  the `Reset` after it can return true for the same value, and in zgo only the first one does.

A timer with a channel is in the queue only while a goroutine waits for that channel. Otherwise, whoever uses the channel looks
at the time first and sends the value itself. So the queue needs no reference:

| Object | Refers to | |
| --- | --- | --- |
| `time.Timer` | channel, timer | |
| channel | timer | |
| timer | function | the channel only without a count |
| queue | timer of `AfterFunc` | until it has run or is stopped |

Nobody has to stop a timer or a ticker to free it. The function of `AfterFunc` stays until the time is over, like in stock Go.

**A cycle.** The function of `AfterFunc` can refer to its own timer. Such a timer leaks if it is stopped or has
run, like every other [[arc|cycle]], unless the program sets the variable to nil.

## Files

[netpoll.zig](../runtime/netpoll/netpoll.zig) has a descriptor for each open file, which `internal/poll` uses in this way:

1. `open` adds the file to kqueue or epoll once, for reading and writing. The system tells when that becomes possible, and not that it still is.
2. A system call that would have to wait returns `EAGAIN`. Then `wait` parks the goroutine until the file is ready, the deadline is over
   or the file is closed.
3. `unblock` wakes those that wait, when the file is to be closed. `close` follows after the last one has left.

One goroutine can wait for each direction. The fields of a descriptor have a spin lock. Descriptors are used again and never freed, as the
system can still name one that is closed. A count in what the system returns tells whether it means the file before.

A deadline is a timer in the queue. When it is over, it looks at the deadline again, as that can have changed.

[kqueue.zig](../runtime/netpoll/kqueue.zig) is for macOS, and [epoll.zig](../runtime/netpoll/epoll.zig) for Linux.

## Cost

[test/bench/timers](../test/bench/timers) measures nanoseconds, with a runtime that was built with `ReleaseFast`:

| Operation | Processors | zgo | Go 1.27.1 |
| --- | --- | --- | --- |
| `AfterFunc` and `Stop` | 1 | 103 | 72 |
| `NewTimer` and `Stop` | 1 | 141 | 93 |
| `Reset` one of 100,000 | 1 | 176 | 30 |
| `select` with a timeout | 1 | 266 | 343 |
| one of 1,000 goroutines sleeps for 1 µs | 1 | 156 | 153 |
| `AfterFunc` and `Stop` | 8 | 101 | 63 |
| `NewTimer` and `Stop` | 8 | 139 | 81 |
| `Reset` one of 100,000 | 8 | 155 | 27 |
| `select` with a timeout | 8 | 492 | 337 |
| one of 1,000 goroutines sleeps for 1 µs | 8 | 67 | 42 |

A sleep of 1 ms ends 0.26 ms too late with both, and one of 10 µs 5 µs.

Each is the best of five runs on a Mac with an M3 Max, on 1 January 2027, while it did other work. `Reset` is slower because it moves the
timer in the tree at once.

With one queue for all processors, the goroutines that sleep for 1 µs took between 400 and 660 ns with 12 processors, and with one for each
45 to 57 ns.

## Tests

- [test/run/timers.go](../test/run/timers.go) and the programs beside it compare timers with stock Go, also with the checks of `-rcdebug` and of leaks.
  [timer_races.go](../test/run/timer_races.go) has four goroutines that stop and reset one timer.
- [test/network](../test/network/main.zig) lets 10,000 goroutines sleep and counts the threads. Then 40 connections send 300,000 bytes each to
  an echo server and get them back. Some have short deadlines, deadlines that another goroutine changes, or are closed at some time.
  It runs with 1, 2 and 8 processors, and with ThreadSanitizer too.
