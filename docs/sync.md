---
title: Synchronization
tags:
  - zgo
  - spec
  - runtime
---

# Synchronization

Packages `sync` and `sync/atomic` are those of stock Go, apart from a few files of the [[overlay]]. This note says what
these files and the runtime do.

## Atomic operations

`atomic.AddInt32` and the other functions for numbers are one instruction each, in the order that Go's memory model
wants: all threads see all of them in the same order. The overlay names the instruction:

```go
//go:linkname AddInt32 atomic:add.i32
func AddInt32(addr *int32, delta int32) (new int32)
```

- There are `load`, `store`, `swap`, `cas`, `add`, `and` and `or`, for `i32` and `i64`. In [[mir|MIR]] they are calls of
  functions with these names, and the code generator makes such a function in each module that calls one. LLVM always
  puts its instruction in place of the call.
- Lowering checks the address for nil before the call, and the [[mir#Objects in the frame|analysis of objects]] knows that
  none of them keeps it.
- The names and types come from a file, so the code generator checks them, and a wrong one is an error.

## References that change

A thread that loads a pointer has to count it before another one replaces it and releases the object. Two instructions
cannot do that, so the functions for `unsafe.Pointer`, `atomic.Pointer` and `atomic.Value` call
[runtime/atomic.zig](../runtime/atomic.zig). It has 256 spin locks, and the address of the pointer chooses one. An object
is released after the lock, because that can free many others.

A program that also reads such a pointer without these functions has a data race, as in stock Go. See
[[arc#Differences from Go]].

## Semaphores

`Mutex`, `RWMutex` and `WaitGroup` are numbers that the code of stock Go changes with atomic operations. It asks the
runtime only if a goroutine has to wait. [runtime/sched/semaphore.zig](../runtime/sched/semaphore.zig) then finds the
others that wait for the same address in one of 256 lists, each with a spin lock:

- A goroutine waits with a note in its own frame, so that waiting needs no memory. They go on in the order in which they
  came, apart from those that `Mutex` and `RWMutex` put in front.
- Releasing gives the semaphore to the first one that waits, and no other can take it in between. If nobody waits, it
  adds 1 to the number.
- `Cond` has the same lists. A goroutine takes a ticket before it unlocks the mutex, and a notification that comes before
  it waits is for its ticket.
- `Mutex` tries a few more times before it waits if another thread runs Go code, as in stock Go.

A deadlock has the same reasons in the stack trace as with stock Go, such as `sync.Mutex.Lock`.

## Pool and Map

- **`sync.Pool`** is a slice with a mutex. Stock Go has one for each processor, and its garbage collector empties them. zgo keeps
  what is there.
- **`sync.Map`** is a map with a mutex. That of stock Go is a tree whose nodes refer to their parents, which is a cycle that nobody
  would free, and each reader would change the counts of the nodes. `Range` looks at the keys that were there at its start.

Both let only one goroutine in at a time. So they are slower than those of stock Go if many use one.

## Cost

Nanoseconds for one operation, with a runtime that was built with `-Doptimize=ReleaseFast`, and with Go 1.27.1:

| Operation | Goroutines | zgo | Go |
| --- | --- | --- | --- |
| `Mutex.Lock` and `Unlock` | 1 | 7.6 | 2.9 |
| `Mutex.Lock` and `Unlock` | 8 | 18 | 67 |
| `RWMutex.RLock` and `RUnlock` | 8 | 24 | 43 |
| `Int64.Add` | 1 | 3.8 | 2.1 |
| `Pointer.Load` | 1 | 6.2 | 0.3 |
| `Pointer.Load` | 8 | 15 | less than 0.1 |
| `Map.Load` | 1 | 35 | 12 |
| `Map.Load` | 8 | 61 | 1.9 |
| `Pool.Get` and `Put` | 1 | 24 | 8.1 |
| `Pool.Get` and `Put` | 8 | 45 | 1.9 |

Each is the best of five runs on a Mac with an M3 Max, on 1 January 2027, while it did other work. With 8 goroutines, it is the time of all
divided by the number of operations.

## Tests

- [test/run/std_sync.go](../test/run/std_sync.go) has 16 goroutines that use one value of each type, and compares the results with stock
  Go, also with the checks of `-rcdebug` and of leaks. The programs beside it compare deadlocks and the errors that end a program.
- [test/scheduler](../test/scheduler/main.zig) has semaphores, notifications and references that 12 goroutines change, with ThreadSanitizer
  too.
