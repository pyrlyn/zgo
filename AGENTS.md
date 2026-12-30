# AGENTS.md

Before changes, read the current
[Pyrlyn organization policy](https://github.com/pyrlyn/.github/blob/main/docs/Home.md),
including the Markdown filename rule. Apply only
[engineering profiles](https://github.com/pyrlyn/.github/blob/main/docs/profiles/index.md)
relevant to this repository.

Follow more-specific project and nested agent instructions without silently waiving
mandatory organization safety or owner-approval rules. If applicable instructions conflict
or the canonical policy is unavailable for a policy-sensitive change, ask the maintainer.

If an AGENTS.md or CLAUDE.md exists higher in the tree, follow it too; on conflict, ask the creator.

## What this repo is

zgo is an ahead-of-time Go compiler whose backend is written in Zig. It is planned to compile Go
through LLVM to native code and to manage memory with automatic reference counting instead of a
tracing garbage collector. The build, the `zgo` command line (`help`, `version`), the LLVM C API
binding, the `zgo-front` package loader, the run-pass test harness and the ARC cost benchmark exist;
zgo cannot compile Go programs yet. `PLAN.md` holds the design and every task.

| Path | Role |
| --- | --- |
| `src/` | The `zgo` driver and backend (Zig) |
| `frontend/` | `zgo-front`, the Go module that loads and type-checks packages |
| `runtime/`, `overlay/` | Placeholders for the Zig runtime and the standard library overlays |
| `test/` | Run-pass harness, its programs, and the ARC cost benchmark |
| `docs/` | Documentation vault |

## Documentation

The repository root is the Obsidian vault (`.obsidian/`); notes live in `docs/` and start
from `docs/Home.md`. This vault uses internal wiki-links and embeds; use
Markdown links for external URLs and source files.
Follow the [organization Markdown vault rules](https://github.com/pyrlyn/.github/blob/main/docs/markdown-vault.md).

## CI workflows

The project-specific CUE definitions are in `ci/cue` and use [pyrlyn/ci](https://github.com/pyrlyn/ci).
Follow the [CUE-generated CI profile](https://github.com/pyrlyn/.github/blob/main/docs/profiles/ci-cue.md).
Use these actual generator commands:

```bash
bash ci/cue/gen.sh         # write the workflows
bash ci/cue/gen.sh check   # fail when they differ
bash ci/cue/gen.sh update  # take the newest pyrlyn/ci, then write them
```
