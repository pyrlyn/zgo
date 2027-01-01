> [!WARNING]
> **In development.** This project has no stable release yet.

<h1><picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg"><img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt=""></picture> zgo</h1>

An ahead-of-time Go compiler with a backend written in Zig. zgo compiles Go
through LLVM to native code and manages memory with **automatic reference
counting** instead of a tracing garbage collector.

- **Frontend:** `go/types` + `x/tools/go/ssa` (a small Go helper, `zgo-front`)
  emit a versioned SSA format (GSIR).
- **Backend (Zig):** lowers GSIR to its own mid-level IR, runs escape analysis
  and ARC insertion/optimization, and emits LLVM IR through the LLVM C API.
- **Runtime (Zig):** M:N goroutine scheduler, channels, `select`, Swiss-table
  maps, zero-cost `panic`/`recover`, and epoch-deferred reclamation for memory
  safety under races.
- **Cycles:** reference cycles leak by default. zgo will report them, support
  `weak.Pointer` to break them, and offer an opt-in cycle collector.
- **Standard library:** the real `GOROOT/src`, with overlays for the packages
  tied to the `gc` runtime.

## Status

Early development. `zgo build` compiles small programs with numbers, strings,
slices, structs, closures, interfaces, channels, `select`, `defer`, `go` and
`println`. Maps and most of the standard library do not work yet, and reference
cycles are never freed.

- [PLAN.md](PLAN.md): architecture, the ARC memory model, runtime design,
  semantic differences from `gc`, testing, risks, and every task with its
  acceptance criteria.
- [AGENT_PROMPT.md](AGENT_PROMPT.md): instructions for a coding agent that
  works through the plan.
- [docs/Home.md](docs/Home.md): the documentation, kept as an Obsidian vault.
- [Issues](https://github.com/pyrlyn/zgo/issues): one per task, with a
  [milestone](https://github.com/pyrlyn/zgo/milestones) per phase.

## Building

Install [mise](https://mise.jdx.dev), then:

```
mise install
mise run build
zig-out/bin/zgo version
```

`mise.toml` pins Zig, Go and LLVM. To use another LLVM 22, pass
`-Dllvm-config=<path>` to `zig build`. `mise run test` runs the tests, `mise run fmt`
formats the sources, and `mise run ci` runs every check that CI runs.
[test/README.md](test/README.md) describes the tests that compare zgo with Go.

## License

Apache License 2.0. See [LICENSE](LICENSE).

## Disclaimer

zgo is an independent project. It is not affiliated with or endorsed by the Go
project or Google.
