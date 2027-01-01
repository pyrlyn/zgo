---
title: Build and test
tags:
  - zgo
  - guide
---

# Build and test

## Toolchain

[mise.toml](../mise.toml) pins the toolchain. `mise install` installs it.

| Tool | Version | Also pinned in |
| --- | --- | --- |
| Zig | 0.17.1 | [.zigversion](../.zigversion), `minimum_zig_version` in [build.zig.zon](../build.zig.zon) |
| Go | 1.27.1 | [frontend/go.mod](../frontend/go.mod) |
| LLVM (`conda:llvmdev`) | 22.1.8 | `llvm_major` in [build.zig](../build.zig) (major version only) |
| `golang.org/x/tools` | v0.54.0 | [frontend/go.mod](../frontend/go.mod) |

> [!warning]
> The versions are changed together: in `mise.toml`, `.zigversion`, `frontend/go.mod` and
> [PLAN.md, section 16](../PLAN.md#16-open-questions), which records the reasons.

`build.zig` checks the versions before it builds anything:

- Zig must be exactly the version in `.zigversion`; another one is a compile error.
- `llvm-config --version` must report LLVM 22. To use another LLVM 22 than the one on `PATH`,
  pass `-Dllvm-config=<path>` to `zig build`.

`zgo` links the LLVM shared libraries that `llvm-config --link-shared --libs` names and gets an
rpath to their directory. `zgo-front` is built with `go build -trimpath` and `CGO_ENABLED=0`, as
a single static binary. The build always targets the host; there is no `-Dtarget`.

## Commands

```
mise install
mise run build
zig-out/bin/zgo version
```

The mise tasks call steps of `build.zig`, so `mise run ci` and `zig build ci` are the same.

| mise task | zig build step | What it does |
| --- | --- | --- |
| `mise run build` | `zig build` | Builds `zgo` and `zgo-front` into `zig-out/bin`, and the runtime into `zig-out/lib`: `libzgort.a`, and `libzgort-rcdebug.a` for `zgo build -rcdebug`. |
| `mise run test` | `zig build test` | Runs all tests. |
| `mise run test -- <filter>` | `zig build test-run -- <filter>` | Runs only the matching programs of `test/run`. |
| `mise run fmt` | `zig build fmt` | Formats the Zig and Go sources in place. |
| `mise run ci` | `zig build ci` | Runs every check that CI runs. |
| | `zig build fmt-check` | Fails if a Zig or Go source is not formatted. |
| | `zig build bench-arc-cost` | Measures the cost of ARC and prints the samples (about 15 minutes). |
| | `zig build arc-cost -- <arguments>` | Runs the ARC benchmark with arguments; see [[Usage#arc-cost]]. |

## What the tests are

`zig build test` runs:

- the Zig unit tests of [src/main.zig](../src/main.zig), which include those of the LLVM binding and
  of the GSIR reader and of MIR; those of the reader run `zgo-front` on `net/http`. Another compares generated types with stock Go for every
  target;
- the unit tests of [runtime/runtime.zig](../runtime/runtime.zig);
- `go test ./...` in `frontend`;
- a check that `zgo version` prints the versions of zgo, Zig, LLVM and Go that the build found;
- checks that the installed `zgo dump gsir` prints a package and `zgo dump mir` a file;
- the program of [test/entry](../test/entry), which `zgo build` makes: it prints its arguments, and has no symbol of the
  runtime of stock Go;
- the unit tests of [test/harness.zig](../test/harness.zig);
- the programs of [test/run](../test/run) through the harness, against the installed `zgo`; the
  built programs stay in `zig-out/test-run`;
- a comparison of [[counts|the counts of references]] in the programs of [test/bench/counts](../test/bench/counts) with
  [expected.md](../test/bench/counts/expected.md);
- a comparison of what `zgo build -m` says about [test/run/objects.go](../test/run/objects.go) with
  [test/objects/expected](../test/objects/expected);
- the unit tests of [test/bench/arc-cost/workloads.zig](../test/bench/arc-cost/workloads.zig);
- a short run of the ARC benchmark (`bench`, one sample, small inputs), which compares the
  checksums of the Zig and Go programs.

[[test/README|Tests]] describes the run-pass programs and how to select some of them.

## Formatting and vet

`zig build fmt` runs `zig fmt` on `build.zig`, `build.zig.zon`, `src`, `runtime` and `test`, and
`gofmt -w` on `frontend`, `overlay` and `test`. `fmt-check` does the same without writing.
`zig build ci` runs `fmt-check`, `go vet ./...` in `frontend`, the build and `test`.

## CI

[.github/workflows/ci.yml](../.github/workflows/ci.yml) runs on pushes to `main` and on pull
requests. It has one job per platform, Linux x86_64 (`ubuntu-24.04`) and macOS arm64
(`macos-15`). Each installs mise and runs `mise run ci`, with a timeout of 30 minutes.
