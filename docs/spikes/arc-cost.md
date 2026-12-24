---
title: "Spike: the cost of ARC on Go-shaped workloads"
tags:
  - zgo
  - research
aliases:
  - T04 spike
  - arc-cost
---

# Spike: the cost of ARC on Go-shaped workloads

Task T04, [issue #4](https://github.com/pyrlyn/zgo/issues/4). Measured on 2026-12-17.

## Recommendation

**Go.** Reference counting does not rule out the goals of `PLAN.md`, on one condition: the compiler has to remove counts, not only make them cheap.

- With the counts that sections 6.5 and 8 of `PLAN.md` promise to leave, the tree, sort and map workloads take between 55% less and 17% more wall time than stock Go. Reading a list, where no counts are left, takes 1% to 52% more.
- With naive placement and atomic counts, the cost reaches 10 times Go on x86_64.
- One object counted by many threads is the worst case by far. 16 threads need 2.3 µs per retain and release on an Apple M3 Max, against 0.6 ns when they borrow. No faster way of counting fixes this; only not counting does.

What follows from the data for later tasks:

| Decision | Result | For |
|---|---|---|
| Two-level page map (§6.3) | **Confirmed** | T19 |
| 16-byte header (§6.1) | Works. An **8-byte header is proposed** instead; the owner decides | T19, T20 |
| `base`/`maybe-interior` distinction (§6.3) | Confirmed, and needed from the first version | T21 |
| Borrow inference and loop hoisting (§6.5) | Have to come **before** any work on faster counts | T24 |
| Non-atomic local counts (§6.7, phase 2) | Worth it on x86_64, little gain on the M3 | T26 |
| Biased counts (§6.7, phase 3) | Do **not** solve contention | after T26 |

## Method

The program is in [`test/bench/arc-cost`](../../test/bench/arc-cost). `heap.zig` holds the runtime part, `workloads.zig` the workloads, `main.go` the same algorithms in Go, and `main.zig` the driver.

- All variants share one allocator: 64 KiB slabs, one size class each, with a free list per class. Slots up to 8 KiB are small, larger objects get their own span. Variants differ only in what their name says.
- Every sample is a new process. A round runs each variant once, so a slow period affects all variants. There are 10 rounds, and the tables show medians.
- Building the input is not timed for `list` and `sort`. Peak memory covers the whole process.
- The Zig and Go programs must return the same checksum, or the run fails. `mise run ci` repeats that check on small inputs, and also tests that every variant frees every object and that all lookups agree on every interior address.
- Slice accesses in the Zig sort and map are bounds-checked, as in Go.

**Workloads**

| Name | What it does |
|---|---|
| `trees` | Binary trees of the benchmarks game, depth 18 |
| `list` | Sums a linked list: 10,000 nodes (fits in the cache) and 4,000,000 nodes |
| `sort` | Quicksort of 1,000,000 pointers by a key in the object |
| `map` | 20,000,000 operations on a hash table of pointers with up to 1,000,000 keys: 5/8 read and update, 2/8 store a new object, 1/8 delete |
| `shared` | All threads load one `atomic.Pointer` and read one word of the object |
| `shared-block` | The same, but reads all 512 bytes |

**Variants**

| Part of the name | Meaning |
|---|---|
| `none` | No counts. An object is freed where its only owner lets go. It still has a header |
| `borrow` | Only the counts that an optimizer has to leave: nothing is counted while reading, and moves and swaps are free |
| `naive` | Section 6.4 without an optimizer: a loaded pointer is retained if it lives across a call, a store or a loop iteration |
| `local`, `atomic` | Plain or atomic instructions |
| `dynamic` | Tests the *local* bit in the header on every operation; all objects are local |
| `unique` | Skips the atomic decrement when the count is 1 |
| `unchecked` | Skips the test for immortal objects |
| `pagemap`, `flat`, `slab` | Every operation first finds the object from a possibly interior pointer |
| `compact` | 8-byte header: 32-bit count and 32-bit type number |
| `go`, `go-1p` | Stock Go with its defaults, and with `GOMAXPROCS=1` |

Counts executed, from `arc-cost counts`:

| Workload | Unit | `borrow` | `naive` |
|---|---|---:|---:|
| `trees` | node | 1.00 | 2.99 |
| `list` | node visited | 0 | 2.00 |
| `sort` | item sorted | 0 | 20.88 |
| `map` | operation | 0.25 | 0.97 |

**Hardware and software**

| Name | Processor | System |
|---|---|---|
| M3 | Apple M3 Max, 12 performance and 4 efficiency cores, 64 GiB | macOS 27.0.1, on mains power, other applications open (load average 4 to 8 before the run) |
| 7763 | AMD EPYC 7763, 4 virtual CPUs, 16 GiB | GitHub runner, Ubuntu 24.04 |
| 9V45 | AMD EPYC 9V45, 4 virtual CPUs, 16 GiB | GitHub runner, Ubuntu 24.04 |

Zig 0.17.1 with `ReleaseFast` for the host processor, and Go 1.27.1.

**Raw samples**: [M3](arc-cost/apple-m3-max.tsv), [7763](arc-cost/epyc-7763.tsv), [9V45](arc-cost/epyc-9v45.tsv). The 9V45 run was made before the `none-compact` variant was added; the rest of the program was the same.

To repeat a run and print all tables, including minimum, maximum and CPU time:

```sh
zig build bench-arc-cost > samples.tsv
zig build arc-cost -- report samples.tsv
```

## Results

Wall time in nanoseconds per unit, and peak memory in MiB on the M3. Differences below about 10% are within what code layout and other load cause: `none`, which does the least work, is not always the fastest.

### Single thread

| | `trees` M3 | 7763 | 9V45 | `sort` M3 | 7763 | 9V45 | `map` M3 | 7763 | 9V45 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `none` | 10.3 | 12.0 | 9.6 | 74 | 118 | 113 | 26.2 | 48.2 | 51.8 |
| `none-compact` | 10.3 | 11.1 | – | 73 | 111 | – | 25.6 | 43.3 | – |
| `borrow-atomic` | 10.8 | 12.4 | 12.7 | = `none` | = `none` | = `none` | 26.8 | 48.9 | 51.7 |
| `borrow-atomic-unique` | 8.9 | 12.0 | 10.4 | | | | 26.5 | 49.7 | 54.4 |
| `borrow-atomic-compact` | 9.9 | 11.3 | 11.0 | | | | 26.2 | 43.6 | 53.3 |
| `naive-local` | 10.9 | 13.9 | 11.1 | 82 | 135 | 128 | 26.6 | 50.9 | 54.9 |
| `naive-dynamic` | 10.3 | 14.6 | 11.7 | 91 | 146 | 132 | 27.4 | 51.7 | 60.8 |
| `naive-atomic` | 12.0 | 16.6 | 24.7 | 86 | 143 | 146 | 27.6 | 50.8 | 57.3 |
| `naive-atomic-pagemap` | 14.2 | 22.3 | 25.6 | 105 | 196 | 201 | 30.7 | 58.8 | 75.8 |
| `naive-atomic-flat` | 14.1 | 21.4 | 25.5 | 107 | 187 | 205 | 28.3 | 57.8 | 78.7 |
| `naive-atomic-slab` | 11.8 | 19.3 | 26.1 | 160 | 182 | 191 | 29.7 | 59.3 | 79.0 |
| `go` | 9.2 | 27.5 | 16.0 | 69 | 107 | 99 | 27.5 | 47.9 | 57.7 |
| `go-1p` | 18.7 | 39.1 | 26.8 | 71 | 106 | 98 | 28.6 | 50.3 | 57.3 |

Go's collector works on other cores during `trees`: its CPU time per node is 22.7 ns on the M3, 66.8 on the 7763 and 35.7 on the 9V45. The counted variants use one core.

| | `list` 10,000 M3 | 7763 | 9V45 | `list` 4,000,000 M3 | 7763 | 9V45 |
|---|---:|---:|---:|---:|---:|---:|
| `none` | 1.30 | 1.56 | 1.14 | 1.18 | 2.09 | 1.23 |
| `none-compact` | 1.11 | 1.55 | – | 1.15 | 1.76 | – |
| `naive-local` | 1.29 | 1.77 | 1.42 | 1.47 | 2.31 | 1.49 |
| `naive-dynamic` | 1.29 | 1.95 | 1.68 | 1.46 | 2.36 | 1.68 |
| `naive-atomic` | 1.48 | 5.89 | 11.21 | 1.60 | 5.94 | 11.14 |
| `naive-atomic-pagemap` | 2.47 | 5.85 | 11.19 | 2.65 | 5.89 | 11.15 |
| `go` | 1.19 | 1.26 | 1.13 | 1.12 | 1.37 | 1.13 |

Peak memory, M3 (the Linux figures are close):

| | `trees` | `list` 4,000,000 | `sort` | `map` |
|---|---:|---:|---:|---:|
| 16-byte header | 34 | 124 | 33 | 50 |
| 8-byte header | 26 | 94 | 25 | 45 |
| `go` | 40 | 71 | 21 | 53 |

### One retain and one release, object in the L1 cache, no contention

| | M3 | 7763 | 9V45 |
|---|---:|---:|---:|
| `naive-local` | 0.96 | 1.16 | 0.99 |
| `naive-dynamic` | 1.21 | 1.69 | 1.31 |
| `naive-atomic` | 1.36 | 4.98 | 11.10 |
| `naive-atomic-pagemap` | 2.18 | 5.33 | 11.23 |
| Biased, owning thread | 0.63 | 1.01 | 0.56 |
| Biased, another thread | 1.43 | 4.99 | 11.14 |

The biased variant does not test for immortal objects, so it is slightly favoured.

### One object shared by all cores

`shared`, nanoseconds per operation of one thread. With perfect scaling a row stays constant up to the number of cores.

| M3, threads | 1 | 2 | 4 | 8 | 16 |
|---|---:|---:|---:|---:|---:|
| `none`: load, do not count | 0.30 | 0.31 | 0.33 | 0.34 | 0.63 |
| `hoisted`: retain once, then borrow | 0.30 | 0.31 | 0.32 | 0.33 | 0.64 |
| `atomic` | 3.96 | 15.7 | 57.3 | 402 | 2251 |
| `atomic-unchecked` | 3.78 | 15.0 | 52.8 | 452 | 1841 |
| `biased` | 3.84 | 6.84 | 35.4 | 280 | 1742 |
| `go` | 0.56 | 0.56 | 0.56 | 0.56 | 1.06 |

| 4 threads | 7763 | 9V45 |
|---|---:|---:|
| `none` | 2.64 | 1.37 |
| `hoisted` | 0.64 | 0.43 |
| `atomic` | 144 | 128 |
| `atomic-unchecked` | 119 | 86 |
| `biased` | 118 | 89 |
| `go` | 2.99 | 1.18 |

Reading the whole object does not hide the cost. For `shared-block` on the M3 with 16 threads, `none` takes 10.3 ns, `hoisted` 10.2, `atomic` 1977, `biased` 1888 and `go` 30.8.

### Finding an object from an interior pointer

Each lookup waits for the previous one (`lookup-chain`). Pointers are random over the given amount of slabs.

| | M3: 1 MiB | 64 MiB | 1 GiB | 4 GiB | 7763: 1 MiB | 64 MiB | 1 GiB | 4 GiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Page map, two levels | 6.2 | 6.2 | 7.3 | 12.2 | 8.9 | 8.9 | 10.9 | 15.6 |
| Reserved range, flat table | 6.4 | 6.4 | 7.4 | 11.6 | 7.5 | 7.5 | 9.5 | 14.1 |
| Reserved range, aligned slabs | 7.2 | 16.1 | 51.8 | 59.9 | 6.3 | 23.2 | 42.3 | 84.4 |

## What the results mean

### Lookup: keep the two-level page map

- Aligned slabs need no map, but read a header at the start of each slab. These headers are cold in a large heap, and they all sit at the same offset, so they compete for the same cache sets. The lookup takes 5 to 17 times as long as with the page map at 4 GiB, and 2.5 times at 64 MiB. It already makes `sort` 52% slower than the page map on the M3. Slabs win only while the heap has few of them, as in `trees`.
- One reserved range with a flat table saves one load. That is worth up to 15% of a lookup on x86_64 and nothing measurable on the M3. It does not pay for reserving the whole heap up front, which fails under an address-space limit such as `ulimit -v`.
- A map entry should hold the start of the span and the size class itself, as it does here. A lookup then reads no allocator state that other threads write, and large objects need no extra branch.

A lookup is still not free: on top of naive atomic counts it adds 4% to 34% to `trees`, 23% to 38% to `sort` and 11% to 32% to `map`. So the `base`/`maybe-interior` distinction belongs in the first version of the ownership pass, not in a later optimization.

### Header: 16 bytes work, 8 bytes are better

16 bytes double an object of two words. The 8-byte header was as fast or faster in every pair of medians but two (`map` on the 9V45, up to 3% slower). It used 10% to 25% less memory, except for the short list. `sort` shows it without any counting: part of the gap between `none` and Go closes with the smaller header.

The price of 8 bytes:

- 30 bits for the count. An object with more references than that must become immortal, which is a leak, or move its count to the side table.
- The type is a number, so the drop needs one more step to reach the descriptor, and the linker or the program start has to assign the numbers.
- Objects are aligned to 8 bytes instead of 16. Go itself needs no more than 8, but C code reached through cgo may.

Neither header reaches Go's memory use for small objects: 94 MiB against 71 for the long list. The goal of a lower peak memory in section 1 holds where garbage piles up (`trees`), not where small objects stay alive.

**Proposal**: use the 8-byte header in T19 and T20. Until the owner decides, section 6.1 stays as it is and the question is listed in section 16 of `PLAN.md`.

### Counts: remove them first

- **Contention.** 16 threads on the M3 manage about 7 million retain and release pairs per second on one object, all together. 16 busy cores that each count a shared object once per 10 µs request need 1.6 million. Once per microsecond, they need more than the object can take. Biased counts cut the time by more than half with 2 threads, but with 16 threads they end between 23% faster and 15% slower, because every thread but the owner still updates one shared word. So **borrow inference and loop hoisting (section 6.5, items 1 and 8) have to come before phases 2 and 3 of section 6.7**, and T24 before the performance of shared objects is judged in T43 and T55. The dependencies in section 17 do not require that today for T43.
- **What hoisting cannot remove.** A server that calls `config.Load()` for every request gets a new pointer each time, so there is no loop to hoist from. If T60 delays the *drop* of a shared object to the end of the epoch, and not only the reuse of its memory, such a load can be borrowed until the next safepoint. `none` in the tables above is the cost of that. This needs a safety argument, which belongs in T60.
- **Without contention**, a retain and release with atomic counts takes 1.4 times as long as with plain ones on the M3, 4 times on the 7763 and 11 times on the 9V45. T26 is therefore mostly an x86_64 optimization, and testing the *local* bit at run time is cheap enough.
- **The test for immortal objects** is a load before the atomic instruction. It costs at most 5% without contention, but 13% to 55% with contention on x86_64. The compiler can omit it for a type that has no static objects.
- **Skipping the decrement at count 1** made `trees` 3% to 18% faster. It is a small change for T20, but it has to be reconciled with weak references and racy loads.

### Against the target

Section 1 aims at less than 10% overhead over stock Go on allocation-heavy benchmarks. `borrow-atomic` against `go`, wall time:

| | M3 | 7763 | 9V45 |
|---|---:|---:|---:|
| `trees` | +17% | −55% | −20% |
| `sort` (`none`) | +8% | +10% | +14% |
| `map` | −2% | +2% | −10% |

The target is in reach, not met. On the M3, Go wins `trees` in wall time by using 2.5 cores. `sort` runs no count at all, so its gap comes from the memory layout and the generated code.

### A gap in the plan

Section 6.1 does not say where a drop finds the length of an array. A slice cannot tell: the last reference may be a sub-slice. This spike visits the whole slot and keeps its unused tail zeroed. T19 and T20 can do the same, or store the length.

## Limits

- The variants are written by hand. They show what a compiler can reach, not what zgo will generate.
- The epoch quarantine, the release queue, the goroutine scheduler and cross-thread frees are not part of this. The quarantine delays the reuse of every shared object, which can change the results for `trees`.
- Only one workload uses more than one thread, and no workload mixes shared and unshared objects.
- There is no result for Linux on arm64 or macOS on x86_64. The x86_64 runs used virtual machines with 4 CPUs, so 8 and 16 threads share them.
- Compare numbers within one run only. An earlier run on the same Mac, whose samples were not kept, gave a 41% higher median for `map` `none`, and 1537 ns instead of 2251 for 16 contending threads. The conclusions above hold for both runs.
- All lookups in a variant use base pointers or random offsets. How often real Go code has a `maybe-interior` pointer is unknown until T21.
