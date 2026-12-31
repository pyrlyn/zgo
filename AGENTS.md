# AGENTS.md

If an AGENTS.md or CLAUDE.md exists higher in the tree, follow it too; on conflict, ask the creator.

## What this repo is

zgo is an ahead-of-time Go compiler whose backend is written in Zig. It compiles a part of Go
through LLVM to native code, and is planned to manage memory with automatic reference counting instead of a
tracing garbage collector. The build, the `zgo` command line (`build`, `dump`, `help`, `version`), the
LLVM C API binding, `zgo-front`, the GSIR reader, type layouts and descriptors, MIR with its verifier, code generation for numbers, calls, closures, memory, package-level variables, strings, slices, interfaces, `defer` and checks, linking, the run-pass test harness and the ARC cost benchmark
exist; maps, goroutines and most of the standard library do not work yet. `PLAN.md` holds the design and every task.

| Path | Role |
| --- | --- |
| `src/` | The `zgo` driver and backend (Zig) |
| `frontend/` | `zgo-front`, the Go module that loads and type-checks packages and writes them as GSIR |
| `runtime/` | The Zig runtime: so far what it shares with the compiler, the entry point, `print`, new objects, slices, strings, comparisons of values, complex division and the messages of panics |
| `overlay/` | Placeholder for the standard library overlays |
| `test/` | Run-pass harness, its programs, programs for parts of zgo, and the ARC cost benchmark |
| `docs/` | Documentation vault |

## Documentation

Docs and specs are kept in Obsidian format. The repository root is the vault (`.obsidian/`);
notes live in `docs/` and start from `docs/Home.md`.

- Every note starts with YAML frontmatter: `title` and `tags` (the repository name plus the note
  type: `moc`, `overview`, `architecture`, `module`, `guide`, `reference`, `spec`, `research` or
  `adr`).
- Link notes with wiki-links (`[[Note]]`, `[[Note#Heading]]`, `[[Note|text]]`) and embed with
  `![[file]]`. Use Markdown links only for URLs and for source files and folders.
- Every new note is linked from `docs/Home.md` or from a note it links to. No orphan notes and no
  broken wiki-links.
- `README.md`, `AGENTS.md`, `CONTRIBUTING.md`, the changelog and the plan files stay plain GitHub
  Markdown.
- A change that alters behavior a note describes updates that note in the same pull request.

## CI workflows

`.github/workflows/*.yml` are generated from the CUE package in `ci/cue`, which takes the shared
rules from [pyrlyn/ci](https://github.com/pyrlyn/ci). Edit the CUE, never the YAML:

```bash
bash ci/cue/gen.sh         # write the workflows
bash ci/cue/gen.sh check   # fail when they differ
bash ci/cue/gen.sh update  # take the newest pyrlyn/ci, then write them
```
