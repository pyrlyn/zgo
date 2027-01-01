---
title: zgo documentation
tags:
  - zgo
  - moc
---

# zgo documentation

zgo is an ahead-of-time Go compiler with a backend written in Zig. This vault describes the
repository as it is today; the design and the task list live in the plan.

## Start here

- [[Overview]]: what zgo is, what exists today and what is planned.
- [[Architecture]]: the pipeline and the parts of it that exist.
- [[Modules]]: every source directory, its entry points and its dependencies.

- [[gsir|GSIR version 1]]: the file between the frontend and the backend. `zgo-front` writes it, `zgo dump gsir` reads it.
- [[arc|Memory layout and type descriptors]]: what the compiler and the runtime have to agree on.
- [[heap|The heap]]: how the runtime gets memory for objects and finds the object of any address inside it.
- [[goroutines|Goroutines]]: how the runtime runs goroutines on threads, gives each one a stack and finds overflows.
- [[channels|Channels]]: how values and their references get from one goroutine to another.
- [[sync|Synchronization]]: atomic operations, and what the mutexes of package `sync` need to let goroutines wait.
- [[timers|Timers and network polling]]: how goroutines wait for time and for sockets without a thread.
- [[signals|Signals and faults]]: what signals do to a program, and what happens after an access to bad memory.
- [[maps|Maps]]: the hash table, its references, and loops over a map that changes.
- [[mir|MIR]]: the form of a program in which references are counted, with every operation.
- [[overlay|The standard library overlay]]: which packages of Go zgo replaces, and how.
- [[abi|Calls]]: how compiled functions pass values to each other and to the runtime.

## Guides

- [[Build]]: the pinned toolchain, build steps, tests, formatting and CI.
- [[Usage]]: the `zgo`, `zgo-front` and `arc-cost` command lines.
- [[test/README|Tests]]: the run-pass programs, their directives and the failure kinds.

## Research

- [[arc-cost|Spike: the cost of ARC on Go-shaped workloads]]: the measurements of task T04 and
  what they mean for later tasks. The raw samples are in
  [docs/spikes/arc-cost](spikes/arc-cost).
- [[counts|Counts of references]]: how many a program does, and what has made them fewer (task T24).
- [[go-ssa-audit|Audit: go/ssa against the Go specification]]: where the SSA that the frontend builds differs from the
  language and from `gc`, and what zgo does about it (task T09).

## Root files

- [README.md](../README.md): summary, status and build instructions.
- [PLAN.md](../PLAN.md): architecture, the ARC memory model, the runtime design, semantic
  differences from `gc`, testing, risks, open questions and every task with its acceptance
  criteria.
- [AGENT_PROMPT.md](../AGENT_PROMPT.md): instructions for a coding agent that works through the
  plan.
- [AGENTS.md](../AGENTS.md): rules for working in this repository.
- [LICENSE](../LICENSE): Apache License 2.0.
