# zgo

An ahead-of-time Go compiler with a backend written in Zig. zgo compiles Go
through LLVM to native code and manages memory with **automatic reference
counting** instead of a tracing garbage collector.

- **Frontend:** `go/types` + `x/tools/go/ssa` (a small Go helper, `zgo-front`)
  emit a versioned SSA format (GSIR).
- **Backend (Zig):** lowers GSIR to its own mid-level IR, runs escape analysis
  and ARC insertion/optimization, and emits LLVM IR through the LLVM C API.
- **Runtime (Zig):** M:N goroutine scheduler, channels, `select`, Swiss-table
  maps, zero-cost `panic`/`recover`, epoch-deferred reclamation for memory
  safety under races, and a scoped cycle collector for reference cycles.
- **Standard library:** the real `GOROOT/src`, with overlays for the packages
  tied to the `gc` runtime.

## Status

Planning. No code yet. See [PLAN.md](PLAN.md) for the architecture, the ARC
memory model, runtime design, semantic differences from `gc`, testing
strategy, milestones and risks.

## License

Not yet chosen.
