---
title: Remaining work
tags:
  - zgo
  - plan
---

# Remaining work

What is left to do, as of 2026-12-31. Each task has an issue, and
[PLAN.md, section 18](../PLAN.md#18-task-details) has its acceptance criteria. This note groups
them.

`zgo build` compiles programs with numbers, strings, slices, structs, closures, interfaces and
`defer`. A panic prints a stack trace. Maps, `recover`, goroutines, `fmt` and `os` are missing, and
memory is never freed. T01 to T17 and T58 are done. T18 to T57 and T59 to T61 are open.

## P1: programs that manage memory and run goroutines

- [ ] **Finish debug information (T18).** Debuggers show variables and their types. Done when the
  criteria of the issue hold. Source: [#18](https://github.com/pyrlyn/zgo/issues/18).
- [ ] **Free memory with reference counts (T19 to T23).** An allocator, retain and release, the pass
  that places them, and a mode that finds leaks. Done when the run-pass programs without cycles end
  with no objects left. Source: [#19](https://github.com/pyrlyn/zgo/issues/19) to
  [#23](https://github.com/pyrlyn/zgo/issues/23).
- [ ] **Make counting cheap and handle cycles (T24 to T29, T59).** Fewer count operations, objects
  on the stack, weak pointers, a report of cycles and an optional collector. Done when phase 3 is
  closed. Source: [#24](https://github.com/pyrlyn/zgo/issues/24) to
  [#29](https://github.com/pyrlyn/zgo/issues/29), [#59](https://github.com/pyrlyn/zgo/issues/59).
- [ ] **Run goroutines and the rest of the runtime (T30 to T38, T60).** Stacks, scheduler, channels,
  `select`, `recover`, maps, timers and signals. Done when phase 4 is closed. Source:
  [#30](https://github.com/pyrlyn/zgo/issues/30) to [#38](https://github.com/pyrlyn/zgo/issues/38),
  [#60](https://github.com/pyrlyn/zgo/issues/60).

## P2: planned scope

- [ ] **Compile the standard library (T39 to T45, T61).** Low-level packages, `os`, reflection and
  `fmt`, networking and encodings. Done when phase 5 is closed. Source:
  [#39](https://github.com/pyrlyn/zgo/issues/39) to [#45](https://github.com/pyrlyn/zgo/issues/45),
  [#61](https://github.com/pyrlyn/zgo/issues/61).
- [ ] **Complete the toolchain and C interop (T46 to T50).** The build driver, cgo, C archives,
  `zgo test` and a cache. Done when phase 6 is closed. Source:
  [#46](https://github.com/pyrlyn/zgo/issues/46) to [#50](https://github.com/pyrlyn/zgo/issues/50).
- [ ] **Harden and release (T51 to T57).** Go's own conformance suite, fuzzing, stress tests,
  benchmarks, user documentation and the first release. Done when phase 7 is closed. Source:
  [#51](https://github.com/pyrlyn/zgo/issues/51) to [#57](https://github.com/pyrlyn/zgo/issues/57).

## P3: polish

- [ ] **Fix two remarks from the review of the tests.** The harness can call a finished program a
  hang, and `arc-cost` does not check the depth of a tree. Done when both are fixed or explained.
  Source: [review notes](review/2026-12-27-review-notes.md).

## Decisions that work waits for

[PLAN.md, section 16](../PLAN.md#16-open-questions) lists the open questions with their defaults:
the frontend in the long term, Windows, the order of targets, directives of zgo's own, and the size
of the object header. The last one was to be decided before T19, which has started with the default
of 16 bytes.

## In progress

- [#96](https://github.com/pyrlyn/zgo/pull/96): variables and their types in debuggers (T18).
- T19, T20 and T21 are marked `in-progress`, with their plans in the issues.
- [#70](https://github.com/pyrlyn/zgo/pull/70): backup of a working copy with an experiment for CI.
