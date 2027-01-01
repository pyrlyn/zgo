# zgo — Plan

zgo is an ahead-of-time Go compiler whose backend is written in Zig. It
lowers Go through its own mid-level IR to LLVM and produces native code.
There is no tracing garbage collector: heap memory is managed with automatic
reference counting (ARC), backed by escape analysis that removes most
reference-count traffic. Reference cycles leak by default. They can be
reported, broken with weak pointers, or reclaimed by an opt-in cycle
collector.

This document is the working plan. It records decisions, the reasons for
them, what Go semantics change, and the order in which the work lands.
Decisions marked **(open)** are for the project owner to settle; see
[Open questions](#16-open-questions).

---

## Contents

1. [Goals and non-goals](#1-goals-and-non-goals)
2. [Prior art](#2-prior-art)
3. [Architecture and pipeline](#3-architecture-and-pipeline)
4. [Intermediate representations](#4-intermediate-representations)
5. [Code generation to LLVM](#5-code-generation-to-llvm)
6. [ARC memory model](#6-arc-memory-model)
7. [Cycle handling](#7-cycle-handling)
8. [Escape analysis and RC elision](#8-escape-analysis-and-rc-elision)
9. [Runtime](#9-runtime)
10. [Semantic changes and unsupported features](#10-semantic-changes-and-unsupported-features)
11. [Interop with C and the standard library](#11-interop-with-c-and-the-standard-library)
12. [Toolchain, driver and repository layout](#12-toolchain-driver-and-repository-layout)
13. [Testing strategy](#13-testing-strategy)
14. [Milestones](#14-milestones)
15. [Risks](#15-risks)
16. [Open questions](#16-open-questions)
17. [Task index](#17-task-index)
18. [Task details](#18-task-details)

---

## 1. Goals and non-goals

### Goals

- **Real Go.** Compile unmodified Go source (the language as of a pinned Go
  release, initially Go 1.27) including generics, closures, interfaces,
  goroutines, channels, `select`, `defer`/`panic`/`recover` and
  range-over-func iterators.
- **No tracing GC.** Memory is reclaimed deterministically by reference
  counting. No stop-the-world pauses, no GC tuning knobs, predictable peak
  memory.
- **Fast RC.** Most retain/release operations are removed at compile time.
  Target: under 10% throughput overhead versus `gc` on allocation-heavy
  benchmarks once the optimizer lands, and lower peak RSS.
- **Native output through LLVM** for macOS (arm64, x86_64) and Linux
  (x86_64, arm64) first; Windows later.
- **Compile the real standard library** from `GOROOT/src`, replacing only
  the packages that are tied to the `gc` runtime.
- **Cheap C interop** using the C ABI directly and `zig cc` as the C
  compiler.
- **Tooling parity where it matters:** `zgo build`, `zgo run`, `zgo test`
  accept the common `go` flags and read `go.mod`.

### Non-goals (for 1.0)

- Binary or ABI compatibility with `gc`-compiled objects or `.a` archives.
- `plugin`, `go:linkname` into the runtime, Plan 9 assembly (`.s`) files.
- Full `reflect`: `reflect.MakeFunc`, `reflect.FuncOf`, `StructOf` and
  runtime method-set synthesis are out (see §9.10).
- Matching `gc` performance on every workload. Pointer-heavy code that
  mutates shared graphs will pay for RC.
- A JIT, an interpreter, or WebAssembly (possible later; not planned).

---

## 2. Prior art

| Project | What we take from it |
|---|---|
| **TinyGo** | Uses `go/types` + `x/tools/go/ssa` as the frontend and LLVM as the backend; overlays for `runtime`, `reflect`, `sync`. Proves the frontend strategy and the stdlib-overlay approach. |
| **Swift ARC** | Owned/guaranteed (+1/+0) parameter conventions, ARC optimizer passes (pairing, code motion, RC identity), weak/unowned references via side tables. |
| **Nim ORC** | ARC plus a cycle collector that only tracks types that *can* form cycles; `acyclic` marking. Shows that a scoped backup collector is practical. |
| **Lean 4 / Koka (Perceus)** | Precise RC with borrow inference, drop specialization and in-place reuse of uniquely owned cells. |
| **Bacon–Rajan** | Synchronous and concurrent trial-deletion cycle collection. |
| **Biased RC (Choi et al.)** | Non-atomic owner counter plus atomic shared counter. |
| **Go `gc` runtime** | GMP scheduler, netpoller, channel and `select` algorithms, Swiss-table maps (Go 1.24+). We port algorithms, not code that depends on the GC. |

---

## 3. Architecture and pipeline

```
           Go source + go.mod
                  │
        ┌─────────▼──────────┐
        │  zgo-front (Go)     │  go/packages → go/types → x/tools/go/ssa
        │                     │  + cgo preprocessing (go tool cgo)
        └─────────┬──────────┘
                  │  GSIR: versioned binary SSA + type tables (per package)
        ┌─────────▼──────────┐
        │  zgo backend (Zig)  │
        │  1. GSIR reader     │
        │  2. Lower → MIR     │  explicit memory ops, ownership, unwinding
        │  3. Whole-program   │  reachability, devirt, monomorph dedupe,
        │     analyses        │  cycle-capable type graph, reflect pruning
        │  4. Escape analysis │  stack / goroutine-local / shared
        │  5. ARC insertion   │  naive, provably correct retains/releases
        │  6. ARC optimizer   │  borrow inference, pairing, sinking, reuse
        │  7. MIR → LLVM IR   │  LLVM C API
        └─────────┬──────────┘
                  │  LLVM module(s) → opt pipeline → object files
        ┌─────────▼──────────┐
        │  link (zig / lld)   │  + zgo runtime (Zig, built as bitcode/objects)
        └─────────┬──────────┘     + C objects from cgo (zig cc)
                  ▼
            native executable
```

### 3.1 Frontend: reuse Go's own type checker

Writing a Go type checker (generics, type inference, untyped constants,
method sets, embedding, init order) is a multi-year project, and
`go/types` is the reference implementation. zgo therefore ships a small Go
program, **zgo-front**, that:

1. Loads packages with `golang.org/x/tools/go/packages` honouring `go.mod`,
   build tags (adds `zgo`, `purego`, `noasm`), `GOOS`/`GOARCH`, and the
   overlay directory (§11.3).
2. Type checks with `go/types` (with `types.Info` fully populated).
3. Builds SSA with `x/tools/go/ssa` in `InstantiateGenerics` mode, so every
   generic function arrives monomorphized, and in `BareInits` mode, because
   zgo orders package initialization itself: `go/ssa` calls imported
   packages in source order, not in the order Go has required since 1.21.
4. Runs `go tool cgo` on files that `import "C"` (§11.1).
5. Serializes everything the backend needs into **GSIR** (§4.1).

zgo-front is a build dependency, not a runtime one: a single static binary
shipped alongside `zgo`. To load packages it runs the `go` command, which
resolves modules (§11.4), and reads the standard library sources from that
toolchain's `GOROOT/src`. That toolchain has to be the pinned minor version
of Go, in any patch release; zgo-front rejects others before loading.
Vendoring the sources (§12.2) would not remove the need for `go`.

Type checking covers what `go/types` checks. The errors that only the Go
compiler or linker reports, such as a function without a body or a `main`
package without `main`, are left to the backend.

Until cgo is supported (T47), packages load with `CGO_ENABLED=0`. A file
outside the standard library that stock Go would have compiled with cgo is an
error, unless the user sets `CGO_ENABLED=0` or the file has a `cgo` build
constraint.

**Alternative considered:** a Go frontend written in Zig. Rejected for 1.0:
large, risky, and it would diverge from `go/types` in subtle ways. It stays
an option once the backend is stable, and GSIR is designed so a Zig
frontend could emit it.

**Checked** with Go 1.27.1 and `x/tools` v0.54.0 on macOS arm64
(`CGO_ENABLED=0`): `net/http` and its dependencies load and build in
`InstantiateGenerics` mode without errors. That is 187 packages, 16,139
functions with bodies (1,037 of them generic instances) and 874,099
instructions. Another 715 functions have no Go body, because assembly, the
linker or the runtime provides them. Most are in `runtime`, `syscall`,
`reflect` and `internal/*`. The overlays (§11.3) must supply or avoid them.

### 3.2 Backend in Zig

Zig is a good fit for the backend and runtime:

- Direct calls into the LLVM C API through hand-declared `extern fn`s. Zig
  0.17 removed `@cImport`, so the needed subset is declared in one file.
- `comptime` for table-driven lowering, type-descriptor layouts and
  generating runtime fast paths per size class.
- Explicit allocators: the compiler uses arenas per compilation phase.
- `zig cc` / `zig build` give cross-compilation of the runtime and of C
  code from cgo with one toolchain.
- The runtime and the compiler share data-structure definitions (object
  header, type descriptors) from one Zig source of truth.

Zig is pre-1.0. We pin one Zig release in `build.zig.zon` and
`.zigversion`, and upgrade deliberately (§15). We link a pinned LLVM major
version directly; this is independent of Zig's own self-hosted backends.

**Fallback for the LLVM C API:** emit textual LLVM IR and compile it with
the pinned `zig cc`, which bundles LLVM 22.1.8. This needs no separate LLVM
installation, but adds a process and a parsing step per module. The C API
stays the plan. Checked with Zig 0.17.1 on macOS arm64:

- A `.ll` file with `invoke` and a cleanup `landingpad` compiles at `-O2`.
  When a C++ exception passes through, the cleanup runs and unwinding
  continues to the caller.
- `-mcpu=baseline+reserve_x28` lets the IR read `x28`, which is one way to
  get the pinned goroutine register of §5 on arm64.
- IR with the same unwinding code compiles to object files for
  `aarch64-linux-gnu` and `x86_64-linux-gnu`. These were not linked or run.

Not checked: zgo's own personality function, unwinding on goroutine stacks,
and compile time compared with the C API.

### 3.3 Compilation units

Default mode is **whole-program**: interface tables, reflection metadata
pruning, the cycle-capable type graph (§7.2), devirtualization and dead
code elimination all need a closed world. For build speed:

- GSIR is cached per package (keyed on source hash + flags + zgo version).
- MIR→LLVM runs per package into bitcode, cached likewise.
- Whole-program summaries are small and recomputed every build; the final
  link uses ThinLTO.

---

## 4. Intermediate representations

### 4.1 GSIR (Go SSA IR, the frontend/backend contract)

- Versioned binary format (LEB128-encoded tables, string pool, no
  pointers), one file per package, plus `zgo dump gsir` for a text form.
- Contents: type table (all named/unnamed types with layout-independent
  structure, method sets, embedded fields, struct tags), constants, global
  variables, functions as SSA (basic blocks, phis, instructions mirroring
  `x/tools/go/ssa`: `Alloc`, `Store`, `Call`, `Go`, `Defer`, `Select`,
  `MakeInterface`, `TypeAssert`, `Range`/`Next`, `MakeClosure`, `Panic`,
  `RunDefers`, ...), source positions, and the direct imports, from which
  the driver computes the init order.
- Escape hints from `ssa.Alloc.Heap` are carried but not trusted; zgo runs
  its own escape analysis.
- A reader accepts exactly one version. The cache key contains the zgo
  version, so there is nothing to convert.
- `go/ssa` v0.54.0 differs from the specification in seven places, for
  example it loses the deferred calls of a range-over-func body. The
  frontend corrects six and rejects the seventh, a rare expression, with
  an error ([`docs/go-ssa-audit.md`](docs/go-ssa-audit.md)).
- The schema lives in [`docs/gsir.md`](docs/gsir.md) and is checked by
  round-trip tests.

### 4.2 MIR (zgo mid-level IR, in Zig)

MIR is where Go semantics become explicit and where ARC lives.

[docs/mir.md](docs/mir.md) describes every operation.

- SSA form with block parameters, typed with *machine-level* types (iN,
  fN, addresses, aggregates). An address is a `ref`, which can keep an
  object alive, or a `ptr`, which is never counted (code, descriptors).
  Every value with a `ref` has a reference kind: `owned`, `borrowed`,
  `unmanaged` (stack, static, raw C pointer).
- Explicit operations: `alloc(type, site)`, `retain`, `release`,
  `retain_n`, `load`/`store` (with `ref_store` that releases the old
  value), `nil_check`, `bounds_check`, `call` / `invoke` (with an unwind
  edge) and `yield` (scheduler safepoint).
  Maps, channels, interfaces and strings are calls of runtime functions,
  whose signatures have the reference kinds.
- Every block that can be left by a panic has an explicit cleanup edge, so
  ARC insertion sees all exits, including unwinding.
- Analyses on MIR: dominators, loops, liveness, RC identity (which values
  share a referent), alias classes, call graph.

### 4.3 Pass pipeline (backend)

1. GSIR → MIR lowering (layout computation, method/itab references,
   explicit checks, defer lowering, closures to env objects).
2. Whole-program: reachability, interface method devirtualization, type
   descriptor and reflection pruning, cycle-capable type analysis.
3. Inlining of small functions and runtime fast paths (before ARC, so ARC
   sees across call boundaries).
4. Escape analysis (§8).
5. ARC insertion (§6.4).
6. ARC optimization (§6.5).
7. Check elimination (nil/bounds) using MIR facts.
8. Lowering to LLVM IR; LLVM `-O2`/`-O3` pipeline; codegen.

A MIR verifier runs after every pass in debug builds of zgo, including an
**RC balance checker** (§13.4).

---

## 5. Code generation to LLVM

- **API:** LLVM C API through `extern fn` declarations (§3.2). One `LLVMContext` per worker
  thread; packages lowered in parallel.
- **Calling convention:** internal Go functions use `fastcc`; multiple
  results return as an LLVM struct (sret when large). Functions reachable
  from C (`//export`, callbacks) get a C-ABI wrapper.
- **Current goroutine:** held in a thread-local (`threadlocal` in Zig,
  `thread_local` in LLVM). A pinned register is a later optimization.
- **Integer semantics:** Go integers wrap; no `nsw`/`nuw`. Shifts by counts
  ≥ width yield 0 (or sign fill) per spec, lowered with `select`. Division by
  zero panics via explicit check; `MinInt / -1` yields `MinInt` without
  trapping.
- **Float → int:** `llvm.fptosi.sat` / `fptoui.sat` (Go leaves out-of-range
  results implementation-defined; saturation is deterministic).
- **Nil checks:** explicit compare-and-branch in 1.0 (simpler and portable
  across unwinding, so a memory fault is never a panic, T38); later, implicit checks via guard page faults where the
  offset is small.
- **Bounds checks:** explicit, then removed by MIR range analysis and LLVM.
- **Unwinding:** zero-cost exceptions with `invoke`/`landingpad` and a zgo
  personality function in the runtime (Itanium ABI, libunwind on all
  Unix targets). Landing pads run ARC cleanups and deferred calls (§9.5).
- **Debug info:** DWARF from GSIR positions; goroutine-aware stack traces
  printed by the runtime.
- **Optimization metadata:** `!tbaa` from Go types, `noalias` for
  freshly allocated owned values, `nonnull` after nil checks,
  `dereferenceable` for known object sizes.

---

## 6. ARC memory model

### 6.1 Heap object layout

Every heap object starts with a 16-byte header:

```
 0      8                 16
 ┌──────┬─────────────────┐
 │ rc   │ type descriptor │  payload...
 └──────┴─────────────────┘
```

- `rc` (64-bit): strong count in the low bits; flag bits for *immortal*
  (static data, never counted), *local* (non-atomic, goroutine-owned),
  *has-side-table* (weak refs / finalizer / cycle-collector state; the
  count then lives in the side table), *buffered* (in the cycle
  collector's candidate buffer).
- `type descriptor`: size, pointer map (offsets of managed fields),
  drop function, cycle-capable flag, and reflection metadata if retained
  ([docs/arc.md](docs/arc.md)).
- Objects with no managed fields (e.g. `[]byte` backing arrays, numeric
  structs) use the same header; their drop is just `free`.

Immortal objects: string literals, composite-literal constants placed in
read-only data, zero-size allocations (a single shared object, as in
`gc`), and package globals' static initializers.

### 6.2 Managed values

| Go value | Representation | What is counted |
|---|---|---|
| `*T` | thin pointer (may be interior) | referent object |
| slice | `{ptr, len, cap}` | backing array object |
| string | `{ptr, len}` | backing bytes object (immortal for literals) |
| interface | `{itab or type, data}` | data object when pointer-shaped or boxed |
| `map[K]V` | pointer to map object | map object |
| `chan T` | pointer to channel object | channel object |
| func value | pointer to closure object `{fn, env...}` | closure object |
| `unsafe.Pointer` | thin pointer | referent (managed) |
| `uintptr` | integer | nothing |

### 6.3 Interior pointers

Go allows `&s.f`, `&a[i]`, sub-slices and sub-strings, so a pointer may not
point at an object's header. Resolution:

- **Allocator invariant:** small objects (≤ 32 KiB) live in pages dedicated
  to one size class, as in `gc`/mimalloc. A page map (two-level radix over
  the address space) gives the page's base and size class, so the object
  base is `page + ((p - page) / size) * size` (division by a
  per-class magic multiplier). Large objects get their own spans,
  registered in the same map. Measured against a reserved range with a flat
  table and against self-describing aligned slabs in
  [the T04 spike](docs/spikes/arc-cost.md).
- **Static fast path:** in most code the compiler knows a pointer is an
  object base (it came from `alloc`, or from a field load of a pointer
  type that only ever holds bases). MIR tracks a `base`/`maybe-interior`
  lattice; only `maybe-interior` values pay for the page-map lookup.
- Pointers to stack slots, globals and C memory are `unmanaged`; the page
  map lookup returns "not heap" and RC operations are skipped. A
  `maybe-interior` pointer whose provenance is unknown always goes through
  the lookup (the common sources are `unsafe` and reflection).

### 6.4 Retain/release insertion

Conventions (Swift-style, refined later by inference):

- **Parameters are borrowed (+0)** by default: the caller guarantees the
  value lives for the call. The callee retains only if it stores or
  returns it.
- **Results are owned (+1).**
- **Stores into heap/global locations consume** an owned value and release
  the previous one (`ref_store` = load old, store new, release old; atomic
  exchange when the destination may be shared, §6.7).
- **Loads from heap locations produce borrowed values** that are promoted
  to owned (retain) only if they must outlive a point where the location
  could be overwritten or the container released.
- Locals: an owned SSA value is released after its last use on every path,
  including the unwind edge.

Insertion algorithm: compute liveness per managed value over MIR, insert a
`release` at each path's last use (or on edges leaving the live range),
insert `retain` where a borrowed value flows into a consuming position.
This naive placement is correct by construction and is what debug builds
use; everything else is optimization.

### 6.5 ARC optimizer

T24 does 1 to 3 without a pass that removes counts: it finds out first what needs none
([docs/mir.md](docs/mir.md#counts-that-are-not-needed)), which needs no search for pairs. 6 is not done: the heap gives
the memory that was freed last to the next object of its class anyway
([docs/perf/counts.md](docs/perf/counts.md#memory-that-is-used-again)). The full list:

1. **Borrow inference** (Perceus/Lean): for each function, infer which
   parameters can stay borrowed and which results can be returned
   borrowed from an argument; rewrite call sites.
2. **RC identity + pairing:** remove `retain x; ...; release x` pairs with
   no intervening operation that could free `x` (calls proven not to
   release it, by summary).
3. **Code motion:** sink retains toward uses and hoist releases toward
   definitions to expose pairs; never move across a potential free of the
   same RC identity.
4. **Copy and projection forwarding:** retaining a struct whose fields are
   already owned elsewhere becomes field-level, and vice versa.
5. **Drop specialization:** inline the type's drop at a final release when
   the type is known, so fields are released directly.
6. **Reuse (Perceus):** when a uniquely owned object of size class S dies
   and an allocation of the same class follows on the same path, reuse
   the memory in place (`append` on a uniquely owned slice, rebuilding a
   struct in a loop).
7. **Uniqueness-based in-place updates:** `s = append(s, x)` and
   copy-on-write patterns in runtime helpers check `rc == 1` (local) to
   skip copies.
8. **Loop RC hoisting:** retain once before a loop instead of per iteration
   when the referent is loop-invariant.

Function summaries (does it release argument N? does it store it? can it
panic?) feed the interprocedural parts and are cached per package.

### 6.6 Deallocation

- On `release` to zero: release the managed fields, which the bitmap of the
  type descriptor has, and then free. This is **iterative** (a per-P work
  list), so freeing a million-node linked list does not overflow the stack.
- **Bounded release cascades:** if a cascade exceeds a budget (default
  10k references and objects), the remainder stays in the work list. Later
  releases and allocations of the P go on with it in slices, and so does the
  scheduler for an idle P, so a single `release` never causes an unbounded
  pause on a latency-sensitive goroutine
  ([docs/arc.md](docs/arc.md#counts)). Configurable
  (`ZGODEBUG=releasebudget=N`, `0` = always synchronous).
- Allocator: per-P (processor) caches of size-class pages with free lists.
  An object freed on another P goes to a list of the page's owner. Pages go
  back to the OS with `madvise` after idle time ([docs/heap.md](docs/heap.md)).

### 6.7 Concurrency and races

Two problems Go's GC hides:

1. **Atomicity of counts.** Objects shared between goroutines need atomic
   increments. Plan:
   - Phase 1: all counts atomic (relaxed increment, acquire-release
     decrement), correct everywhere.
   - Phase 2: objects proven goroutine-local by escape analysis are
     allocated with the *local* bit and use plain increments; if such an
     object later escapes through a path the analysis could not see
     (`unsafe`, reflection), the escape point "publishes" it (sets the
     count atomic, with a fence).
   - Phase 3 (if benchmarks justify it): **biased RC keyed by goroutine**:
     the allocating goroutine owns a non-atomic counter, others use an
     atomic shared counter. Goroutine migration between threads is safe
     because a goroutine runs on one thread at a time and the scheduler
     fences on migration.

   Phases 2 and 3 make uncontended counts cheaper, mostly on x86_64. They do
   not help an object that many threads count at once: on an Apple M3 Max,
   16 threads on one object were over 1000 times slower than borrowing it,
   with or without biased counts ([the T04 spike](docs/spikes/arc-cost.md)).
   Only removing the counts does, so borrow inference and loop hoisting
   (§6.5) come first.

2. **Racy pointer loads.** In `gc`, a data race on a single pointer word is
   a logic bug but memory-safe. With naive ARC, thread A loads `p.f`,
   thread B stores a new value into `p.f` and releases the old referent to
   zero, then A retains freed memory: a use-after-free. zgo keeps racy
   programs **memory-safe** (still logically racy) with **epoch-deferred
   reclamation**:
   - When a *shared* (non-local) object's count reaches zero, its drop
     runs, but its memory goes to a per-P quarantine list stamped with the
     current global epoch.
   - Every P advances its epoch at scheduler safepoints; memory in
     quarantine is freed when all Ps have passed the stamped epoch.
   - A retain on a quarantined object is a no-op in release builds and a
     reported race (with both stacks when available) under `-race`-like
     `zgo build -rcdebug`.
   Local objects skip quarantine. Cost: delayed reuse of shared memory,
   one epoch counter load at safepoints.

`sync/atomic.Pointer[T]` and `atomic.Value` use atomic exchange plus the
same quarantine, so lock-free structures built on them stay safe.

### 6.8 Weak references

- **`weak.Pointer[T]`** (standard since Go 1.24) is native: `weak.Make`
  attaches a side table to the object holding the strong count, a weak
  count and the object pointer. `Value()` performs a *try-retain* (CAS that
  fails at zero) and returns nil if the object is dead. The side table
  outlives the object until the weak count reaches zero.
- **`unique.Make`** is built on weak pointers: interned values are held
  weakly in a concurrent map.
- **zgo extension** for code that wants deterministic, collector-free
  memory: a `//zgo:weak` field directive marks a pointer field as
  non-owning (unowned semantics: no count, trap in `-rcdebug` if accessed
  after free; nil-checked weak semantics with `//zgo:weak nilable`). This
  is opt-in and only meaningful with the cycle collector off.

### 6.9 Finalizers and cleanups

- `runtime.SetFinalizer` and `runtime.AddCleanup` attach entries in the
  side table. They run when the count reaches zero, on a dedicated
  finalizer goroutine (as in `gc`), never inline in the releasing
  goroutine.
- A finalizer receives the object, which is resurrected for the call; if
  it stores the object somewhere, the object stays alive (count > 0 after
  the call) and the finalizer is cleared, matching `gc` semantics.
- Objects with finalizers inside a garbage cycle: the collector runs the
  finalizers of the cycle in unspecified order before freeing (Go leaves
  this unspecified; `gc` never runs them for cycles—zgo documents its
  behavior, §10).

---

## 7. Cycle handling

### 7.1 Why cycles need an answer

Cycles are common in real Go code and in the standard library itself:
`context.cancelCtx` (parent ↔ children map until cancel), `net/http`
connection and transport bookkeeping, `container/list` (element ↔ list),
`*testing.T` parent/child, closures that capture themselves through a
variable, doubly linked structures, observer patterns. Requiring weak
annotations everywhere would mean editing the standard library and most
dependencies, which defeats "compile real Go".

A cycle collector is still a collector, and zgo promises not to have one.
The owner therefore decided that it is **off by default**: cycles leak unless
a build asks for `-cycles=collect`. Long-running programs that use the
packages above should be checked with `-cycles=detect`.

### 7.2 Design: ARC + scoped trial-deletion collector ("ORC" mode, opt-in)

- **Cycle-capable types.** A whole-program analysis builds the type graph
  of managed fields (interfaces and `any` count as edges to every type that
  is boxed into them; closures count as edges to captured types). Types in
  no strongly connected component are **acyclic** and are never tracked.
  In practice: strings, byte slices, numeric structs and most leaf types
  are never tracked.
- **Candidate buffer.** When a release on a cycle-capable object leaves a
  non-zero count, the object is added to a per-P candidate buffer (once,
  via the *buffered* flag).
- **Collection** (Bacon–Rajan synchronous trial deletion): mark-gray
  (trial-decrement internal edges), scan (restore externally referenced
  subgraphs), collect-white (free garbage cycles). Runs when the buffer
  exceeds a threshold, on `runtime.GC()`, and incrementally at
  safepoints with a time budget.
- **Concurrency.** Phase 1: the collector runs with the world stopped
  briefly per batch (simple, correct; pauses bounded by candidate set
  size, not heap size). Phase 2: concurrent variant (Bacon–Rajan
  concurrent cycle collection with the epoch scheme of §6.7 providing the
  safety net).
- **Hints:** `//zgo:acyclic` on a type declaration asserts it is never part
  of a cycle (removes tracking; checked in `-rcdebug` builds).

### 7.3 Modes

| Flag | Behavior | Use |
|---|---|---|
| `-cycles=off` (default) | ARC only, no tracking cost and no collector code in the binary | Deterministic memory. Cycles leak. |
| `-cycles=detect` | ARC only; at exit and on `runtime.GC()` the collector runs in report-only mode and prints leaked cycles with allocation sites | Making a program cycle-free. |
| `-cycles=collect` | ARC + scoped cycle collector | Ordinary Go code that creates cycles and cannot be changed. |

---

## 8. Escape analysis and RC elision

Escape analysis decides, per allocation site, one of:

1. **Stack** — does not outlive the frame. No header count, no RC at all;
   the value is `unmanaged`. Includes non-escaping `new`, `&T{}`, slices
   with a small constant capacity, and closures not stored or passed
   to escaping parameters. What the runtime makes, such as strings and
   `[]byte(s)` temporaries, is on the heap.
2. **Goroutine-local heap** — outlives the frame but never reaches another
   goroutine (not sent on a channel, not stored in a global or a shared
   object, not captured by a `go` statement). Non-atomic RC, skips the
   quarantine.
3. **Shared heap** — everything else. Atomic RC, quarantine on free.

Algorithm: interprocedural, flow-insensitive connection graph (in the
style of Choi et al. and Go's own escape analysis), with per-function
parameter summaries ("parameter N leaks to result M / to heap / to
another goroutine / nowhere"). Summaries are computed bottom-up over the
call graph's SCCs; interface calls use the devirtualized target set (T59)
or fall back to "leaks to heap". docs/mir.md describes it.

Additional RC elision driven by the same facts:

- Values derived from a stack or immortal object carry no RC.
- A borrowed value whose source cannot change during its live range
  (a local variable not address-taken, a parameter) needs no retain.
- `for _, v := range s` over a slice of pointers borrows each element
  while `s` is unchanged.
- Method calls on `*T` receivers borrow the receiver.

`zgo build -m` prints escape decisions per line, like `go build
-gcflags=-m`. `zgo dump mir` shows the counts that are left.

---

## 9. Runtime

The runtime is written in Zig (`runtime/`) and linked into every program.
Go-visible packages (`runtime`, `sync`, `reflect`, ...) are provided as Go
overlays that call into it (§11.3).

### 9.1 Goroutines and stacks

- **Stackful coroutines.** Context switch is a small assembly routine per
  target (callee-saved registers + stack pointer), written in Zig inline
  asm. Not `std.Io.fiber`: with Zig 0.17.1 its callers can lose `x30` on
  AArch64.
- **Stacks cannot be copied** (there is no GC pointer map to fix up
  pointers into a moved stack). Instead each goroutine gets a **virtual
  reservation** (default 256 KiB on 64-bit, configurable per program with
  the `-stack=` build flag or `ZGOSTACK=` at run time; Go has no per-goroutine
  stack size API, so neither does zgo), committed lazily by the OS, with a
  guard of 64 KiB that turns overflow into a Go `runtime: goroutine stack
  exceeds limit` fatal error (stack overflow in Go is fatal, not a
  recoverable panic, so semantics match). Stacks are pooled and
  `madvise`-d when many are free. Variables of more than 16 KiB are on the heap.
- Linux before 6.13 allows about 32,000 goroutines with its default
  `vm.max_map_count`, as each guard divides a mapping. Later versions have
  guards inside a mapping (`MADV_GUARD_INSTALL`).
- Memory cost: one committed page minimum per goroutine (4 KiB on Linux,
  16 KiB on Apple Silicon) versus 2–8 KiB in `gc`; a million goroutines
  reserve 256 GiB of address space (fine within 47-bit user space) and
  commit 4–16 GiB worst case. Documented; tunable.
- Main goroutine runs on a large stack (default 8 MiB reservation).

### 9.2 Scheduler

- **GMP model** ported from `gc`: G (goroutine), M (OS thread), P (logical
  processor, `GOMAXPROCS`). Per-P run queues with work stealing, a global
  queue, `runnext` slot, spinning Ms.
- **Preemption:** cooperative safepoints at the start of functions that can
  call themselves and at loop back-edges. Each polls one global flag that a
  monitor thread sets when a goroutine runs for more than 10 ms while others
  wait (T31: a load and a branch need no register, which a budget counter
  does). Phase 2: signal-based async preemption at safepoints recorded by the
  compiler.
- **Syscalls:** blocking syscalls hand off the P (`entersyscall` /
  `exitsyscall`), so other goroutines keep running. The monitor thread takes
  the P of a call that is long, and `os/signal` waits in such a call.
- **Netpoller:** kqueue (macOS/BSD), epoll (Linux), IOCP (Windows, later).
  Network and pipe I/O park the goroutine; each P has an ordered tree of
  timers, and a timer never leaves it (T36: one lock is enough for both).
  They are integrated with the poller, matching Go 1.23+ timer semantics.
- Epoch advance (§6.7) and cycle-collector increments run at scheduler
  safepoints.

### 9.3 Channels

- `hchan` structure mirroring `gc`: lock, circular buffer, send/receive
  wait queues, `closed` flag. Ownership of an element moves with its bytes,
  into the buffer and out to the receiver, so nothing is counted.
- Fast paths for unbuffered handoff directly into the parked receiver's
  stack slot, as in `gc`.
- `close`, receive from closed channel, nil channel blocking, `len`/`cap`
  match the spec.

### 9.4 Select

- Lowered to a runtime call with an array of cases (compiler-built on the
  stack). Algorithm from `gc`: random poll order (fairness), lock all
  channels in address order (deadlock avoidance), check readiness, enqueue
  on all, park, dequeue from the rest on wakeup.
- go/ssa turns a `select` with one case and no `default` into the operation of
  the channel, and one without cases only parks the goroutine.

### 9.5 Defer, panic, recover

- **Open-coded defers** (as in `gc` since 1.14) for functions whose
  defers are not in loops: a flag for each in the frame, deferred
  calls emitted inline at each return and in the landing pad.
- Functions with other defers have a list of records on the heap, which
  starts in their frame. It cannot be one chain for the goroutine: the
  body of a range-over-func loop adds to the list of the function around
  the loop while the iterator has deferred calls of its own.
- **Panic** allocates a panic record and starts a forced unwind, which
  looks for no handler first; each frame's landing pad runs ARC cleanups
  and deferred calls. **Recover** is only effective when called directly
  by a deferred function during a panic, checked by comparing the caller
  frame with the panic record's current deferring frame.
- Runtime errors (nil dereference, bounds, divide by zero, failed type
  assertion, closed-channel send, nil map write) raise `runtime.Error`
  panics with the same messages as `gc`, so tests that match on messages
  pass.
- Unrecovered panic: print the value and goroutine traces, exit 2.
- `runtime.Goexit`: runs deferred calls via the same unwinding path with a
  non-recoverable marker.

### 9.6 Maps

- **Swiss table** (open addressing, probing of eight entries at once with one
  word; Go 1.24's design) in Zig, specialized at compile time for common key
  types (integers, strings) and generic over a type's hash/equal functions
  otherwise. One table grows as a whole; `gc` splits large maps to bound the
  time of one insert.
- Per-map random hash seed; iteration starts at a random offset (Go's
  random iteration order is preserved, programs relying on order still
  break as they would with `gc`).
- Iteration while mutating follows the spec (entries added may or may not
  be seen; deleted entries not yet reached are not produced). An iterator
  keeps the groups it started with, and looks its keys up again if the map
  has others by then, as in `gc`.
- Keys and values are owned by the map: insert retains, delete and
  overwrite release, map drop releases all entries.
- `clear(m)`, `maps` package functions and `range` over maps supported;
  hash functions for interface keys panic on unhashable dynamic types as
  in `gc`.

### 9.7 Slices and strings

- `append` growth policy identical to `gc` (so capacity-observing tests
  behave the same); uniquely owned slices grow in place via `realloc`
  when the allocator can (§6.5 reuse).
- Slices alias exactly as in Go; sub-slicing retains the backing array.
- Strings are immutable; `[]byte(s)` and `string(b)` copy unless escape
  analysis proves the copy unobservable (same optimizations as `gc`:
  map lookups by `string(b)`, comparisons, `for range []byte(s)`).
- String concatenation uses a size-precomputed single allocation;
  `strings.Builder` uses the unique-ownership fast path.
- Substrings keep the whole backing array alive, as in `gc` (no
  surprise compaction).

### 9.8 Interfaces

- Empty interface: `{type descriptor, data}`; non-empty: `{itab, data}`.
- **Itabs are generated at compile time** for every (concrete type,
  interface) pair of a conversion in the program; for assertions and
  conversions between interfaces, the runtime builds them from method
  tables in type descriptors and caches them in a concurrent hash map.
  Whole-program analysis (T59) can add pairs at compile time.
- Pointer-shaped values are stored directly; other values are boxed in a
  heap object (stack-allocated when the interface does not escape).
- Type switches compile to descriptor-pointer comparisons (and hashed
  dispatch for large switches).

### 9.9 Closures and method values

- Closures are heap (or stack, if non-escaping) objects
  `{header, fn, captured...}`, and functions that capture nothing are data; captured variables that are mutated are
  boxed per Go semantics (`ssa.Alloc` heap cells).
- Method values bind the receiver in a closure; method expressions are
  plain functions.
- **Range-over-func** (`iter.Seq`): the yield closure is an ordinary
  closure; `iter.Pull` uses a dedicated coroutine (a goroutine-like stack
  switched without the scheduler), as `gc` does.

### 9.10 Reflection

Supported (metadata emitted only for types reachable from `reflect`
call sites or stored in interfaces that reach them):

- `reflect.TypeOf`, `ValueOf`, `Kind`, `Elem`, `Field`/`NumField`,
  struct tags, `Method`/`NumMethod` and `Call` for compiled methods,
  `Value.Set*`, `Index`, `MapIndex`/`SetMapIndex`/`MapRange`, `New`,
  `MakeSlice`, `MakeMap`, `MakeChan`, `Append`, `Copy`, `DeepEqual`,
  `Value.Interface`, `Zero`, `Indirect`, `Convert` for supported kinds.
- Enough for `encoding/json`, `encoding/xml`, `encoding/gob`, `fmt`,
  `text/template`, `html/template`, `flag`, `testing`.

Not supported in 1.0 (panic with a clear message): `reflect.MakeFunc`,
`FuncOf`, `StructOf`, `ArrayOf`/`SliceOf`/`MapOf`/`ChanOf` for types not
present in the program, `Method` on methods eliminated as dead code
(`//zgo:keep` or a `-reflect=full` flag retains all methods).

`reflect.Value` holds a managed reference to its data and participates in
ARC like any other value.

### 9.11 `sync`, `runtime` and friends

- `sync.Mutex`, `RWMutex`, `WaitGroup`, `Once`, `Cond`, `Map` ported, with
  the runtime providing semaphores (`runtime_Semacquire`/`Semrelease`).
- `sync.Pool`: per-P caches; since there is no GC cycle to clear pools,
  pools are trimmed by the scheduler on memory pressure and on
  `runtime.GC()` (a `Pool` still may drop items at any time, as specified).
- `runtime.NumGoroutine`, `Gosched`, `GOMAXPROCS`, `Caller(s)`, `Stack`,
  `KeepAlive` (meaningful only as an optimization barrier), `LockOSThread`
  supported. `runtime/debug.SetGCPercent` and friends are accepted and
  ignored (§10).

---

## 10. Semantic changes and unsupported features

Things that behave differently because there is no tracing GC, or because
of other zgo design choices. Each item has a diagnostic or documented
behavior; nothing changes silently.

| Area | `gc` | zgo |
|---|---|---|
| Cycles | Collected | Leak by default (`-cycles=off`); reported in `detect`; collected in `collect`. |
| Memory reclamation timing | At some GC cycle | Immediately on last release (shared memory after an epoch); finalizers on finalizer goroutine soon after. |
| Finalizers in cycles | Never run | Run before the cycle is freed, unspecified order, in `collect`. Never run in the other modes. |
| `runtime.GC()` | Full collection | Trims pools and drains the release queue. Also reports cycles in `detect` and collects them in `collect`. |
| `GOGC`, `GOMEMLIMIT`, `debug.SetGCPercent`, `SetMemoryLimit` | Tune GC | Accepted, no effect (memory limit may later trim caches). |
| `runtime.MemStats` | GC fields populated | Allocation fields accurate; GC fields zero; `NumGC` counts cycle collections. |
| Hiding pointers in `uintptr` | Unsafe but works if object reachable otherwise | Same rule; an object kept alive *only* through a `uintptr` is freed (same as `gc` in theory, but `gc` often tolerates it in practice). Patterns sanctioned by `unsafe.Pointer` rules (conversion in one expression, `syscall` arguments) work. |
| Data races on pointers | Memory-safe | Memory-safe via quarantine (§6.7); detected by `-rcdebug`. Races on multi-word values (slices, interfaces, strings) are undefined in both. |
| Goroutine stacks | Growable, copied | Fixed virtual reservation; deep recursion limited by `ZGOSTACK` (default 256 KiB, main 8 MiB). |
| Leaked goroutines | Leak stack + referenced memory | Same. |
| Deterministic destruction | No | Yes for acyclic data in `-cycles=off`; an opt-in `//zgo:drop` hook is a possible extension (not planned for 1.0). |
| Plan 9 assembly (`.s`) | Supported | Unsupported; build with `purego`/`noasm` fallbacks (§11.3). |
| `plugin` | Supported (some OSes) | Unsupported. |
| `go:linkname` to runtime internals | Tolerated for listed symbols | Only the symbols zgo's overlays define. |
| Order of variable reads and calls in one expression (unspecified in Go) | Mostly reads variables after the calls | Left to right ([audit](docs/go-ssa-audit.md)). |
| `T.Method[A]` as a value in a generic function, where the method is generic and depends on its type parameters | Supported | Compile error; call the method in a function. |
| `reflect.MakeFunc`, `FuncOf`, `StructOf` | Supported | Unsupported in 1.0 (§9.10). |
| Stack traces / `runtime.Callers` | Exact | The same functions, files and lines, also through inlined calls, from tables in the program. |
| Performance profile | GC CPU + pauses | RC CPU on pointer-heavy mutation; no collection pauses unless `-cycles=collect`; lower RSS is a goal. |

Programs that rely only on documented Go semantics should behave the same
except for leaked cycles, stack limits and the unsupported features
above.

---

## 11. Interop with C and the standard library

### 11.1 cgo

- zgo-front runs `go tool cgo` (from the pinned Go toolchain) to split
  `import "C"` files into Go stubs and C sources; the C parts compile with
  `zig cc` for the target, so cross-compiling cgo programs needs no
  separate C toolchain.
- **Calls into C** use the C ABI directly (no `cgocall` trampoline into a
  separate thread stack); because goroutine stacks are fixed reservations,
  a call into C runs on the goroutine stack when the reservation is large
  enough (`ZGOCSTACK`, default switches to a per-M system stack of 8 MiB
  for safety). Blocking C calls hand off the P like syscalls.
- **Pointer passing rules** follow cgo's: Go memory passed to C must not be
  retained by C after the call unless pinned. `runtime.Pinner.Pin` = retain
  (and mark "pinned" so `-rcdebug` can check unpinning); `cgo.Handle`
  holds a strong reference in a handle table.
- **Callbacks** (`//export`): C-ABI wrapper attaches the calling thread to
  the runtime (as an M without P, acquiring one), runs the Go function as
  a goroutine on the current thread, propagates panics as fatal errors at
  the C boundary (as `gc` does).
- **Direct C without cgo** (zgo extension, later): `//zgo:extern "C"
  func f(...)` declarations for zero-overhead calls when no C preamble is
  needed.

### 11.2 Calling zgo from C / building libraries

- `-buildmode=c-archive` and `c-shared` produce a static/dynamic library
  plus a header, with the runtime initialized lazily on first call or
  explicitly via an exported init function.

### 11.3 Standard library

Strategy (proven by TinyGo): compile the real `GOROOT/src` at a pinned Go
version, with **overlays** for packages bound to the `gc` runtime.

- **Replaced by zgo overlays (Go wrappers over the Zig runtime):**
  `runtime`, `runtime/debug`, `internal/runtime/*`, `internal/abi`,
  `internal/bytealg` (pure Go + Zig fast paths), `internal/cpu`,
  `reflect` (and `internal/reflectlite`), `sync` and `sync/atomic`
  runtime hooks, `weak`, `unique`, `iter` (Pull coroutine), `os/signal`
  hooks, `syscall` / `internal/syscall/unix` runtime parts, `time`
  timer hooks, `internal/poll` runtime hooks, `testing` hooks for
  benchmarks.
- **Compiled unmodified with tags `zgo,purego,noasm`:** everything else.
  Packages that ship assembly but have pure-Go fallbacks (most of
  `crypto/*`, `math`, `math/big`, `hash/crc32`, `internal/bytealg`) use
  the fallbacks. No tag selects those of `math` and some others, so small
  overlay files do. Hot ones get Zig or LLVM-intrinsic implementations in
  overlays later (e.g. AES-NI/ARMv8 crypto via LLVM intrinsics).
- **Tiers:**
  - Tier 1 (M7): `errors`, `fmt`, `strings`, `strconv`, `bytes`, `unicode/*`,
    `sort`, `slices`, `maps`, `math`, `math/bits`, `bufio`, `io`, `os`,
    `path/filepath`, `time`, `sync`, `context`, `encoding/json`,
    `encoding/binary`, `flag`, `log`, `log/slog`, `container/*`,
    `testing`.
  - Tier 2 (M9): `net`, `net/http`, `crypto/*`, `crypto/tls`, `compress/*`,
    `archive/*`, `os/exec`, `text/template`, `html/template`, `regexp`,
    `database/sql`.
  - Tier 3 (best effort): `go/*`, `debug/*`, `runtime/pprof` (CPU
    profiling via signal sampling; heap profiles from allocation-site
    counters), `plugin` (unsupported).
- Each tier's exit criterion is passing the package's own `go test` suite
  under zgo, minus an explicit, reviewed list of expected failures.

### 11.4 Third-party modules

Modules are fetched by the Go toolchain's module machinery inside
zgo-front (`go/packages` uses `go list`), so `go.mod`, `go.sum`, proxies and
vendoring work as usual. Modules with `.s` files and no `purego` fallback
fail with a clear error naming the file.

---

## 12. Toolchain, driver and repository layout

### 12.1 Driver

```
zgo build [-o out] [-O0|-O1|-O2|-O3] [-cycles=off|detect|collect] [-rcdebug] [-m]
          [-buildmode=exe|c-archive|c-shared] [-tags ...] [packages]
zgo run   [packages] [args]
zgo test  [packages] [-run ...] [-bench ...]
zgo dump  gsir|mir|llvm [packages]      # debugging
zgo env
```

`GOOS`/`GOARCH` select the target; the runtime is cross-compiled by Zig;
linking uses Zig's bundled linker / LLD.

### 12.2 Planned layout

```
zgo/
├── mise.toml, build.zig, build.zig.zon, .zigversion
├── frontend/               # zgo-front (Go module)
│   ├── load/               # go/packages, overlays, build tags, cgo
│   └── emit/               # GSIR writer
├── src/                    # backend (Zig)
│   ├── main.zig            # driver
│   ├── gsir/               # reader, schema
│   ├── mir/                # IR, builder, verifier, printer, counts, escape
│   ├── lower/              # GSIR → MIR
│   ├── analysis/           # callgraph, cycle types, summaries
│   ├── arc/                # insertion, optimizer, balance checker
│   ├── codegen/llvm/       # MIR → LLVM IR, debug info
│   └── link/
├── runtime/                # Zig runtime
│   ├── alloc/  rc/  cycle/  sched/  chan/  map/  str/
│   ├── iface/  panic/  reflect/  netpoll/  timer/  os/
├── overlay/                # Go sources replacing GOROOT packages
├── third_party/goroot/     # pinned GOROOT/src snapshot (or fetched)
├── test/
│   ├── run/  golden/  diff/  gotest/  fuzz/  bench/
└── docs/                   # gsir.md, mir.md, arc.md, runtime.md, semantics.md
```

---

## 13. Testing strategy

### 13.1 Unit tests (Zig)

- `zig build test` covers every backend pass and runtime module: MIR
  builder/verifier, escape analysis on hand-written MIR, ARC insertion and
  each optimizer rule, maps (property tests against a reference model),
  channels and select (deterministic scheduler), allocator, cycle
  collector on synthetic graphs, epoch quarantine.

### 13.2 Golden IR tests

- `test/golden/`: small Go programs with expected MIR and LLVM IR
  fragments, checked with a FileCheck-style matcher (implemented in Zig).
  Each ARC optimization has positive and negative cases ("retain must
  remain here because the call may release").

### 13.3 Execution tests

- `test/run/`: Go programs that must behave as they do with stock Go
  (`test/README.md`).
- **Go's own `$GOROOT/test` suite** (thousands of `// run` / `// errorcheck`
  programs): run the `run` and `runoutput` cases; track pass rate per
  milestone with a checked-in expected-failure list that may only shrink.
- **Standard library `go test` suites** under zgo per tier (§11.3).
- **Differential testing** (`test/diff/`): compile with `gc` and zgo, run,
  compare output; includes randomized programs from a Go program generator
  (gosmith-style, extended with goroutines and channels), minimized on
  mismatch.

### 13.4 Memory correctness

- **RC balance checker:** `-rcdebug` builds keep shadow counts and
  allocation-site tags; at exit and on demand, report leaked objects
  (excluding immortal), double releases, retains on quarantined objects,
  and use-after-free.
- **Leak gate in CI:** every `test/run` program must exit with zero live
  non-immortal objects (after a final cycle collection in `collect` mode,
  and with no collection in `detect` mode for programs marked acyclic).
- **Optimizer equivalence:** each test runs with ARC optimization on and
  off; results and leak reports must match.
- Runtime built with AddressSanitizer and ThreadSanitizer in a CI job;
  generated code built with ASan instrumentation via LLVM for a subset.

### 13.5 Concurrency

- Deterministic scheduler mode (`ZGODEBUG=schedseed=N`, single M,
  seeded choice at every safepoint) to reproduce interleavings; stress
  runs over many seeds for channel/select/sync tests.
- Long-running soak tests (hours) for the scheduler, netpoller and epoch
  reclamation on multi-core machines.

### 13.6 Fuzzing

- Zig fuzz targets for the GSIR reader (malformed input), map operations,
  select case sets, allocator.
- Go-level fuzzing via `zgo test -fuzz` once `testing` fuzzing support
  lands.

### 13.7 Performance

- Benchmark suite: Go benchmarks game programs, `golang.org/x/benchmarks`
  (`bent` subset), `encoding/json`, `net/http` hello server, binary-trees
  (allocation-heavy), a goroutine ping-pong, map-heavy and string-heavy
  workloads.
- Metrics: wall time, CPU, peak RSS, p50/p99 latency for the HTTP server,
  RC operations executed per allocation (from `-rcdebug` counters),
  binary size, compile time.
- Compared against `gc` and TinyGo on every milestone; regressions over
  5% block merges once M5 lands.

### 13.8 CI

- Targets: macOS arm64, Linux x86_64, Linux arm64.
- A single entry point, `mise run ci`, which calls `zig build ci` with the
  pinned tools, runs the same steps locally and on hosted runners, so the
  project can gate merges on local runs if hosted CI is unavailable.
- Hosted CI runs the formatting check and `go vet`, then Linux, then macOS.
  It starts once per pull request, when it is opened or marked ready for
  review; comment `/ci` to run it again for the last commit.

---

## 14. Milestones

Each milestone has a demonstrable exit criterion. Sizes are relative
(S < M < L < XL), not calendar estimates.

| # | Name | Scope | Exit criterion | Size |
|---|---|---|---|---|
| M0 | Foundations | Repo, Zig/LLVM/Go pins, `build.zig`, zgo-front skeleton, GSIR schema v0 + reader, MIR data structures + verifier + printer, CI entry point | `zgo dump gsir` and `zgo dump mir` work on a package with functions over integers | M |
| M1 | Hello, native | Lowering of integers, floats, bools, structs, arrays, control flow, calls, multiple results, globals, `init`, string literals, `println`; MIR → LLVM; link with a minimal runtime | `hello.go` and integer-only programs from `$GOROOT/test` run; golden IR tests in place | M |
| M2 | Heap and naive ARC | Allocator, object header, `new`/`&T{}`, slices, `append`, strings ops, maps (Swiss table), closures; naive ARC insertion; nil/bounds checks; `-rcdebug` balance checker | Allocation programs run with zero leaks and zero RC errors under `-rcdebug` | L |
| M3 | The rest of the sequential language | Interfaces, itabs, type switches/assertions, methods/embedding, generics (monomorphized), defer/panic/recover with landing pads, runtime errors, range-over-func, `iter.Pull` | ≥ 70% of sequential `$GOROOT/test` run cases pass | L |
| M4 | Concurrency | Goroutines, stacks, single-M then multi-M scheduler, channels, select, timers, `sync`, atomic RC everywhere, epoch quarantine, netpoller (kqueue/epoll) | Channel/select tests pass across 1,000 seeds; parallel stress tests clean under TSan-built runtime | XL |
| M5 | ARC optimizer and escape analysis | Escape analysis (stack/local/shared), borrow inference, pairing/motion, drop specialization, reuse, local non-atomic RC, `-m` output | RC ops per allocation reduced ≥ 80% vs naive on the benchmark suite; within 25% of `gc` throughput on the suite median | XL |
| M6 | Cycles and weak references | Cycle-capable type analysis, trial-deletion collector, `-cycles` modes, `weak`, `unique`, finalizers and `AddCleanup`, `//zgo:acyclic` | `container/list`, `context` and a cycle torture suite run leak-free in `collect`; `detect` reports all seeded cycles | L |
| M7 | Standard library tier 1 | Overlays for `runtime`, `reflect` subset, `sync`, `os`, `time`, `syscall`; `purego` build; `testing` | Tier 1 packages pass their `go test` suites (with reviewed expected failures); `zgo test` works | XL |
| M8 | C interop | cgo via `go tool cgo` + `zig cc`, callbacks, `Pinner`, `cgo.Handle`, `c-archive`/`c-shared` | sqlite3 via a cgo binding works; a C program calls an exported zgo function | M |
| M9 | Networking and tier 2 | `net`, `net/http`, `crypto/tls` (pure Go), `os/exec`, templates, `regexp`, `compress` | An unmodified `net/http` server and client pass their tests; HTTP benchmark p99 measured against `gc` | L |
| M10 | Hardening and 0.1 | Concurrent cycle collector, async preemption, biased RC (if justified), differential fuzzing campaign, docs, performance work | ≥ 90% of `$GOROOT/test` run cases; 0 known RC bugs; published benchmark report; tagged 0.1 | XL |

Dependencies: M2 → M3 → M4; M5 can start after M3 on sequential code and
must include concurrency facts before M4 ends; M6 needs M4 (concurrency
safety) and benefits from M5 (fewer candidates); M7 needs M3–M6; M8 needs
M4; M9 needs M7 and M8's syscall plumbing.

### 14.1 Milestones, phases and issues

M0 to M10 above define what the project must be able to show. The work itself
is split into numbered tasks ([§17](#17-task-index)), grouped into phases.
Each phase is a GitHub milestone, and each task is an issue with the same
number.

| Phase | Covers | Exit criterion | Issues |
|---|---|---|---|
| 0. Foundations | M0 | `mise run ci` is green on Linux and macOS, an object file made through LLVM links and runs, and the ARC cost spike has a written go/no-go. | [milestone](https://github.com/pyrlyn/zgo/milestone/1) |
| 1. Frontend and GSIR | M0 | Every package in the `net/http` import graph is encoded, decoded and verified without errors, and the MIR verifier and printer work. | [milestone](https://github.com/pyrlyn/zgo/milestone/2) |
| 2. Core code generation | M1, and the sequential parts of M2 and M3 | The phase's run-pass programs match the output and exit code of the stock Go toolchain at `-O0` and `-O2`. | [milestone](https://github.com/pyrlyn/zgo/milestone/3) |
| 3. ARC memory model | ARC parts of M2, M5 and M6 | The whole run-pass suite is leak-free except for tests marked as cyclic, with no use-after-free under `-rcdebug`. | [milestone](https://github.com/pyrlyn/zgo/milestone/4) |
| 4. Concurrency and runtime | M4, and panics and maps from M2 and M3 | Concurrent run-pass programs pass 1,000 consecutive stress runs with `GOMAXPROCS` of 1, 2 and the core count. | [milestone](https://github.com/pyrlyn/zgo/milestone/5) |
| 5. Standard library | M7 and M9 | An HTTP server and client using `encoding/json` run correctly, and the support table in `docs/stdlib.md` is generated from real test results. | [milestone](https://github.com/pyrlyn/zgo/milestone/6) |
| 6. Toolchain and C interop | M8, the driver and `zgo test` | `zgo build`, `zgo run` and `zgo test` work on a multi-module project that contains a cgo package. | [milestone](https://github.com/pyrlyn/zgo/milestone/7) |
| 7. Hardening and release | M10 | The Go conformance suite has no unexplained failure, benchmarks are published, and release artifacts install on a clean machine. | [milestone](https://github.com/pyrlyn/zgo/milestone/8) |

---

## 15. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| **RC overhead** on pointer-heavy code exceeds targets | Slower than `gc`, adoption suffers | Optimizer before broad stdlib work (M5 before M7); measure RC ops per allocation from M2 on; biased RC and reuse as reserves; document workload profile honestly. |
| **Interior pointers** make retain/release expensive | Page-map lookups on hot paths | `base`/`maybe-interior` lattice; size-class pages make lookup a few instructions; measure lookup rate. |
| **Cycles in stdlib and dependencies** are common, and they leak by default | Memory growth in long-running programs; collector cost in `collect` mode | Scoped tracking via type graph; `detect` mode with allocation sites; upstream-compatible fixes only where cheap. |
| **Race-induced use-after-free** in racy programs | Memory corruption, hard bugs | Epoch quarantine (§6.7) for all shared frees; `-rcdebug` race reports; never ship a mode without quarantine for shared objects. |
| **Fixed stacks** break deeply recursive programs or bloat memory with many goroutines | Crashes or high commit | Configurable reservations, clear overflow message; investigate segmented stacks only if data demands it. |
| **Frontend dependency on `go/types` and `x/tools/go/ssa`** (Go toolchain needed to build zgo-front; SSA package API changes). The `go/ssa` documentation says it is not intended for machine code generation | Build complexity; upgrade friction | Pin versions; GSIR isolates the backend; `go/ssa` is audited against the Go specification ([T09](docs/go-ssa-audit.md)), again with every update; a Zig frontend remains possible later. |
| **Standard library assumes the `gc` runtime** (linkname, assembly, GC hooks) | Large overlay surface | TinyGo's experience as a map; overlays kept minimal and tested against each Go release; pin one Go version at a time. |
| **Zig is pre-1.0** (language and std changes) | Churn on upgrades | Pin Zig; upgrade in dedicated PRs; keep Zig-version-sensitive code (build system, std I/O) behind thin modules. |
| **LLVM C API gaps and version churn** | Missing features (e.g. some debug-info or EH APIs) | Pin one LLVM major; small C++ shim compiled with `zig c++` for missing APIs. |
| **Reflection-heavy libraries** (ORMs, DI frameworks) need `MakeFunc`/`StructOf` | Some ecosystems unusable | Clear compile-time diagnostics; `-reflect=full`; revisit after 0.1 with a runtime thunk generator. |
| **Scope**: a full Go implementation is very large | Long road to usefulness | Milestones each produce something runnable; tier the stdlib; publish expected-failure lists. |
| **Unwinding + ARC cleanups** inflate code size | Bigger binaries, slower compile | Open-coded defers, merged landing pads, `nounwind` inference for calls proven not to panic. |

---

## 16. Open questions

For the project owner to decide; defaults in parentheses are what this plan
assumes until decided.

1. **License**: decided by the owner, Apache License 2.0.
2. **Pinned versions** (Go 1.27.1, Zig 0.17.1, LLVM 22.1.8 and
   `golang.org/x/tools` v0.54.0). Zig 0.17 itself uses LLVM 22. `go/ssa` at
   this version builds a Go 1.27 program with generic methods,
   range-over-func and recover.
3. **Default cycle mode**: decided by the owner, `off`.
4. **Frontend long term:** keep zgo-front in Go permanently, or plan a Zig
   frontend after 0.1 (keep Go; revisit after 0.1).
5. **Windows** in 1.0 or after (after).
6. **Target priority** between macOS arm64 and Linux x86_64 for the first
   runnable milestone (macOS arm64 first, Linux in CI from M1).
7. **zgo-specific directives** (`//zgo:weak`, `//zgo:acyclic`,
   `//zgo:extern`): accept language extensions, or keep zgo strictly
   source-compatible with `gc` (accept, as comment directives that `gc`
   ignores).
8. **Object header size:** the 16 bytes of §6.1, or 8 bytes with a 32-bit
   count and a 32-bit type number, as
   [the T04 spike](docs/spikes/arc-cost.md) proposes (16 bytes; decide
   before T19).

---

## 17. Task index

The task number is the GitHub issue number. A box is checked in the PR that
closes the issue. Dependencies decide the order of work, not the phase or the
number: take the lowest-numbered open task whose dependencies are all closed.

**Phase 0: Foundations**

- [x] [T01](#t01-scaffold-the-build-cli-and-ci) Scaffold the build, CLI and CI ([#1](https://github.com/pyrlyn/zgo/issues/1)). Depends on: none
- [x] [T02](#t02-bind-the-llvm-c-api-and-emit-a-native-object) Bind the LLVM C API and emit a native object ([#2](https://github.com/pyrlyn/zgo/issues/2)). Depends on: T01
- [x] [T03](#t03-differential-run-pass-test-harness) Differential run-pass test harness ([#3](https://github.com/pyrlyn/zgo/issues/3)). Depends on: T01
- [x] [T04](#t04-spike-measure-the-cost-of-arc-on-go-shaped-workloads) Spike: measure the cost of ARC on Go-shaped workloads ([#4](https://github.com/pyrlyn/zgo/issues/4)). Depends on: T01

**Phase 1: Frontend and GSIR**

- [x] [T05](#t05-frontend-driver-load-parse-and-type-check-go-packages) Frontend driver: load, parse and type-check Go packages ([#5](https://github.com/pyrlyn/zgo/issues/5)). Depends on: T01
- [x] [T06](#t06-specify-gsir-version-1) Specify GSIR version 1 ([#6](https://github.com/pyrlyn/zgo/issues/6)). Depends on: T05
- [x] [T07](#t07-encode-gossa-into-gsir) Encode go/ssa into GSIR ([#7](https://github.com/pyrlyn/zgo/issues/7)). Depends on: T06
- [x] [T08](#t08-decode-verify-and-print-gsir-in-zig) Decode, verify and print GSIR in Zig ([#8](https://github.com/pyrlyn/zgo/issues/8)). Depends on: T06
- [x] [T09](#t09-audit-gossa-against-the-go-specification) Audit go/ssa against the Go specification ([#9](https://github.com/pyrlyn/zgo/issues/9)). Depends on: T07
- [x] [T10](#t10-type-layouts-pointer-maps-and-type-descriptors) Type layouts, pointer maps and type descriptors ([#10](https://github.com/pyrlyn/zgo/issues/10)). Depends on: T08
- [x] [T58](#t58-mir-data-structures-verifier-and-printer) MIR: data structures, verifier and printer ([#58](https://github.com/pyrlyn/zgo/issues/58)). Depends on: T08

**Phase 2: Core code generation**

- [x] [T11](#t11-lower-scalars-control-flow-and-calls) Lower scalars, control flow and calls ([#11](https://github.com/pyrlyn/zgo/issues/11)). Depends on: T02, T09, T10, T58
- [x] [T12](#t12-implicit-checks-and-runtime-panics) Implicit checks and runtime panics ([#12](https://github.com/pyrlyn/zgo/issues/12)). Depends on: T11
- [x] [T13](#t13-arrays-structs-strings-and-slices) Arrays, structs, strings and slices ([#13](https://github.com/pyrlyn/zgo/issues/13)). Depends on: T11, T12
- [x] [T14](#t14-program-entry-package-initialization-and-the-minimal-runtime) Program entry, package initialization and the minimal runtime ([#14](https://github.com/pyrlyn/zgo/issues/14)). Depends on: T11
- [x] [T15](#t15-closures-function-values-and-method-values) Closures, function values and method values ([#15](https://github.com/pyrlyn/zgo/issues/15)). Depends on: T13, T14
- [x] [T16](#t16-interfaces-type-assertions-and-dynamic-dispatch) Interfaces, type assertions and dynamic dispatch ([#16](https://github.com/pyrlyn/zgo/issues/16)). Depends on: T10, T15
- [x] [T17](#t17-defer-on-normal-return) Defer on normal return ([#17](https://github.com/pyrlyn/zgo/issues/17)). Depends on: T15
- [x] [T18](#t18-debug-information-and-symbolized-stack-traces) Debug information and symbolized stack traces ([#18](https://github.com/pyrlyn/zgo/issues/18)). Depends on: T11, T14

**Phase 3: ARC memory model**

- [x] [T19](#t19-heap-allocator-with-interior-pointer-lookup) Heap allocator with interior-pointer lookup ([#19](https://github.com/pyrlyn/zgo/issues/19)). Depends on: T04, T14
- [x] [T20](#t20-retain-release-and-typed-destruction) Retain, release and typed destruction ([#20](https://github.com/pyrlyn/zgo/issues/20)). Depends on: T10, T19
- [x] [T21](#t21-ownership-pass-insert-retains-and-releases-in-mir) Ownership pass: insert retains and releases in MIR ([#21](https://github.com/pyrlyn/zgo/issues/21)). Depends on: T20, T58
- [x] [T22](#t22-counted-memory-operations-for-aggregates-and-globals) Counted memory operations for aggregates and globals ([#22](https://github.com/pyrlyn/zgo/issues/22)). Depends on: T21
- [x] [T23](#t23-rc-debug-mode-leaks-double-frees-and-use-after-free) RC debug mode: leaks, double frees and use-after-free ([#23](https://github.com/pyrlyn/zgo/issues/23)). Depends on: T20
- [x] [T24](#t24-remove-redundant-reference-count-operations) Remove redundant reference-count operations ([#24](https://github.com/pyrlyn/zgo/issues/24)). Depends on: T21, T22, T23
- [x] [T25](#t25-escape-analysis-and-stack-promotion) Escape analysis and stack promotion ([#25](https://github.com/pyrlyn/zgo/issues/25)). Depends on: T21
- [ ] [T26](#t26-non-atomic-counting-for-unshared-objects) Non-atomic counting for unshared objects ([#26](https://github.com/pyrlyn/zgo/issues/26)). Depends on: T24, T25, T60
- [ ] [T27](#t27-weak-pointers-cleanups-and-finalizers) Weak pointers, cleanups and finalizers ([#27](https://github.com/pyrlyn/zgo/issues/27)). Depends on: T20
- [ ] [T28](#t28-detect-and-report-reference-cycles) Detect and report reference cycles ([#28](https://github.com/pyrlyn/zgo/issues/28)). Depends on: T23, T59
- [ ] [T29](#t29-opt-in-cycle-collector) Opt-in cycle collector ([#29](https://github.com/pyrlyn/zgo/issues/29)). Depends on: T28, T60
- [ ] [T59](#t59-whole-program-analysis-reachability-and-cycle-capable-types) Whole-program analysis: reachability and cycle-capable types ([#59](https://github.com/pyrlyn/zgo/issues/59)). Depends on: T16, T58

**Phase 4: Concurrency and runtime**

- [x] [T30](#t30-goroutine-stacks-and-context-switching) Goroutine stacks and context switching ([#30](https://github.com/pyrlyn/zgo/issues/30)). Depends on: T14
- [x] [T31](#t31-multi-threaded-goroutine-scheduler) Multi-threaded goroutine scheduler ([#31](https://github.com/pyrlyn/zgo/issues/31)). Depends on: T30
- [x] [T32](#t32-channels) Channels ([#32](https://github.com/pyrlyn/zgo/issues/32)). Depends on: T22, T31
- [x] [T33](#t33-select) Select ([#33](https://github.com/pyrlyn/zgo/issues/33)). Depends on: T32
- [x] [T34](#t34-panic-recover-and-goexit-with-correct-releases) Panic, recover and Goexit with correct releases ([#34](https://github.com/pyrlyn/zgo/issues/34)). Depends on: T17, T21
- [x] [T35](#t35-maps) Maps ([#35](https://github.com/pyrlyn/zgo/issues/35)). Depends on: T16, T22
- [x] [T36](#t36-timers-and-network-polling) Timers and network polling ([#36](https://github.com/pyrlyn/zgo/issues/36)). Depends on: T31
- [ ] [T37](#t37-synchronization-primitives-and-counted-atomics) Synchronization primitives and counted atomics ([#37](https://github.com/pyrlyn/zgo/issues/37)). Depends on: T60
- [x] [T38](#t38-blocking-system-calls-and-signals) Blocking system calls and signals ([#38](https://github.com/pyrlyn/zgo/issues/38)). Depends on: T31, T34
- [ ] [T60](#t60-epoch-quarantine-for-shared-objects) Epoch quarantine for shared objects ([#60](https://github.com/pyrlyn/zgo/issues/60)). Depends on: T20, T31

**Phase 5: Standard library**

- [x] [T39](#t39-standard-library-overlay-and-low-level-packages) Standard library overlay and low-level packages ([#39](https://github.com/pyrlyn/zgo/issues/39)). Depends on: T07, T18, T22
- [ ] [T40](#t40-operating-system-packages-syscall-os-io-and-time) Operating system packages: syscall, os, io and time ([#40](https://github.com/pyrlyn/zgo/issues/40)). Depends on: T36, T37, T38, T39
- [ ] [T41](#t41-reflection-core-and-fmt) Reflection core and fmt ([#41](https://github.com/pyrlyn/zgo/issues/41)). Depends on: T16, T35, T40, T59
- [ ] [T42](#t42-reflective-calls-methods-and-documented-limits) Reflective calls, methods and documented limits ([#42](https://github.com/pyrlyn/zgo/issues/42)). Depends on: T41
- [ ] [T43](#t43-networking-crypto-and-http) Networking, crypto and HTTP ([#43](https://github.com/pyrlyn/zgo/issues/43)). Depends on: T28, T42, T49
- [ ] [T44](#t44-encoding-packages-and-a-standard-library-test-sweep) Encoding packages and a standard library test sweep ([#44](https://github.com/pyrlyn/zgo/issues/44)). Depends on: T42, T49
- [ ] [T45](#t45-public-runtime-and-debug-apis-without-a-collector) Public runtime and debug APIs without a collector ([#45](https://github.com/pyrlyn/zgo/issues/45)). Depends on: T18, T31, T44
- [ ] [T61](#t61-iterpull-unique-and-zgo-directives) iter.Pull, unique and zgo directives ([#61](https://github.com/pyrlyn/zgo/issues/61)). Depends on: T27, T30, T39

**Phase 6: Toolchain and C interop**

- [ ] [T46](#t46-build-driver-and-linking) Build driver and linking ([#46](https://github.com/pyrlyn/zgo/issues/46)). Depends on: T14, T18, T41
- [ ] [T47](#t47-calling-c-through-cgo) Calling C through cgo ([#47](https://github.com/pyrlyn/zgo/issues/47)). Depends on: T34, T38, T46
- [ ] [T48](#t48-calling-go-from-c-and-c-archive-output) Calling Go from C and C-archive output ([#48](https://github.com/pyrlyn/zgo/issues/48)). Depends on: T47
- [ ] [T49](#t49-implement-zgo-test) Implement zgo test ([#49](https://github.com/pyrlyn/zgo/issues/49)). Depends on: T41, T46
- [ ] [T50](#t50-compilation-cache) Compilation cache ([#50](https://github.com/pyrlyn/zgo/issues/50)). Depends on: T25, T46

**Phase 7: Hardening and release**

- [ ] [T51](#t51-run-the-go-conformance-suite) Run the Go conformance suite ([#51](https://github.com/pyrlyn/zgo/issues/51)). Depends on: T33, T34, T35, T37, T46
- [ ] [T52](#t52-differential-fuzzing-of-the-compiler) Differential fuzzing of the compiler ([#52](https://github.com/pyrlyn/zgo/issues/52)). Depends on: T23, T34
- [ ] [T53](#t53-concurrency-and-memory-stress-testing) Concurrency and memory stress testing ([#53](https://github.com/pyrlyn/zgo/issues/53)). Depends on: T29, T33, T37
- [ ] [T54](#t54-optimize-generated-code-and-link-the-runtime-as-bitcode) Optimize generated code and link the runtime as bitcode ([#54](https://github.com/pyrlyn/zgo/issues/54)). Depends on: T24, T25, T26
- [ ] [T55](#t55-benchmark-against-stock-go-and-tinygo) Benchmark against stock Go and TinyGo ([#55](https://github.com/pyrlyn/zgo/issues/55)). Depends on: T43, T54
- [ ] [T56](#t56-user-documentation-and-a-migration-checker) User documentation and a migration checker ([#56](https://github.com/pyrlyn/zgo/issues/56)). Depends on: T27, T28, T45, T46
- [ ] [T57](#t57-first-release) First release ([#57](https://github.com/pyrlyn/zgo/issues/57)). Depends on: T43, T44, T48, T49, T50, T51, T52, T53, T55, T56, T61

---

## 18. Task details

### Phase 0: Foundations

A building, tested skeleton, and early evidence that the central memory-model bet is affordable.

#### T01: Scaffold the build, CLI and CI

[Issue #1](https://github.com/pyrlyn/zgo/issues/1) · Areas: infra · Depends on: none

Everything else needs one reproducible way to build and test.

**Work**

- `mise.toml` pinning Zig, Go and LLVM to the versions in §16; `build.zig` and `build.zig.zon`.
- A `zgo` executable with `version` and `help`, and the directory layout from §12.2.
- `mise run build`, `test`, `fmt` and `ci`; a GitHub Actions workflow on Linux x86_64 and macOS arm64 that calls `mise run ci`.

**Acceptance criteria**

- A fresh clone builds with `mise install && mise run build`.
- `zgo version` prints the zgo, Zig, LLVM and Go versions.
- CI fails on unformatted Zig or Go code and on a failing test.

#### T02: Bind the LLVM C API and emit a native object

[Issue #2](https://github.com/pyrlyn/zgo/issues/2) · Areas: codegen, infra · Depends on: T01

Proves the Zig-to-LLVM path before any Go semantics depend on it. Zig 0.17 removed `@cImport`, so bindings cannot be generated inline.

**Work**

- Declare the needed subset of the LLVM 22 C API as `extern fn` in `src/codegen/llvm/c.zig`, with a typed wrapper beside it.
- Context, module, builder, target machine, pass pipeline, verifier, and object, bitcode and textual IR output.
- Find LLVM through `llvm-config`, with a `-Dllvm-config=` override, and reject other major versions.

**Acceptance criteria**

- A unit test builds a module that returns 42, links it, runs it and checks the exit code on both hosts.
- Invalid IR yields a Zig error carrying LLVM's message, not an abort.
- LLVM handles are released; the test passes under Zig's checking allocator.

#### T03: Differential run-pass test harness

[Issue #3](https://github.com/pyrlyn/zgo/issues/3) · Areas: testing, infra · Depends on: T01

The stock Go toolchain is the oracle for nearly every task, so the comparison has to be cheap to use.

**Work**

- `test/run/*.go` and directories, each built with both `go` and `zgo`, comparing stdout, exit code and, where marked, stderr.
- Directives in leading comments: expected exit code, optimization levels, `unsupported: <reason>`, `cyclic`, `differs: <reason>`.
- Parallel execution, per-test timeout, name filter, and a summary with the failing command line.

**Acceptance criteria**

- A wrong output, wrong exit code, hang and crash are each reported as distinct failures, covered by harness self-tests.
- A test marked `unsupported` fails if it starts passing, so markers cannot go stale.
- `mise run test -- <filter>` runs a single program.

#### T04: Spike: measure the cost of ARC on Go-shaped workloads

[Issue #4](https://github.com/pyrlyn/zgo/issues/4) · Areas: arc, perf · Depends on: T01

Interior pointers plus shared goroutine memory make Go a hard case for reference counting. The cost must be known before the compiler is built around it.

**Work**

- Hand-write in Zig: the page-map lookup from an interior pointer (§6.3), the 16-byte header, atomic and non-atomic retain/release, and drop driven by a pointer bitmap.
- Workloads: binary trees, linked-list traversal, slice-of-pointers sort, map-heavy code, and one object shared by all cores.
- Compare with equivalent Go programs on the stock runtime. Also compare the page map with one reserved address range and size-aligned slabs.

**Acceptance criteria**

- `docs/spikes/arc-cost.md` holds the method, raw numbers, hardware and a go/no-go recommendation.
- The document confirms the object layout and lookup of §6.1 and §6.3 for T19, or proposes a change with data.
- If contended atomic counts dominate, the document says which mitigation in §6 has to move earlier.

### Phase 1: Frontend and GSIR

Official Go packages parse and type-check the program; the result reaches Zig as a versioned, verified IR.

#### T05: Frontend driver: load, parse and type-check Go packages

[Issue #5](https://github.com/pyrlyn/zgo/issues/5) · Areas: frontend · Depends on: T01

Reusing the official packages gives exact language semantics, including generics, without writing a second type checker.

**Work**

- `frontend/`, a small Go module building `zgo-front`, using `golang.org/x/tools/go/packages`, `go/types` and `go/ssa` (pinned, v0.54.0 or later).
- Load patterns, modules, build tags, `GOOS`/`GOARCH`, test variants and file overlays.
- Report diagnostics as `file:line:col: message`. Reject a Go toolchain outside the pinned minor version.

**Acceptance criteria**

- Syntax and type errors match `go vet`'s or `go build`'s position for a set of at least 20 broken programs.
- A module with dependencies, a `replace` directive and build-tagged files loads correctly.
- Cross-loading for another `GOOS`/`GOARCH` uses that target's type sizes.

#### T06: Specify GSIR version 1

[Issue #6](https://github.com/pyrlyn/zgo/issues/6) · Areas: ir, docs · Depends on: T05

GSIR is the contract between the Go frontend and the Zig backend. It must be written down before two programs implement it.

**Work**

- `docs/gsir.md`: container, version, string and type tables, globals, functions, blocks, instructions, positions and method sets.
- State evaluation order and trapping behaviour of every instruction. Ownership is expressed later, in MIR (§4.2).
- Binary encoding for speed plus a deterministic text form for tests and bug reports.

**Acceptance criteria**

- Every `go/ssa` instruction, builtin and constant kind maps to GSIR or is listed as rejected with a reason.
- The spec says how a reader treats unknown versions and malformed input.
- At least five worked examples show Go source next to GSIR text.

#### T07: Encode go/ssa into GSIR

[Issue #7](https://github.com/pyrlyn/zgo/issues/7) · Areas: frontend, ir · Depends on: T06

Turns the type-checked program into backend input.

**Work**

- Walk functions from `ssa.InstantiateGenerics` builds: instantiated generics, closures, wrappers, bound methods, package initializers.
- Record linkname, `noescape`, `uintptrescapes`, embed data and bodyless (assembly or runtime) functions.
- Write one GSIR file per package, deterministically.

**Acceptance criteria**

- Encoding the same input twice produces identical bytes.
- Generic methods (Go 1.27) and range-over-func programs encode, with golden text tests.
- The full `net/http` graph encodes for linux/amd64 and darwin/arm64.

#### T08: Decode, verify and print GSIR in Zig

[Issue #8](https://github.com/pyrlyn/zgo/issues/8) · Areas: ir · Depends on: T06

A verifier at the boundary keeps frontend bugs from surfacing as miscompiles.

**Work**

- Bounds-checked decoder with arena-owned data structures; GSIR text printer.
- Verifier: dominance, operand types, phi edges, terminators, call signatures, references between tables.
- `zgo dump gsir <pkg>`.

**Acceptance criteria**

- Output of T07 decodes, verifies and prints text identical to the frontend's text form.
- Truncated and bit-flipped files return an error and never crash, checked by a fuzz test.
- Each verifier rule has a test that violates it.

#### T09: Audit go/ssa against the Go specification

[Issue #9](https://github.com/pyrlyn/zgo/issues/9) · Areas: frontend, ir, testing · Depends on: T07

The `go/ssa` documentation says the package is meant for analysis, not machine code generation. Known gaps need to be found deliberately.

**Work**

- Check evaluation order, named results with defer and recover, per-iteration loop variables, shifts, conversions, constant precision, floating-point fusion, zero-size values, nil checks that `go/ssa` leaves implicit, and range-over-func with defer.
- Where output differs from the `gc` compiler, decide per case: allowed by the spec, fix in the encoder, or fix upstream.

**Acceptance criteria**

- `docs/go-ssa-audit.md` lists every item checked, the result and the decision.
- Each real deviation has a run-pass test.
- If the audit shows `go/ssa` is unsuitable, the document compares forking it with lowering directly from `go/types` syntax trees, and work stops for an owner decision.

#### T10: Type layouts, pointer maps and type descriptors

[Issue #10](https://github.com/pyrlyn/zgo/issues/10) · Areas: ir, runtime · Depends on: T08

Codegen, ARC drops, maps, interfaces and reflection all read the same type metadata.

**Work**

- Compute size, alignment, field offsets and pointer bitmap exactly as the `gc` compiler does.
- Emit the descriptor of §6.1: size, pointer map, drop function, cycle-capable flag, equality, hash, method tables and optional reflection metadata.
- Share one definition of the layout between compiler and runtime, and document it in `docs/arc.md`.

**Acceptance criteria**

- `unsafe.Sizeof`, `Alignof` and `Offsetof` match stock Go for a generated set of at least 1,000 types per target.
- Identical types in different packages share one descriptor after linking.
- Pointer maps are checked against an independent walk of the same generated types.

#### T58: MIR: data structures, verifier and printer

[Issue #58](https://github.com/pyrlyn/zgo/issues/58) · Areas: ir · Depends on: T08

MIR is where Go semantics become explicit and where ARC works. Lowering and every later pass need it.

**Work**

- The SSA form of §4.2: machine-level types, reference kinds (`owned`, `borrowed`, `unmanaged`) and unwind edges.
- Builder, text printer and parser, dominators, loops and liveness.
- A verifier that runs after every pass in debug builds, a FileCheck-style matcher for golden tests, and `zgo dump mir`.

**Acceptance criteria**

- Text output parses back to an identical module.
- Each verifier rule has a test that violates it.
- `docs/mir.md` describes every operation and which references it consumes, borrows and produces.

### Phase 2: Core code generation

Single-goroutine Go programs compile and run. Memory is allocated and never freed.

#### T11: Lower scalars, control flow and calls

[Issue #11](https://github.com/pyrlyn/zgo/issues/11) · Areas: codegen · Depends on: T02, T09, T10, T58

The first Go programs that produce machine code.

**Work**

- GSIR to MIR to LLVM IR for integers, floats, complex numbers, booleans, constants, conversions, phis, branches, direct calls and multiple results.
- The internal calling convention of §5 (`fastcc`), documented in `docs/abi.md`.
- Go semantics, not LLVM's: wrapping arithmetic without `nsw`, defined oversized shifts, no unintended undefined behaviour.

**Acceptance criteria**

- Run-pass programs cover every integer width and operator, including edge values, and match Go.
- LLVM's verifier passes on every module in tests.
- Every GSIR or MIR instruction that is not lowered yet gives an error naming it, checked by a unit test.

#### T12: Implicit checks and runtime panics

[Issue #12](https://github.com/pyrlyn/zgo/issues/12) · Areas: codegen, runtime · Depends on: T11

Go defines these failures; LLVM treats many of them as undefined behaviour.

**Work**

- Bounds, slice-range, nil dereference, integer division, negative shift, slice-to-array conversion and failed assertion.
- Explicit compare-and-branch to cold noreturn calls; remove checks proved redundant.
- Until T34, a panic prints Go's message and exits with status 2.

**Acceptance criteria**

- Each failure prints the same message text as stock Go and exits with status 2.
- A nil pointer plus a large field offset still panics rather than reading memory.
- `-O2` never removes a failing check, verified by tests at both levels.

#### T13: Arrays, structs, strings and slices

[Issue #13](https://github.com/pyrlyn/zgo/issues/13) · Areas: codegen · Depends on: T11, T12

The basic data structures of every Go program.

**Work**

- Addressing, copies, comparison, `len`, `cap`, `append`, `copy`, `clear`, `min`, `max`, two- and three-index slices.
- String concatenation, comparison, range over runes, and conversions with `[]byte` and `[]rune`.
- Slicing to zero capacity must not create a pointer past the end of an object, because it would retain the neighbouring one.

**Acceptance criteria**

- Run-pass tests match Go, including capacity growth of `append`.
- Invalid UTF-8, overlapping `copy` and zero-size elements are covered.
- A test asserts that no slice operation yields a one-past-the-end pointer.

#### T14: Program entry, package initialization and the minimal runtime

[Issue #14](https://github.com/pyrlyn/zgo/issues/14) · Areas: runtime, codegen · Depends on: T11

Links a complete executable with no Go runtime in it.

**Work**

- `runtime/`, a Zig static library `libzgort.a`: entry point, arguments, `print`/`println`, fatal errors, and an allocator that never frees.
- Package-level variables and `init` functions in Go's order; the linker is invoked through `zig cc` or the system linker.
- Keep constant package data in static memory where the initializer allows it.

**Acceptance criteria**

- `zgo build` then running a hello-world using `println` works on both hosts.
- Initialization order matches Go across packages, files and dependent variables.
- The binary contains no symbol from the stock Go runtime.

#### T15: Closures, function values and method values

[Issue #15](https://github.com/pyrlyn/zgo/issues/15) · Areas: codegen · Depends on: T13, T14

Needed by defer, goroutines, iterators and most of the standard library.

**Work**

- Function values as a pointer to a closure object, laid out as in §9.9.
- Captured variables, bound methods, method expressions, promoted-method wrappers and range-over-func bodies.

**Acceptance criteria**

- Per-iteration loop variables captured by closures behave as in Go 1.22 and later.
- Calling a nil function value panics.
- Range-over-func with early exit, nested loops and labelled breaks matches Go.

#### T16: Interfaces, type assertions and dynamic dispatch

[Issue #16](https://github.com/pyrlyn/zgo/issues/16) · Areas: codegen, runtime · Depends on: T10, T15

The basis for `error`, `fmt` and reflection.

**Work**

- `{itab, data}` and `{type, data}` layouts; itabs generated at compile time, plus a run-time cache for the rest.
- Conversions, assertions, type switches, equality and hashing, including panics for uncomparable dynamic types.

**Acceptance criteria**

- Dispatch, embedding and interface-to-interface conversion tests match Go.
- Comparing interfaces that hold uncomparable values panics with Go's message.
- Storing a pointer-shaped value in an interface does not allocate.

#### T17: Defer on normal return

[Issue #17](https://github.com/pyrlyn/zgo/issues/17) · Areas: codegen, runtime · Depends on: T15

Defer needs its own frame data before panics are added on top.

**Work**

- Open-coded defers where the number is bounded; otherwise records on the goroutine's defer chain, on the heap inside loops (§9.5).
- Evaluation of arguments at the defer statement, last-in-first-out execution, and writes to named results.

**Acceptance criteria**

- Defers in loops, conditionals and closures match Go.
- A function whose defers are all unconditional does not allocate for them.
- `docs/abi.md` describes the record layout that T34 will use.

#### T18: Debug information and symbolized stack traces

[Issue #18](https://github.com/pyrlyn/zgo/issues/18) · Areas: codegen, tooling · Depends on: T11, T14

Runtime and ARC bugs are impractical to debug without them.

**Work**

- DWARF line tables, functions, inlined frames, then variables and types.
- Function and line tables in the binary for `runtime.Callers` and panic traces.

**Acceptance criteria**

- LLDB and GDB stop on a Go source line and show the correct backtrace.
- An uncaught panic prints function, file and line for each Go frame, through inlined calls.
- Line information survives `-O2`.

### Phase 3: ARC memory model

Replace the leaking allocator with automatic reference counting, then make it cheap.

#### T19: Heap allocator with interior-pointer lookup

[Issue #19](https://github.com/pyrlyn/zgo/issues/19) · Areas: arc, runtime · Depends on: T04, T14

Go pointers may point inside an object, so a count has to be reachable from any address within it.

**Work**

- Size-class pages and a two-level page map, as in §6.3, unless T04 led to a different scheme.
- Pointers to stacks, static data and C memory resolve to "not heap" and are not counted. Large objects get their own spans.
- Per-P caches, cross-thread free lists, and memory returned to the system after idle time.

**Acceptance criteria**

- A property test maps every interior address of random objects back to the right slot, including the first and last byte.
- Multi-threaded allocate/free stress passes under ThreadSanitizer.
- Benchmarks are recorded against the T04 spike and the stock Go allocator.

#### T20: Retain, release and typed destruction

[Issue #20](https://github.com/pyrlyn/zgo/issues/20) · Areas: arc, runtime · Depends on: T10, T19

The run-time half of ARC.

**Work**

- Atomic counts: relaxed retain, release-ordered decrement, acquire fence before destruction. Immortal objects are never counted.
- Drop functions driven by the type descriptor and array length, using a worklist rather than recursion.
- The bounded release queue of §6.6, with a configurable budget.

**Acceptance criteria**

- Dropping a linked list of 10 million nodes does not overflow the stack.
- Types containing slices, strings, interfaces and closures release exactly the references they own, checked by counters.
- Concurrent retain/release stress passes under ThreadSanitizer.

#### T21: Ownership pass: insert retains and releases in MIR

[Issue #21](https://github.com/pyrlyn/zgo/issues/21) · Areas: arc, ir · Depends on: T20, T58

The compiler half of ARC and the most correctness-critical pass in the project.

**Work**

- Implement §6.4: borrowed parameters, owned results, promotion of borrowed loads, `ref_store`, and releases after the last use on every path.
- Handle phis, critical edges, multiple results, implicit panic exits and the `unsafe.Pointer`/`uintptr` keep-alive rule.
- An ownership verifier proving that each owned value is consumed exactly once on every path.

**Acceptance criteria**

- The verifier runs on every function in debug builds and in CI and rejects seeded ownership bugs.
- Programs that use pointers, strings and closures without bulk operations end with a live-object count of zero.
- Golden MIR tests cover branches, loops, early returns and each aggregate kind.

#### T22: Counted memory operations for aggregates and globals

[Issue #22](https://github.com/pyrlyn/zgo/issues/22) · Areas: arc, runtime, codegen · Depends on: T21

Bulk operations bypass single-pointer stores, so each needs its own ownership rule.

**Work**

- Typed copy, move and clear; `append` growth that moves elements when the old backing array is unique; overlapping copies.
- Closure captures, interface boxes, global variables, channel and map element hooks.
- Swap and sort patterns that move ownership without touching counts.

**Acceptance criteria**

- Counters show one retain per copied reference and none for moves.
- Self-assignment (`x = x`, `copy(s, s[1:])`) never frees a live object.
- `append` to a uniquely owned slice performs no count updates on its elements.
- All phase 2 run-pass programs end with a live-object count of zero unless marked `cyclic`.

#### T23: RC debug mode: leaks, double frees and use-after-free

[Issue #23](https://github.com/pyrlyn/zgo/issues/23) · Areas: arc, testing · Depends on: T20

ARC bugs corrupt memory far from their cause.

**Work**

- `-rcdebug`: poison and quarantine freed objects, keep shadow counts, validate every retain and release, record allocation sites.
- A leak report at exit that separates objects kept alive by cycles from plain leaks.
- AddressSanitizer support for allocator slots.

**Acceptance criteria**

- Seeded double-free, use-after-free and leak programs are each reported with the allocation stack.
- The test harness runs every run-pass program under `-rcdebug` in CI.
- A clean program reports nothing, and the normal build carries no cost for this mode.

#### T24: Remove redundant reference-count operations

[Issue #24](https://github.com/pyrlyn/zgo/issues/24) · Areas: arc, perf, ir · Depends on: T21, T22, T23

Naive insertion is correct but slow.

**Work**

- Cancel retain/release pairs across code that cannot release the object; sink releases and hoist retains out of loops.
- Skip retain on load when the container is provably live and unmodified; infer owned parameters where they save work.
- Reuse storage of a uniquely owned object for a following allocation of the same size class.

**Acceptance criteria**

- The ownership verifier still passes after every transformation.
- A static and dynamic count of RC operations per benchmark is recorded before and after in `docs/perf/`.
- Read-only traversal of a slice of pointers executes no count updates in its loop.

#### T25: Escape analysis and stack promotion

[Issue #25](https://github.com/pyrlyn/zgo/issues/25) · Areas: arc, perf, ir · Depends on: T21

An object that stays in its frame needs no count and no heap.

**Work**

- Interprocedural escape summaries over the call graph, exported per package; conservative for dynamic calls and goroutine starts.
- Promote non-escaping `new`, composite literals, closures, small constant-size slices, interface boxes and variadic arrays.
- References held by stack objects are still released at the end of their lifetime.

**Acceptance criteria**

- `zgo build -m` prints the decision and reason for each allocation.
- Tests cover escapes through results, globals, closures, interfaces, channels and goroutines.
- No test regresses under `-rcdebug`, and heap-allocation counts against `go build -gcflags=-m` are recorded for the benchmark set.

#### T26: Non-atomic counting for unshared objects

[Issue #26](https://github.com/pyrlyn/zgo/issues/26) · Areas: arc, perf · Depends on: T24, T25, T60

Most objects never leave their goroutine, yet pay for atomic operations.

**Work**

- Analysis for values that cannot reach another goroutine (goroutine starts, channel sends, globals, unknown calls).
- The *local* header bit of §6.7, and publication when an object escapes in a way the analysis could not see, including everything reachable from it.
- Account for goroutines that migrate between threads.

**Acceptance criteria**

- A design note shows why publication is safe against a concurrent reader, with measurements of the gain.
- ThreadSanitizer and the stress suite pass with the optimization enabled.
- It can be disabled with a flag, and both modes run in CI.

#### T27: Weak pointers, cleanups and finalizers

[Issue #27](https://github.com/pyrlyn/zgo/issues/27) · Areas: arc, runtime · Depends on: T20

Go already ships the vocabulary for breaking cycles: `weak.Pointer` and `runtime.AddCleanup`.

**Work**

- `weak.Make` and `Pointer.Value` through the side table of §6.8, with a try-retain that is safe against a concurrent final release.
- `runtime.AddCleanup`, `runtime.SetFinalizer` (including resurrection) and `runtime.KeepAlive`; run callbacks on a dedicated goroutine once T31 exists.
- Document when callbacks run compared with stock Go.

**Acceptance criteria**

- Programs ported from the upstream `weak` tests pass, apart from listed cases that force a tracing collection.
- A stress test that races `Value` with the last release never returns a freed object.
- A parent/child tree using weak parent pointers is leak-free.

#### T28: Detect and report reference cycles

[Issue #28](https://github.com/pyrlyn/zgo/issues/28) · Areas: arc, tooling · Depends on: T23, T59

Cycles leak by default, so users need to be told where theirs are.

**Work**

- `-cycles=detect` finds unreachable strongly connected groups at exit and on `runtime.GC()`, without freeing them.
- Report one representative path per group with type names, field names and allocation sites.
- A machine-readable format, so tests can assert on it.

**Acceptance criteria**

- A doubly linked list, a closure capturing itself and a parent pointer each produce a readable path.
- `container/list` usage is recognized and reported once, not per element.
- Live cyclic structures are not reported.

#### T29: Opt-in cycle collector

[Issue #29](https://github.com/pyrlyn/zgo/issues/29) · Areas: arc, runtime · Depends on: T28, T60

Some unmodified Go code needs its cycles reclaimed. The owner decided that it is off by default, because the project promises no garbage collector.

**Work**

- `-cycles=collect`: the trial-deletion collector of §7.2, with a per-P candidate buffer. Types that cannot form cycles are never candidates.
- Run with workers stopped at safepoints, with a threshold and a time budget; `runtime.GC()` triggers a pass.
- Use `pyrlyn/zgc` as an algorithm reference. Its object contract assumes base pointers and one mutator, so it is not linked in as is.

**Acceptance criteria**

- All run-pass programs marked `cyclic` are leak-free in this mode.
- The default build (`-cycles=off`) contains no collector code, checked by a symbol test.
- Pause times and throughput are recorded, and random object-graph tests agree with a reference reachability model.

#### T59: Whole-program analysis: reachability and cycle-capable types

[Issue #59](https://github.com/pyrlyn/zgo/issues/59) · Areas: ir, arc, perf · Depends on: T16, T58

Itabs, reflection metadata and cycle detection all need to know which types and methods the program can use.

**Work**

- Reachability over functions, types and methods, with dead-code and metadata pruning (§3.3).
- The type graph of managed fields, treating interfaces and closures conservatively, and the cycle-capable flag (§7.2).
- Devirtualization of interface calls with a known target set.

**Acceptance criteria**

- The acyclic result is proven conservative by tests with recursive, interface and function-typed fields.
- Calls through `reflect` and `MethodByName` keep what they need, or fail with a clear message.
- Binary size and analysis time are recorded for hello-world and an HTTP server.

### Phase 4: Concurrency and runtime

Goroutines, channels, select, panics, maps, timers and synchronization.

#### T30: Goroutine stacks and context switching

[Issue #30](https://github.com/pyrlyn/zgo/issues/30) · Areas: runtime, concurrency · Depends on: T14

Goroutines need stacks that are cheap to create and safe to overflow.

**Work**

- Fixed virtual reservations with lazily committed pages (§9.1); stacks do not move, so pointers into them stay valid.
- Context switch in assembly for x86_64 and arm64; overflow detection; stack reuse; `-stack=` and `ZGOSTACK`.
- Solve the Linux limit on memory mappings per process: one guard page per goroutine reaches the default `vm.max_map_count` at tens of thousands of goroutines.

**Acceptance criteria**

- 100,000 parked goroutines work on both hosts with default system settings, or the lower limit and its reason are documented. Memory per goroutine is recorded.
- Unbounded recursion prints Go's stack overflow error and exits with status 2.
- Debuggers unwind through a context switch to the goroutine's start function.

#### T31: Multi-threaded goroutine scheduler

[Issue #31](https://github.com/pyrlyn/zgo/issues/31) · Areas: runtime, concurrency · Depends on: T30

Runs many goroutines on few threads.

**Work**

- Per-worker run queues, global queue, work stealing, parking and waking; `GOMAXPROCS`, `Gosched`, `LockOSThread`, `NumGoroutine`.
- Preemption through a flag polled at function entry and loop back-edges.
- Deadlock detection and exit when `main` returns.

**Acceptance criteria**

- A goroutine in a tight loop without calls does not starve others at `GOMAXPROCS=1`.
- When all goroutines are blocked the program prints Go's deadlock error and exits with status 2.
- Stress tests pass under ThreadSanitizer, and back-edge polling cost is measured.

#### T32: Channels

[Issue #32](https://github.com/pyrlyn/zgo/issues/32) · Areas: runtime, concurrency, arc · Depends on: T22, T31

Go's main communication primitive, and an ownership transfer point for ARC.

**Work**

- Buffered, unbuffered and nil channels; send, receive, close, range, `len` and `cap`; direct hand-off to a waiting goroutine.
- A sent value moves into the channel and out to the receiver. Closing or destroying a channel releases buffered values.

**Acceptance criteria**

- Semantics match Go, including each panic for closed and nil channels.
- Dropping a non-empty channel releases its elements exactly once.
- Multi-producer, multi-consumer stress passes under ThreadSanitizer and `-rcdebug`.

#### T33: Select

[Issue #33](https://github.com/pyrlyn/zgo/issues/33) · Areas: runtime, concurrency · Depends on: T32

Waits on several channels without losing or duplicating a value.

**Work**

- Blocking select, `default`, nil channels, single-case shortcuts, and uniformly random choice among ready cases.
- Lock channels in a fixed order and cancel the losing cases' wait entries.

**Acceptance criteria**

- Value ownership is correct for losing send cases, checked with counters.
- A statistical test shows no ready case is starved.
- Two goroutines selecting on the same channels in opposite order never deadlock under stress.

#### T34: Panic, recover and Goexit with correct releases

[Issue #34](https://github.com/pyrlyn/zgo/issues/34) · Areas: runtime, codegen, arc · Depends on: T17, T21

A recovered panic abandons frames that still own references.

**Work**

- Unwinding through `landingpad` cleanups that release owned values and run deferred calls, as in §9.5. An unrecovered panic still prints the full stack of the panicking goroutine.
- Nested panics, re-panic, `panic(nil)`, `runtime.Goexit` and recovery from runtime errors including nil dereference.
- Mark functions that cannot panic, to avoid landing pads.

**Acceptance criteria**

- A loop that panics and recovers one million times has constant memory use.
- `recover` returns nil unless called directly by a deferred function.
- Uncaught nested panics print the same chain as stock Go, and the cost of landing pads in size and time is recorded.

#### T35: Maps

[Issue #35](https://github.com/pyrlyn/zgo/issues/35) · Areas: runtime, arc · Depends on: T16, T22

Maps have subtle iteration rules and own both keys and values.

**Work**

- A Swiss-table map in Zig driven by type descriptors, with fast paths for integer and string keys.
- Go's iteration rules under insertion and deletion, random start, NaN keys, `clear`, and detection of concurrent writes.
- Entry points that `reflect` and `maps` need.

**Acceptance criteria**

- Random operation sequences agree with a stock Go map model, including iteration under mutation.
- Every key and value is released once on overwrite, delete, clear, growth and destruction.
- Lookup, insert and iteration benchmarks against stock Go are recorded.

#### T36: Timers and network polling

[Issue #36](https://github.com/pyrlyn/zgo/issues/36) · Areas: runtime, concurrency · Depends on: T31

Sleeping and socket waits must not occupy a thread.

**Work**

- Timers for `time.Sleep`, `Timer`, `Ticker` and `AfterFunc`, with Go 1.23 channel semantics.
- epoll on Linux and kqueue on macOS behind the hooks `internal/poll` expects, with deadlines.
- Release of timers that are stopped or unreferenced.

**Acceptance criteria**

- 10,000 sleeping goroutines use no extra threads.
- Reset and Stop races match the documented Go semantics.
- A TCP echo test on raw non-blocking sockets, with deadlines and concurrent close, passes under stress.

#### T37: Synchronization primitives and counted atomics

[Issue #37](https://github.com/pyrlyn/zgo/issues/37) · Areas: runtime, concurrency, arc · Depends on: T60

Atomic pointers are legal shared access, and a plain load followed by a retain can race with the final release.

**Work**

- Semaphores and hooks for `sync.Mutex`, `RWMutex`, `WaitGroup`, `Cond`, `Once`, `Pool` and `Map`; intrinsics for `sync/atomic`.
- Load-and-retain for `atomic.Pointer`, `atomic.Value` and `unsafe.Pointer` atomics, using the quarantine from T60.
- Memory ordering that follows the Go memory model (sequentially consistent atomics).

**Acceptance criteria**

- Programs ported from the upstream `sync` and `sync/atomic` tests pass, with every exclusion listed.
- A stress test that swaps an `atomic.Pointer` while other goroutines load it has no use-after-free.
- A litmus-test set for the Go memory model passes on arm64.

#### T38: Blocking system calls and signals

[Issue #38](https://github.com/pyrlyn/zgo/issues/38) · Areas: runtime, concurrency · Depends on: T31, T34

A blocked thread must not stop other goroutines.

**Work**

- Hand a worker's queue to another thread around blocking calls; a monitor thread for long calls.
- Signal handling on an alternate stack for `os/signal`; convert memory faults in Go code to panics and report the rest as fatal.

**Acceptance criteria**

- Blocked reads on `GOMAXPROCS` + 10 pipes do not stop other goroutines.
- Signal delivery to a registered handler and default termination behaviour match Go.
- A fault inside C code is reported as fatal and never turned into a Go panic.

#### T60: Epoch quarantine for shared objects

[Issue #60](https://github.com/pyrlyn/zgo/issues/60) · Areas: runtime, arc, concurrency · Depends on: T20, T31

Keeps racy programs memory-safe: a pointer loaded while another goroutine drops the last reference must never reach reused memory.

**Work**

- Epoch-deferred reclamation as in §6.7: per-P quarantine lists, and epochs that advance at scheduler safepoints.
- Define exactly what a retain of a quarantined object means, including for the fields its drop has already released.
- Bound the memory held in quarantine when a worker is blocked or slow to reach a safepoint.

**Acceptance criteria**

- A written argument in `docs/arc.md` covers load, retain, release, drop and reuse on two or more threads.
- A stress test that races pointer loads with overwrites never touches reused memory under `-rcdebug`.
- Peak memory and throughput cost are recorded for shared-object workloads.

### Phase 5: Standard library

Compile the upstream standard library from GOROOT with the smallest overlay that works.

#### T39: Standard library overlay and low-level packages

[Issue #39](https://github.com/pyrlyn/zgo/issues/39) · Areas: stdlib · Depends on: T07, T18, T22

Upstream packages rely on assembly and runtime hooks. The overlay supplies those and nothing more.

**Work**

- `overlay/` of replacement files applied through the frontend, keyed by Go version, plus a manifest saying why each file exists.
- Replacements for `runtime`, `internal/runtime/*`, `internal/bytealg`, `internal/cpu`, `math`, `math/big` and `internal/reflectlite` entry points.
- A tool listing bodyless functions that have no implementation.

**Acceptance criteria**

- The tool reports every unresolved function for a given import graph, and linking fails with their names.
- Run-pass programs ported from the upstream tests of `errors`, `math`, `unicode`, `strings`, `bytes`, `strconv`, `sort`, `slices` and `maps` match stock Go.
- Upstream Go's BSD license notice is kept for derived files.

#### T40: Operating system packages: syscall, os, io and time

[Issue #40](https://github.com/pyrlyn/zgo/issues/40) · Areas: stdlib · Depends on: T36, T37, T38, T39

Files, processes, environment and clocks.

**Work**

- Raw system calls on Linux, libSystem calls on macOS, and `internal/poll` integration.
- Process start without unsafe work between fork and exec; time zones; `os/exec`, `path/filepath`, `bufio`, `io/fs`, `embed`.

**Acceptance criteria**

- Run-pass programs ported from the upstream tests of the listed packages match stock Go on both hosts.
- File descriptors owned by dropped `os.File` values are closed.
- Running 1,000 child processes concurrently with goroutine load neither hangs nor leaks descriptors.

#### T41: Reflection core and fmt

[Issue #41](https://github.com/pyrlyn/zgo/issues/41) · Areas: stdlib, reflection · Depends on: T16, T35, T40, T59

`fmt`, and most programs, depend on `reflect`.

**Work**

- The `reflect` and `internal/reflectlite` overlays of §9.10, reading zgo descriptors, with correct ownership in every entry point.
- Types, values, fields, tags, conversion, setting, map and slice operations, `DeepEqual`.
- Emit metadata only for types that can reach `reflect`.

**Acceptance criteria**

- Run-pass programs covering every `fmt` verb, flag and scan function match stock Go.
- Values created, set and dropped through `reflect` are leak-free under `-rcdebug`.
- A program that does not use reflection does not pay for method metadata, shown by a binary-size test.

#### T42: Reflective calls, methods and documented limits

[Issue #42](https://github.com/pyrlyn/zgo/issues/42) · Areas: stdlib, reflection · Depends on: T41

Calling a method through `reflect` needs a run-time call bridge, and the operations left out of 1.0 need clear errors.

**Work**

- `Value.Call`, `Method`, `MethodByName` and `Select`, plus `SliceOf`, `MapOf`, `ChanOf`, `ArrayOf` and `PointerTo` for types present in the program, and the `-reflect=full` flag.
- Call bridges for x86_64 and arm64 following `docs/abi.md`.
- `MakeFunc`, `FuncOf` and `StructOf` panic with a message that names the limit.

**Acceptance criteria**

- Random signatures called through `reflect` match direct calls, for at least 1,000 generated cases per architecture.
- Every unsupported operation panics with its documented message, checked by tests.
- `docs/reflection.md` lists the support level of each exported function.

#### T43: Networking, crypto and HTTP

[Issue #43](https://github.com/pyrlyn/zgo/issues/43) · Areas: stdlib · Depends on: T28, T42, T49

The milestone program for real-world usefulness.

**Work**

- `net`, `crypto/*`, `crypto/tls`, `crypto/x509`, `net/http`, `context`, using pure-Go crypto paths first.
- Find cycles in these packages with T28 and record each as fixed in the overlay, harmless or needing `-cycles=collect`.

**Acceptance criteria**

- An HTTPS server and client exchange HTTP/1.1 and HTTP/2 requests under load.
- Memory is stable over one million requests, or each growing cycle is listed with its cause.
- Generic crypto paths pass upstream vectors. The documentation says the result is not FIPS validated.

#### T44: Encoding packages and a standard library test sweep

[Issue #44](https://github.com/pyrlyn/zgo/issues/44) · Areas: stdlib, testing · Depends on: T42, T49

Turns scattered package support into a measured table.

**Work**

- `encoding/*`, `text/*`, `html/*`, `regexp`, `compress/*`, `log/slog`, `go/*` and the rest.
- A nightly job that runs the upstream tests of every supported package, including those enabled by earlier tasks, and generates `docs/stdlib.md`.

**Acceptance criteria**

- `docs/stdlib.md` lists each package as pass, partial or unsupported, with failing tests and reasons, and is never edited by hand.
- `encoding/json` (v1 and v2) passes its upstream tests, with exclusions listed.
- A package that regresses fails the job.

#### T45: Public runtime and debug APIs without a collector

[Issue #45](https://github.com/pyrlyn/zgo/issues/45) · Areas: stdlib, runtime · Depends on: T18, T31, T44

Programs call GC-related functions that need an honest meaning here.

**Work**

- Implement or define each exported function of `runtime`, `runtime/debug`, `runtime/metrics`, `runtime/pprof` and `runtime/trace`.
- `runtime.GC` behaves as in §10 for each `-cycles` mode; `MemStats` reports real allocator numbers; `SetGCPercent` is accepted and ignored.
- CPU and heap profiles in pprof format.

**Acceptance criteria**

- `docs/semantics.md` has a table covering every exported identifier in these packages.
- `go tool pprof` opens zgo CPU and heap profiles and shows correct function names.
- No function silently returns invented data. Unsupported ones return an error or a documented zero value.

#### T61: iter.Pull, unique and zgo directives

[Issue #61](https://github.com/pyrlyn/zgo/issues/61) · Areas: stdlib, runtime, arc · Depends on: T27, T30, T39

Small features from the design that no other task covers.

**Work**

- `iter.Pull` on a coroutine stack switched without the scheduler (§9.9).
- `unique.Make` on weak pointers.
- `//zgo:weak` and `//zgo:acyclic`, as in §6.8 and §7.2.

**Acceptance criteria**

- `iter.Pull` matches stock Go for early stop, panics in either side and repeated calls.
- Unused `unique` values are released.
- A wrong `//zgo:acyclic` assertion is reported under `-rcdebug`, and stock Go still compiles code that uses the directives.

### Phase 6: Toolchain and C interop

`zgo` is usable on ordinary modules, including ones with cgo.

#### T46: Build driver and linking

[Issue #46](https://github.com/pyrlyn/zgo/issues/46) · Areas: tooling · Depends on: T14, T18, T41

`zgo` should feel familiar to a Go developer.

**Work**

- `zgo build`, `run` and `env` with `-o`, `-tags`, `-ldflags -X`, `-trimpath`, `-O`, `-rcdebug`, `-cycles`, `-m`; unknown flags are errors.
- Parallel package compilation, system linker or LLD, static Linux binaries, and cross-compilation between supported targets.
- Build information readable by `debug.ReadBuildInfo`.

**Acceptance criteria**

- A module with at least 20 third-party dependencies builds.
- Two builds of the same input are byte-identical.
- A binary cross-compiled from macOS to linux/amd64 runs on Linux.

#### T47: Calling C through cgo

[Issue #47](https://github.com/pyrlyn/zgo/issues/47) · Areas: interop · Depends on: T34, T38, T46

Many Go programs wrap C libraries.

**Work**

- Use the output of `go tool cgo`; compile C with `zig cc` or a chosen compiler; honour `#cgo` flags and `pkg-config`.
- Run C on a thread stack of normal size, release the worker during long calls, and support `errno`, `C.CString` and `C.GoBytes`.
- Keep arguments alive for the whole call. Pointers to C memory are never counted.

**Acceptance criteria**

- A test suite covers structs, enums, callbacks by C function pointer, variadic wrappers and `errno`.
- A SQLite binding based on cgo passes a read/write test.
- `-rcdebug` reports C that keeps a Go pointer after the call without `runtime.Pinner`.

#### T48: Calling Go from C and C-archive output

[Issue #48](https://github.com/pyrlyn/zgo/issues/48) · Areas: interop · Depends on: T47

Lets a C or Zig program embed Go code.

**Work**

- `//export`, callbacks from foreign threads, `cgo.Handle` and `runtime.Pinner`.
- `-buildmode=c-archive` and `c-shared` with a generated header, and library initialization without `main`.
- Ownership rules for values that cross the boundary.

**Acceptance criteria**

- A C program calls exported Go functions from several threads it created.
- A panic that reaches a C frame terminates with a clear message instead of unwinding through C.
- Repeated callbacks show no leak of worker or goroutine state.

#### T49: Implement zgo test

[Issue #49](https://github.com/pyrlyn/zgo/issues/49) · Areas: tooling, testing · Depends on: T41, T46

Users and the standard library sweep both need `go test` semantics.

**Work**

- Generate the test main package; support tests, subtests, examples, benchmarks, `TestMain`, `-run`, `-bench`, `-count`, `-timeout` and `-json`.
- External test packages and `testdata`.
- Say clearly that `-race`, `-cover` and native fuzzing are unsupported until implemented.

**Acceptance criteria**

- Output of `zgo test -json` is accepted by tools that read `go test -json`.
- `zgo test -rcdebug` fails a test that leaks.
- Failing, skipping, panicking and timed-out tests give the same exit status as `go test`.

#### T50: Compilation cache

[Issue #50](https://github.com/pyrlyn/zgo/issues/50) · Areas: tooling, perf · Depends on: T25, T46

Compiling the standard library from source on each build would be unusable.

**Work**

- A content-addressed cache keyed by GSIR, compiler version, flags, target and the escape summaries of dependencies.
- Safe concurrent use, a size limit, and `zgo clean -cache`.

**Acceptance criteria**

- A no-change rebuild compiles no package.
- A change to a function's body rebuilds dependents only if its exported summaries changed, shown by tests.
- A corrupted cache entry is detected and rebuilt. Cold and warm build times are recorded.

### Phase 7: Hardening and release

Conformance, fuzzing, performance and a first release.

#### T51: Run the Go conformance suite

[Issue #51](https://github.com/pyrlyn/zgo/issues/51) · Areas: testing · Depends on: T33, T34, T35, T37, T46

The Go repository's own `test/` directory is the best available check of language semantics.

**Work**

- A runner for the `run`, `rundir`, `runoutput`, `errorcheck`, `compile` and `build` directives, at the pinned Go version.
- An expected-failures file that gives an issue link or a reason for each entry.

**Acceptance criteria**

- All `run` tests pass or are listed with a reason.
- A listed test that starts to pass fails the job until it is removed from the list.
- The pass rate by category is written to `docs/conformance.md`.

#### T52: Differential fuzzing of the compiler

[Issue #52](https://github.com/pyrlyn/zgo/issues/52) · Areas: testing · Depends on: T23, T34

Generated programs reach combinations that nobody writes by hand.

**Work**

- A generator of well-typed, deterministic programs weighted toward ownership: aliasing, closures, defer, panics, maps and interfaces.
- Compare stock Go with zgo at `-O0` and `-O2` under `-rcdebug`; reduce failures automatically.

**Acceptance criteria**

- A fixed seed gives a reproducible program, and CI runs a bounded number of seeds on every PR.
- A seeded miscompile in the ownership pass is found and reduced to under 40 lines.
- A run of at least 100,000 programs finishes with every finding fixed or filed.

#### T53: Concurrency and memory stress testing

[Issue #53](https://github.com/pyrlyn/zgo/issues/53) · Areas: testing, concurrency, arc · Depends on: T29, T33, T37

Races between reference counting and scheduling show up rarely and unpredictably.

**Work**

- Runtime builds under ThreadSanitizer with fiber annotations, and a seeded scheduler mode that perturbs decisions.
- Long runs that mix goroutines, channels, weak pointers, atomics, panics and the cycle collector.

**Acceptance criteria**

- A failing seed reproduces the same scheduling decisions at `GOMAXPROCS=1`.
- A nightly job runs for at least one hour on x86_64 and arm64.
- The job passes seven nights in a row before release.

#### T54: Optimize generated code and link the runtime as bitcode

[Issue #54](https://github.com/pyrlyn/zgo/issues/54) · Areas: perf, codegen · Depends on: T24, T25, T26

Small runtime operations have to be inlined to be cheap.

**Work**

- Link the hot parts of the runtime as LLVM bitcode so retain, release and allocation fast paths inline.
- Choose the pass pipeline by measurement; add alias and attribute information that is sound under Go semantics; devirtualize calls; consider ThinLTO.

**Acceptance criteria**

- Each change lands with before and after numbers for run time, compile time and binary size.
- No LLVM attribute is added without a written argument for why it holds.
- The conformance and fuzzing suites pass at the new default optimization level.

#### T55: Benchmark against stock Go and TinyGo

[Issue #55](https://github.com/pyrlyn/zgo/issues/55) · Areas: perf, testing · Depends on: T43, T54

Claims about a Go without a garbage collector need numbers.

**Work**

- Micro and application benchmarks: run time, peak memory, tail latency, binary size and compile time.
- Include workloads where ARC should lose, such as contended shared objects and pointer-heavy mutation.

**Acceptance criteria**

- One command reproduces the results, and raw data, hardware and versions are committed.
- The report states losses as plainly as wins.
- CI flags a regression above an agreed threshold.

#### T56: User documentation and a migration checker

[Issue #56](https://github.com/pyrlyn/zgo/issues/56) · Areas: docs, tooling · Depends on: T27, T28, T45, T46

Users need to know what changes before they compile a program, not after it leaks.

**Work**

- `docs/semantics.md`, a guide to breaking cycles with `weak.Pointer`, and a troubleshooting page.
- `zgo check`: reports types that can form cycles, dependence on finalizers, unsupported reflection and `.s` files without a pure-Go fallback.

**Acceptance criteria**

- Every row of §10 is covered with an example that runs in CI.
- `zgo check` finds each known problem in a test corpus, and its false-positive rate on the standard library is recorded.
- A reader can follow the guide to fix a leaking example.

#### T57: First release

[Issue #57](https://github.com/pyrlyn/zgo/issues/57) · Areas: infra · Depends on: T43, T44, T48, T49, T50, T51, T52, T53, T55, T56, T61

Makes the result installable and states its limits.

**Work**

- Release builds for the targets in §1, with checksums, and a changelog.
- An upgrade procedure for new Go, Zig and LLVM versions.
- A statement of known limitations, and a security contact.

**Acceptance criteria**

- On a clean machine, following README.md installs zgo and builds a program.
- Artifacts are produced by CI from a tag.
- The owner has approved the license, the name and the release itself.
