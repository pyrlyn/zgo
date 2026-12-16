# zgo — Plan

zgo is an ahead-of-time Go compiler whose backend is written in Zig. It
lowers Go through its own mid-level IR to LLVM and produces native code.
There is no tracing garbage collector: heap memory is managed with automatic
reference counting (ARC), backed by escape analysis that removes most
reference-count traffic and by a scoped cycle collector for the cycles ARC
alone cannot reclaim.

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

---

## 1. Goals and non-goals

### Goals

- **Real Go.** Compile unmodified Go source (the language as of a pinned Go
  release, initially Go 1.26) including generics, closures, interfaces,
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
   generic function arrives monomorphized.
4. Runs `go tool cgo` on files that `import "C"` (§11.1).
5. Serializes everything the backend needs into **GSIR** (§4.1).

zgo-front is a build dependency, not a runtime one. It requires a Go
toolchain on the build machine only to build zgo-front itself; once built,
it is a single static binary shipped alongside `zgo`. It needs `GOROOT/src`
for the standard library sources, which zgo vendors at a pinned version.

**Alternative considered:** a Go frontend written in Zig. Rejected for 1.0:
large, risky, and it would diverge from `go/types` in subtle ways. It stays
an option once the backend is stable, and GSIR is designed so a Zig
frontend could emit it.

### 3.2 Backend in Zig

Zig is a good fit for the backend and runtime:

- Direct `@cImport` of the LLVM C API (`llvm-c/*.h`); no binding layer.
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
  pointers), one file per package, plus `zgo dump-gsir` for a text form.
- Contents: type table (all named/unnamed types with layout-independent
  structure, method sets, embedded fields, struct tags), constants, global
  variables, functions as SSA (basic blocks, phis, instructions mirroring
  `x/tools/go/ssa`: `Alloc`, `Store`, `Call`, `Go`, `Defer`, `Select`,
  `MakeInterface`, `TypeAssert`, `Range`/`Next`, `MakeClosure`, `Panic`,
  `RunDefers`, ...), source positions, and init order.
- Escape hints from `ssa.Alloc.Heap` are carried but not trusted; zgo runs
  its own escape analysis.
- The schema lives in `docs/gsir.md` and is checked by round-trip tests.

### 4.2 MIR (zgo mid-level IR, in Zig)

MIR is where Go semantics become explicit and where ARC lives.

- SSA form, typed with *machine-level* types (iN, fN, ptr, aggregates)
  plus a reference kind on every pointer-carrying value:
  `owned`, `borrowed`, `unmanaged` (stack, static, raw C pointer).
- Explicit operations: `alloc(type, site)`, `retain`, `release`,
  `retain_n`, `load`/`store` (with `ref_store` that releases the old
  value), `nil_check`, `bounds_check`, `call` / `invoke` (with an unwind
  edge), `defer_push`, `defer_run`, `yield` (scheduler safepoint), and
  intrinsics for maps, channels, interfaces and strings.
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

- **API:** LLVM C API through `@cImport`. One `LLVMContext` per worker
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
  across unwinding); later, implicit checks via guard page faults where the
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
  drop function, cycle-capable flag, and reflection metadata if retained.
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
  registered in the same map.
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

Run in order, iterated to a fixpoint with a budget:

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

- On `release` to zero: run the drop function, which releases managed
  fields and then frees. Drops are **iterative** (a per-thread work list),
  so freeing a million-node linked list does not overflow the stack.
- **Bounded release cascades:** if a cascade exceeds a budget (default
  10k objects), the remainder moves to a background *release queue* drained
  by the scheduler in slices, so a single `release` never causes an
  unbounded pause on a latency-sensitive goroutine. Configurable
  (`ZGODEBUG=releasebudget=N`, `0` = always synchronous).
- Allocator: per-P (processor) caches of size-class pages, mimalloc-style
  free lists, returning pages to the OS with `madvise` after idle time.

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

### 7.1 Why a collector is needed

