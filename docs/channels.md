---
title: Channels
tags:
  - zgo
  - spec
  - runtime
---

# Channels

A channel is an object of the heap with a lock, an array for its elements and two lists of goroutines that wait: those that
send and those that receive. [runtime/chan/chan.zig](../runtime/chan/chan.zig) has it, and the operations are calls of
functions in there and in [select.zig](../runtime/chan/select.zig). The panics and the reasons that a stack trace has for a goroutine are those of stock Go.

## Moving values

- The one who sends gives its references away, and the one who receives gets them. So nothing is counted on the way.
- The functions get the address of memory in the frame of the caller. `put` writes a value there and gives up its counts,
  and `take` gets them back ([[mir#Memory]]).
- A goroutine that has to wait leaves the address of its value in the channel. The one that comes later moves the value between
  the two, and then lets the other go on. That one does not look at the channel again, which can be gone by then.
- Parts of the array without an element are zero. So when the last reference to a channel goes, the references of its elements
  do too, as for every other object.

A goroutine that waits forever keeps the channel, as with stock Go.

## Select

The function has an array with the cases in its frame, and calls one function of the runtime:

- It looks at the channels in a random order, in which every permutation has the same chance, and does the first operation that
  is possible. So no case that is ready has to wait for others.
- If there is none, it puts a note for each case into the lists of the channels. The first goroutine that takes one of them
  chooses the case with one atomic operation, and the others skip the notes that are left. The goroutine removes those
  as soon as it runs again.
- It has the locks of all its channels whenever it looks at them, and gets them in the order of their addresses. So two
  goroutines with the same channels never wait for each other's locks.
- The function keeps the references of all values that it could send. The channel gets its own of the one that is chosen.
  The results of the cases that did not receive anything are zeros.

A `select` with one case and no `default` arrives as the operation of the channel, one with only `default` has nothing to do,
and `select {}` only parks the goroutine.

## The lock

It is a spin lock. Nobody has it for longer than one value needs to move, and the thread can unlock it for a goroutine that has
parked. The mutexes of the system do not allow that. Who waits for too long gives up the CPU.

`len` and `cap` do not need it.

The channel of a [[timers#Timers of a program|timer]] refers to the timer, and every operation looks at the time first.

## Cost

Nanoseconds for a value that is sent and received, with a runtime that was built with `-Doptimize=ReleaseFast`, and with Go 1.27.1:

| Channel | Processors | zgo | Go |
| --- | --- | --- | --- |
| without room, two goroutines | 1 | 55 | 88 |
| without room, two goroutines | 8 | 113 | 106 |
| room for 128, two goroutines | 1 | 12 | 21 |
| room for 128, two goroutines | 8 | 22 | 29 |
| room for 1, one goroutine | 1 | 8 | 18 |

And for one `select`:

| `select` | Processors | zgo | Go |
| --- | --- | --- | --- |
| three cases, one is ready, one goroutine | 1 | 30 | 53 |
| one case that is not ready, and `default` | 1 | 8 | 4 |
| two cases on each side, two goroutines | 1 | 108 | 173 |
| two cases on each side, two goroutines | 8 | 180 | 218 |

Each is the best of five runs on a Mac with an M3 Max, on 1 January 2027, while it did other work.

## Tests

- [test/run/channels.go](../test/run/channels.go), [select.go](../test/run/select.go) and the programs beside them compare values, panics and deadlocks with
  stock Go, also with the checks of `-rcdebug` and of leaks.
- [test/scheduler](../test/scheduler/main.zig) has 20 goroutines on each side of 16 channels and 96 that use two
  of them with `select`, with ThreadSanitizer too.
