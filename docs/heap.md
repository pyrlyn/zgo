---
title: The heap
tags:
  - zgo
  - spec
  - runtime
---

# The heap

[runtime/alloc/heap.zig](../runtime/alloc/heap.zig) has the memory of all objects. It does two things that other
allocators do not do together: it finds the start of an object from any address inside it, because a Go pointer may point
there and the count of references is in front of the object, and it says for every other address that it is not in the heap.
[[arc]] describes what the memory of an object has. Programs do not free anything until the compiler counts references (T21).

## Pages, spans and slots

- Memory comes in **pages** of 64 KiB. A **span** is one page or several that follow each other.
- Objects of up to 32 KiB, with the header, are in **slots**. A span has slots of one size class only: 16 to 64 bytes in
  steps of 8, then four classes for each doubling. A slot is at most 25% larger than the object, or less than 16 bytes. Spans have
  one page for slots of up to 8 KiB and four pages for larger ones, so at least 8 slots.
- A larger object has a span of its own, of whole pages.
- All addresses are multiples of 8, and of 16 if the size is one.

## The page map

A table for the bits 32 to 47 of an address leads to a **leaf** for 4 GiB, and the leaf has an entry of 8 bytes for each
page. The entry is 0 for a page without objects. Otherwise it has the number of the span's first page and the size class.

`find` needs only that: it multiplies the offset in the span by the reciprocal of the slot size to get the number of
the slot. A test compares this with a division for every offset and class. For a large object the reciprocal is 0, so
all offsets lead to the start, without a branch. The lookup reads nothing that changes while the object is alive.

A pointer to a stack, to static data or to memory of C has no entry. Only a wrong address behind the last slot of a span,
or in a slot that is free, leads to an object that is not there.

What the allocator knows about a page is in the leaf too, and not in the page. So pages have no headers, which would all
compete for the same places in the processor's cache. The system only gives memory to the parts of a leaf that are used.

## Caches

A `Cache` allocates without locks and atomic instructions. It has a current span for each class and lists of others with
room. Only one thread can use it at a time. The scheduler will give one to each P (T31); until then the program has one.

- A new object takes the slot that was freed last, or else the next one that was never used. Memory that comes from the
  system for the first time is zero, and `allocate` says so, so that the runtime does not clear it again.
- Every span with slots belongs to the cache that has got it. A freed object goes back to its span. If that belongs to
  another cache, the object goes to the `remote` list of that cache with one atomic instruction. The owner takes the whole
  list when its current span is full.
- An empty span goes back to the free spans, unless it is the current one.

A cache that does not allocate does not look at its list either. The scheduler has to call `collect` for a P that is idle.

## Free spans

One lock protects the free spans. There are two kinds:

- **Dirty** spans have memory of the system. They are used first.
- **Returned** spans have none: the program has never used them, or they were free for a second. Then `madvise` gives the memory
  back. That happens when another span is freed, so an idle program has to call `trim`, which is for the scheduler too.

Neighbours of the same kind are joined. If no span is long enough, the heap asks the system for 64 MiB of addresses, or more for
a larger object. It never gives addresses back. If there are none, it gives all dirty spans back, which joins them with the
others, and looks again.

## Tests

The tests are in the file and also run under ThreadSanitizer:

- Every address inside random objects leads to the object, and the ones before and after do not.
- Random operations on two caches: each object keeps what was written to it, memory that should be zero is, and all spans are
  empty in the end.
- Eight threads pass objects to each other through shared places and free those of others.

## Measurements

The [T04 spike](spikes/arc-cost.md) has the program and the method: each sample is a new process, and in each of 10 rounds every
variant runs once. The Zig and Go programs have to compute the same checksum.

| Workload | What it does |
|---|---|
| `objects` | Keeps 1,000 or 1,000,000 objects of 8 to 512 bytes, and replaces a random one each time |
| `large` | The same with 100 objects of up to 1 MiB |
| `pass` | One or four pairs of threads: one allocates, the other frees |

| Variant | Meaning |
|---|---|
| `heap` | This heap |
| `none` | The one of the spike, without counts. It never gives memory back, and a slot goes to the thread that frees it |
| `smp` | `std.heap.smp_allocator` of Zig, which the runtime used before. It cannot find an object |
| `go`, `go-1p` | Stock Go, whose garbage collector frees the objects; with `GOMAXPROCS=1` |

Nanoseconds for each object, as the median and in brackets the minimum:

| | `objects` 1,000 | `objects` 1,000,000 | `large` | `pass` 1 | `pass` 4 |
|---|---:|---:|---:|---:|---:|
| `heap` | 18.9 (15.8) | 91.6 (72.9) | 2,718 (2,674) | 62.8 (45.7) | 89.5 (80.6) |
| `none` | 18.9 (16.1) | 78.7 (66.9) | 3,415 (3,286) | 27.9 (16.0) | 38.0 (33.7) |
| `smp` | 19.7 (16.7) | 91.5 (80.3) | 35,913 (33,134) | 55.3 (32.8) | 66.6 (55.9) |
| `go` | 92.1 (50.4) | 115 (103) | 5,429 (4,945) | 67.8 (41.3) | 82.1 (65.2) |
| `go-1p` | 77.0 (46.0) | 163 (137) | 4,175 (3,790) |  |  |

Peak memory in MiB:

| | `objects` 1,000 | `objects` 1,000,000 | `large` | `pass` 1 | `pass` 4 |
|---|---:|---:|---:|---:|---:|
| `heap` | 3 | 297 | 77 | 2 | 3 |
| `none` | 3 | 297 | 130 | 518 | 2,066 |
| `smp` | 4 | 373 | 65 | 12 | 37 |
| `go` | 26 | 563 | 143 | 12 | 22 |
| `go-1p` | 10 | 709 | 171 |  |  |

- For one thread this heap is as fast as the one of the spike on few objects and 16% slower on a million, and it needs as
  much memory.
- `smp` asks the system for each large object, and this heap only for those that have no free span. The spike only uses a free
  span again for the same number of pages.
- Passing objects on costs one atomic instruction for each, on a word for which both threads compete. The spike's heap is twice as
  fast there, but it needs new memory for every object that another thread frees.

Measured on 2026-12-31 on an Apple M3 Max with macOS 27.0.1 on mains power, with Zig 0.17.1 (`ReleaseFast`) and Go 1.27.1. The computer
was **busy** with other builds the whole time (load average 21 to 43 on 16 cores), so the medians have an error of tens of percent, and
the largest samples are many times the smallest. The minimum says more. The
[samples](heap/apple-m3-max.tsv) show the spread. To repeat it:

```sh
zig build bench-heap > samples.tsv
zig build arc-cost -- report samples.tsv
```