Cycles are common in real Go code and in the standard library itself:
`context.cancelCtx` (parent ↔ children map until cancel), `net/http`
connection and transport bookkeeping, `container/list` (element ↔ list),
`*testing.T` parent/child, closures that capture themselves through a
variable, doubly linked structures, observer patterns. Requiring weak
annotations everywhere would mean editing the standard library and most
dependencies, which defeats "compile real Go".

### 7.2 Design: ARC + scoped trial-deletion collector ("ORC" mode, default)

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
| `-cycles=collect` (default) | ARC + scoped cycle collector | Compatibility with ordinary Go code. |
| `-cycles=detect` | ARC only; at exit and on `runtime.GC()` the collector runs in report-only mode and prints leaked cycles with allocation sites | Making a program cycle-free. |
| `-cycles=off` | ARC only, no tracking cost | Deterministic, embedded, real-time builds; cycles leak. |

---

## 8. Escape analysis and RC elision

Escape analysis decides, per allocation site, one of:

1. **Stack** — does not outlive the frame. No header count, no RC at all;
   the value is `unmanaged`. Includes non-escaping `new`, `&T{}`, slices
   with constant or small bounded capacity, closures not stored or passed
   to escaping parameters, and `[]byte(s)` temporaries.
2. **Goroutine-local heap** — outlives the frame but never reaches another
   goroutine (not sent on a channel, not stored in a global or a shared
   object, not captured by a `go` statement). Non-atomic RC, skips the
   quarantine.
3. **Shared heap** — everything else. Atomic RC, quarantine on free.

