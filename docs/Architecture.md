---
title: Architecture
tags:
  - zgo
  - architecture
---

# Architecture

[PLAN.md](../PLAN.md) is the design document. This note summarizes the pipeline it describes and
says which parts exist in the repository. For the state of each directory see [[Modules]].

## Pipeline

zgo is two programs that are installed next to each other in `zig-out/bin`:

- `zgo-front`, written in Go, reuses Go's own type checker. It loads packages with
  `golang.org/x/tools/go/packages`, type-checks them with `go/types` and builds SSA with
  `golang.org/x/tools/go/ssa`.
- `zgo`, written in Zig, is the driver and the backend. It reads what the frontend writes,
  and is planned to lower it and emit LLVM IR through the LLVM C API.

```mermaid
flowchart TD
    src["Go source and go.mod"] --> front["zgo-front (Go): load, type-check, build SSA, encode"]
    front -- "GSIR, one file per package" --> reader["GSIR reader: decode, verify"]
    subgraph backend["zgo backend (Zig)"]
        reader --> mir["Lower to MIR (planned)"]
        mir --> analysis["Whole-program and escape analysis (planned)"]
        analysis --> arc["ARC insertion and optimizer (planned)"]
        arc --> lower["MIR to LLVM IR (planned)"]
        lower --> llvm["LLVM binding: verify, passes, object files"]
    end
    llvm -. "object files (planned)" .-> link["Link with the Zig runtime (planned)"]
    link --> exe["Native executable"]
```

The boxes that are not marked "(planned)" exist: `zgo-front`, the [[gsir|GSIR]] reader and the LLVM
binding. `zgo dump gsir` runs the first two and prints the result; nothing connects them to LLVM yet.
[[mir|MIR]] exists too, with a text form that `zgo dump mir` reads, but nothing makes it from GSIR.
The stages of the backend are specified in
[PLAN.md, section 4.3](../PLAN.md#43-pass-pipeline-backend).

## Design decisions

These are decisions of the plan that the existing code already follows.

- **The frontend reuses `go/types` and `go/ssa`.** Writing a Go type checker is a multi-year
  project and `go/types` is the reference implementation
  ([PLAN.md, section 3.1](../PLAN.md#31-frontend-reuse-gos-own-type-checker)). SSA is built in
  `InstantiateGenerics` mode, so every generic function in use is instantiated
  ([frontend/load/load.go](../frontend/load/load.go), `SSA`).
- **The `go` command finds the packages.** Modules, vendoring and build constraints then work as
  in stock Go. `zgo-front` requires Go 1.27 in any patch version, both for the toolchain that
  built it and for the `go` command it runs, and rejects others before loading.
- **Every build sets the tags `zgo`, `purego` and `noasm`**, so that packages choose pure Go code
  over assembly.
- **Packages load with `CGO_ENABLED=0`.** A file outside the standard library that stock Go would
  compile with cgo is reported as an error, unless the user sets `CGO_ENABLED=0` or the file has
  a `cgo` build constraint.
- **The LLVM C API is declared by hand.** Zig 0.17 has no `@cImport`, so
  [src/codegen/llvm/c.zig](../src/codegen/llvm/c.zig) declares the subset in use and
  [src/codegen/llvm/llvm.zig](../src/codegen/llvm/llvm.zig) wraps it in typed structs. The linker
  does not compare signatures, which is why the build refuses any LLVM major version but 22.
- **LLVM errors are values.** Each LLVM context gets a diagnostic handler, because without one
  LLVM ends the process on an error. A failing call returns `error.Llvm` and the context holds
  LLVM's message.
- **The build targets the host.** `build.zig` has no `-Dtarget`: `zgo-front` and LLVM are built
  for, or found on, the host. The LLVM binding itself registers the AArch64 and X86 targets and
  its tests write objects for macOS and Linux on both.
- **Stock Go is the reference for behaviour.** The run-pass harness builds every program with
  `go` and with `zgo` and compares exit code and output; see [[test/README|Tests]].

## Memory model

The memory layout of values, the descriptors of types and their symbols exist, see [[arc]]. Counting
references does not. The plan specifies it in
[PLAN.md, sections 6 to 8](../PLAN.md#6-arc-memory-model): object layout, retain and release
insertion, the ARC optimizer, concurrency, weak references, cycle handling and escape analysis.
[[arc-cost|The T04 spike]] measured the cost of that model with hand-written variants and
recommends going ahead, on the condition that the compiler removes counts and does not only make
them cheap. Its proposal of an 8-byte object header is an open question for the owner
([PLAN.md, section 16](../PLAN.md#16-open-questions)).
