---
title: Overview
tags:
  - zgo
  - overview
---

# Overview

zgo is an ahead-of-time compiler for Go. Its backend and runtime are written in Zig, it
generates native code through LLVM, and it manages heap memory with automatic reference counting
(ARC) instead of a tracing garbage collector. The plan aims at compiling unmodified Go source,
with no stop-the-world pauses and predictable peak memory.
[PLAN.md, section 1](../PLAN.md#1-goals-and-non-goals) lists the goals and the non-goals.

zgo is an independent project. It is not affiliated with or endorsed by the Go project or Google.
It is licensed under the Apache License 2.0.

## Current state

> [!warning]
> zgo compiles a small part of Go so far: `zgo build` works for programs of numbers, strings, slices, structs,
> closures, interfaces, maps, channels, `select`, `defer`, `recover` and `go` that print with `println`.
> Of the standard library, `cmp`, `errors`, `math`, `math/bits`, `slices`, `sort`, `unicode` and a few others work.
> `fmt`, `os`, `sync` and the rest are missing ([[overlay]]). Reference counts free the memory,
> except that of cycles.

Thirty-four tasks of the plan are done (T01 to T25, T30 to T36, T38 and T58 in
[PLAN.md, section 17](../PLAN.md#17-task-index)). They produced:

| Part | Where | What it does today |
| --- | --- | --- |
| Build and CI | [build.zig](../build.zig), [mise.toml](../mise.toml), [ci.yml](../.github/workflows/ci.yml) | Builds `zgo` and `zgo-front`, runs the tests and the format checks on Linux x86_64 and macOS arm64. |
| `zgo` command | [src/main.zig](../src/main.zig), [src/build.zig](../src/build.zig) | Builds an executable from a package and what it imports. Prints help, the versions of zgo, Zig, LLVM and Go, the GSIR of packages, and the MIR of packages. |
| LLVM binding | [src/codegen/llvm](../src/codegen/llvm) | Builds a module through the LLVM C API, verifies it, runs pass pipelines and writes object files, bitcode and textual IR. |
| `zgo-front` | [frontend](../frontend) | Loads, parses and type-checks Go packages, reports their errors, builds their SSA form and writes it as GSIR. |
| Run-pass harness | [test/harness.zig](../test/harness.zig), [test/run](../test/run) | Compares programs built with stock Go and with zgo. Those marked `unsupported` need something that zgo does not have yet, and the harness checks that `zgo build` refuses them. |
| GSIR reader | [src/gsir](../src/gsir), [[gsir]] | Decodes, checks and prints the files that `zgo-front` writes. The note specifies them. |
| Type descriptors | [src/lower/layout.zig](../src/lower/layout.zig), [src/codegen/llvm/descriptor.zig](../src/codegen/llvm/descriptor.zig), [runtime](../runtime), [[arc]] | Computes the memory layout of Go types and writes the descriptors that the runtime reads. The runtime can compare and hash values with them. |
| MIR | [src/mir](../src/mir), [[mir]] | The form in which references are counted: data structures, text form, verifier, analyses, and the pass that places the counts. |
| Code generation | [src/lower/lower.zig](../src/lower/lower.zig), [src/codegen/llvm/function.zig](../src/codegen/llvm/function.zig), [[abi]] | Compiles functions with numbers, control flow, calls, closures, memory, strings, slices, maps, interfaces and `defer`, by way of MIR, the checks that panic, and package-level variables. |
| Runtime | [runtime](../runtime), [[abi]] | `libzgort.a`: the start of a program, `print`, new objects, slices, strings, maps, method tables, comparisons and the messages of panics. |
| Goroutines | [runtime/sched](../runtime/sched), [[goroutines]] | Gives each goroutine a stack of a fixed size, and runs them on threads with work stealing and preemption. |
| ARC cost spike | [test/bench/arc-cost](../test/bench/arc-cost), [[arc-cost]] | Measures what reference counting costs on Go-shaped workloads, with a go/no-go recommendation. |

The directories `src/analysis`, `src/arc`, `src/link`,
`runtime/*`, `third_party/goroot` and `test/{diff,fuzz,golden,gotest}`
hold only a `.gitkeep` file. They mark the layout of
[PLAN.md, section 12.2](../PLAN.md#122-planned-layout).

## Planned

Everything else in the plan is not implemented: code for the other statements and for making objects, the ARC
memory model, cycle detection and the opt-in cycle collector, most of the standard library overlays, `zgo run` and
`zgo test`, and C interop. [PLAN.md, section 14](../PLAN.md#14-milestones) gives the milestones
and section 18 the tasks with their acceptance criteria. [[Architecture]] summarizes the planned
pipeline.

## Open questions

[PLAN.md, section 16](../PLAN.md#16-open-questions) lists the questions that the project owner
decides, with the default that the plan assumes until then. Two are recorded as decided: the
license (Apache License 2.0) and the default cycle mode (`off`). The pinned versions are listed
there with what was checked about them. The others are listed as open: whether the frontend stays
in Go in the long term, whether Windows is part of 1.0, the target priority between macOS arm64
and Linux x86_64, whether zgo-specific comment directives are accepted, and the size of the
object header (16 bytes, or the 8 bytes that [[arc-cost|the T04 spike]] proposes).

## Dependencies

- Zig, Go and LLVM at the versions pinned in [mise.toml](../mise.toml); see [[Build]].
- `golang.org/x/tools`, used by `zgo-front` ([frontend/go.mod](../frontend/go.mod)).
- No Zig package dependencies ([build.zig.zon](../build.zig.zon)) and no other pyrlyn project.