Algorithm: interprocedural, flow-insensitive connection graph (in the
style of Choi et al. and Go's own escape analysis), with per-function
parameter summaries ("parameter N leaks to result M / to heap / to
another goroutine / nowhere"). Summaries are computed bottom-up over the
call graph's SCCs; interface calls use the devirtualized target set or
fall back to "leaks to heap".

Additional RC elision driven by the same facts:

- Values derived from a stack or immortal object carry no RC.
- A borrowed value whose source cannot change during its live range
  (a local variable not address-taken, a parameter) needs no retain.
- `for _, v := range s` over a slice of pointers borrows each element
  while `s` is unchanged.
- Method calls on `*T` receivers borrow the receiver.

`zgo build -m` prints escape and RC decisions per line, like `go build
-gcflags=-m`.

---

## 9. Runtime

The runtime is written in Zig (`runtime/`) and linked into every program.
Go-visible packages (`runtime`, `sync`, `reflect`, ...) are provided as Go
overlays that call into it (§11.3).

### 9.1 Goroutines and stacks

- **Stackful coroutines.** Context switch is a small assembly routine per
  target (callee-saved registers + stack pointer), written in Zig inline
  asm.
- **Stacks cannot be copied** (there is no GC pointer map to fix up
  pointers into a moved stack). Instead each goroutine gets a **virtual
  reservation** (default 256 KiB on 64-bit, configurable per program with
  the `-stack=` build flag or `ZGOSTACK=` at run time; Go has no per-goroutine
  stack size API, so neither does zgo), committed lazily by the OS, with a
  guard page that turns overflow into a Go `runtime: goroutine stack
  exceeds limit` fatal error (stack overflow in Go is fatal, not a
  recoverable panic, so semantics match). Stacks are pooled and
  `madvise`-d on reuse.
- Memory cost: one committed page minimum per goroutine (4 KiB on Linux,
  16 KiB on Apple Silicon) versus 2–8 KiB in `gc`; a million goroutines
  reserve 256 GiB of address space (fine within 47-bit user space) and
  commit 4–16 GiB worst case. Documented; tunable.
- Main goroutine runs on a large stack (default 8 MiB reservation).

### 9.2 Scheduler

- **GMP model** ported from `gc`: G (goroutine), M (OS thread), P (logical
  processor, `GOMAXPROCS`). Per-P run queues with work stealing, a global
  queue, `runnext` slot, spinning Ms.
- **Preemption:** cooperative safepoints at function prologues (stack
  probe doubles as a preemption check) and loop back-edges (decrementing
  budget counter). Phase 2: signal-based async preemption at safepoints
  recorded by the compiler.
- **Syscalls:** blocking syscalls hand off the P (`entersyscall` /
  `exitsyscall`), so other goroutines keep running.
- **Netpoller:** kqueue (macOS/BSD), epoll (Linux), IOCP (Windows, later).
  Network and pipe I/O park the goroutine; timers are a per-P 4-ary heap
  integrated with the poller, matching Go 1.23+ timer semantics.
- Epoch advance (§6.7) and cycle-collector increments run at scheduler
  safepoints.

### 9.3 Channels

- `hchan` structure mirroring `gc`: lock, circular buffer, send/receive
  wait queues of `sudog`s, `closed` flag. Element copies use the type's
  copy function (retain on copy-in for managed element types; ownership
  moves into the buffer and out to the receiver without extra RC).
- Fast paths for unbuffered handoff directly into the parked receiver's
  stack slot, as in `gc`.
- `close`, receive from closed channel, nil channel blocking, `len`/`cap`
  match the spec.

### 9.4 Select

- Lowered to a runtime call with an array of cases (compiler-built on the
  stack). Algorithm from `gc`: random poll order (fairness), lock all
  channels in address order (deadlock avoidance), check readiness, enqueue
  on all, park, dequeue from the rest on wakeup.
- Single-case and default-only `select` statements are lowered to direct
  non-blocking channel operations.

### 9.5 Defer, panic, recover

- **Open-coded defers** (as in `gc` since 1.14) for functions with a
  bounded number of defers not in loops: a bitmask in the frame, deferred
  calls emitted inline at each return and in the landing pad.
- Other defers push a record on the goroutine's defer chain (allocated on
  the stack when the defer is not in a loop, heap otherwise).
- **Panic** allocates a panic record, raises a zgo exception through the
  unwinder; each frame's landing pad runs ARC cleanups and deferred calls.
  **Recover** is only effective when called directly by a deferred
  function during a panic, checked by comparing the caller frame with the
  panic record's current deferring frame.
- Runtime errors (nil dereference, bounds, divide by zero, failed type
  assertion, closed-channel send, nil map write) raise `runtime.Error`
  panics with the same messages as `gc`, so tests that match on messages
  pass.
- Unrecovered panic: print the value and goroutine traces, exit 2.
- `runtime.Goexit`: runs deferred calls via the same unwinding path with a
  non-recoverable marker.

### 9.6 Maps

- **Swiss table** (open addressing, SIMD group probing; Go 1.24's design)
  in Zig, specialized at compile time for common key types (integers,
  strings) and generic over a type's hash/equal functions otherwise.
- Per-map random hash seed; iteration starts at a random offset (Go's
  random iteration order is preserved, programs relying on order still
  break as they would with `gc`).
- Iteration while mutating follows the spec (entries added may or may not
  be seen; deleted entries not yet reached are not produced), implemented
  with a table-version check as in `gc`.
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
  interface) pair the whole-program analysis finds; a runtime fallback
  builds missing itabs (e.g. assertions to interfaces of types created
  only through reflection) from method tables in type descriptors and
  caches them in a concurrent hash map.
- Pointer-shaped values are stored directly; other values are boxed in a
  heap object (stack-allocated when the interface does not escape).
- Type switches compile to descriptor-pointer comparisons (and hashed
  dispatch for large switches).

### 9.9 Closures and method values

- Closures are heap (or stack, if non-escaping) objects
  `{header, fn, captured...}`; captured variables that are mutated are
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
| Cycles | Collected | Collected in `-cycles=collect` (default); leak in `off`; reported in `detect`. |
| Memory reclamation timing | At some GC cycle | Immediately on last release (shared memory after an epoch); finalizers on finalizer goroutine soon after. |
| Finalizers in cycles | Never run | Run before the cycle is freed, unspecified order. |
| `runtime.GC()` | Full collection | Runs the cycle collector, trims pools, drains release queue. |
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
| `reflect.MakeFunc`, `FuncOf`, `StructOf` | Supported | Unsupported in 1.0 (§9.10). |
| Stack traces / `runtime.Callers` | Exact | Exact in debug builds; inlined frames recovered from DWARF in release. |
| Performance profile | GC CPU + pauses | RC CPU on pointer-heavy mutation; no pauses; lower RSS. |

Programs that rely only on documented Go semantics should behave the same
except for the cycle mode, stack limits and the unsupported features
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
  the fallbacks; hot ones get Zig or LLVM-intrinsic implementations in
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
zgo build [-o out] [-cycles=collect|detect|off] [-rcdebug] [-m]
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
├── build.zig, build.zig.zon, .zigversion
├── frontend/               # zgo-front (Go module)
│   ├── load/               # go/packages, overlays, build tags, cgo
│   └── emit/               # GSIR writer
├── src/                    # backend (Zig)
│   ├── main.zig            # driver
│   ├── gsir/               # reader, schema
│   ├── mir/                # IR, builder, verifier, printer
│   ├── lower/              # GSIR → MIR
│   ├── analysis/           # callgraph, escape, cycle types, summaries
│   ├── arc/                # insertion, optimizer, balance checker
│   ├── codegen/llvm/       # MIR → LLVM IR, debug info
│   └── link/
├── runtime/                # Zig runtime
│   ├── alloc/  rc/  cycle/  sched/  chan/  select/  map/  str/
│   ├── iface/  panic/  defer/  reflect/  netpoll/  timer/  os/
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

- `test/run/`: Go programs with expected stdout/stderr/exit code.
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
- A single `zig build ci` entry point runs the same steps locally and on
  hosted runners, so the project can gate merges on local runs if hosted
  CI is unavailable.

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

---

## 15. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| **RC overhead** on pointer-heavy code exceeds targets | Slower than `gc`, adoption suffers | Optimizer before broad stdlib work (M5 before M7); measure RC ops per allocation from M2 on; biased RC and reuse as reserves; document workload profile honestly. |
| **Interior pointers** make retain/release expensive | Page-map lookups on hot paths | `base`/`maybe-interior` lattice; size-class pages make lookup a few instructions; measure lookup rate. |
| **Cycles in stdlib and dependencies** are more common than expected | Leaks in `off` mode; collector cost in `collect` mode | Scoped tracking via type graph; `detect` mode with allocation sites; upstream-compatible fixes only where cheap. |
| **Race-induced use-after-free** in racy programs | Memory corruption, hard bugs | Epoch quarantine (§6.7) for all shared frees; `-rcdebug` race reports; never ship a mode without quarantine for shared objects. |
| **Fixed stacks** break deeply recursive programs or bloat memory with many goroutines | Crashes or high commit | Configurable reservations, clear overflow message; investigate segmented stacks only if data demands it. |
| **Frontend dependency on `go/types` and `x/tools/go/ssa`** (Go toolchain needed to build zgo-front; SSA package API changes) | Build complexity; upgrade friction | Pin versions; GSIR isolates the backend; a Zig frontend remains possible later. |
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

1. **License** (undecided; the repository has no license yet).
2. **Pinned versions:** Go language/stdlib version (Go 1.26), Zig release
   (latest stable at M0), LLVM major (the newest one available for both
   macOS and Linux packaging at M0).
3. **Default cycle mode** (`collect`). Alternative: `detect` by default to
   push users toward deterministic memory.
4. **Frontend long term:** keep zgo-front in Go permanently, or plan a Zig
   frontend after 0.1 (keep Go; revisit after 0.1).
5. **Windows** in 1.0 or after (after).
6. **Target priority** between macOS arm64 and Linux x86_64 for the first
   runnable milestone (macOS arm64 first, Linux in CI from M1).
7. **zgo-specific directives** (`//zgo:weak`, `//zgo:acyclic`,
   `//zgo:extern`): accept language extensions, or keep zgo strictly
   source-compatible with `gc` (accept, as comment directives that `gc`
   ignores).
