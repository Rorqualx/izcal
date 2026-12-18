# M0 precondition inventory

What five kept-or-discarded build artefacts from the M0 spike rest on, and whether the
route back to each is written down somewhere a reader of the artefact will actually reach.
This file exists because the question "is this still here" is not the one that matters for a
kept artefact — the one that matters is "if it vanished, could the next person tell, and could
they get it back". `m0/archives/SHA256SUMS` already does this for part of row 4; this file is
the rest of it.

Measured on this machine (Apple M6, 12 cores, 32 GB, macOS 27.0.1) and on `hueyj`
(HueyTheDestroyer, Ubuntu 24.04.5 LTS, kernel 6.8.0-147-generic, 8 cores, 31 GB) on
2026-12-18. Nothing here was deleted, rebuilt or restored to produce this table — every row is
a read.

**THE INVERSION THIS FILE RECORDS.** The macOS V8 archives (row 4, 729 MiB) were once thought
unrecoverable upstream and were treated as the reason the 261 MB compiler cache in row 1 had to
be kept. Measured today: the archives are **not** on this disk, and **are** published as GitHub
release assets (`Rorqualx/izcal` release `m0-v8-archives`, live, 8 assets, created
2026-11-16T21:36:50Z) — so they are recoverable by a plain download and were never truly at
risk from upstream's gap. The compiler in row 1 is still present and has not moved. So the
artefact this inventory was built to protect turned out to already have an off-machine copy,
while the artefact doing the protecting never needed to. Whether to keep, rebuild from, or
retire `~/.cache/v8-cppgc-ext` in light of that is **not decided here** — it is routed to the
coordinator as its own card, because this file's job is to say what is true today, not what to
do about it.

| # | artefact | what its recovery rests on | where that is written | which computer |
|---|---|---|---|---|
| 1 | `~/.cache/v8-cppgc-ext` (261 MB): `clang-llvmorg-23-init-19482-g53d18800-1/bin/clang`, 103,072,040 bytes | **Present.** Nothing to recover. Named, as the rebuild path for rows 4/5's archives, by 7 tracked files on `main`: `m0/archives/args_ptrcomp_sandbox_{debug,release}_aarch64-apple-darwin.gn`, `m0/{logs/{debug,release}_build.log}`, `m0/scripts/{consume-debug,consume-release,env}.sh` | the 7 files above, on `main` | this Mac (Apple M6, 12-core, 32 GB, macOS 27.0.1) — confirmed present here 2026-12-18 |
| 2 | `m0/tools/pybin` → `~/.local/share/uv/python/cpython-3.12.11-macos-aarch64-none/bin/python3` (uv-managed arm64 CPython) | **Present and runs** (`python3 -c "..."` returns `ok arm64 3.12.11`). Recovery route: `uv python install 3.12.11`. Its USE is recorded (`m0/scripts/env.sh:4-5`); the "machine-specific, outside the repo" note that once sat beside the `.gitignore` pattern for this path was removed in commit `25f7591` (2026-10-22) and has no replacement | USE only, `m0/scripts/env.sh:4-5`. No file states that this symlink is a local, machine-specific artefact that `uv` can recreate | this Mac — the symlink exists under `browser.stale-2026-10/m0/tools/pybin/`, the Oct-14 working tree; it is **not** present in a freshly created worktree (e.g. this one), because it was never tracked and nothing regenerates it automatically |
| 3 | `m0/tools/llvm21/LLVM-21.1.8-macOS-ARM64` (libclang ≥ 21 needed by bindgen on macOS) | **Gone** from every tree under `~/Documents/Cline/code` on this machine (checked to depth 10, both direct and via the `pybin` sibling-directory control). This is the inventory's "good" case: `m0/M0_RESULTS.md` records it as the public LLVM 21.1.8 release tarball (~150 MB), so it is re-fetchable by name and nothing is at risk | `m0/M0_RESULTS.md` (lines naming the release tarball and its size) | this Mac — absent here as of 2026-12-18; last known present Oct 14 under the Oct-14 working tree, since removed |
| 4 | the 4 macOS V8 archives, `librusty_v8_ptrcomp_sandbox_{debug,release}_aarch64-apple-darwin.a[.gz]`, 764,393,782 bytes (729 MiB) | **Gone from local disk** (0 matches for `librusty_v8*` under `~/Documents/Cline/code` to depth 8, re-checked 2026-12-18) and **live** on GitHub: release `m0-v8-archives` in `Rorqualx/izcal`, public, not a draft, created 2026-11-16T21:36:50Z, 8 assets (4 macOS + 2 Linux `.a.gz` + 1 Windows `.lib` + `SHA256SUMS`), re-verified live today via `gh release view`. The POLICY of publishing engine binaries as release assets is written (`CONTRIBUTING.md`), the hashes are written (`m0/archives/SHA256SUMS`, 5 tracked files, 0 of them an archive) — but the POINTER, "these bytes are at this release", is on **no blob of `main`** (0 occurrences of `m0-v8-archives` across 1801+ tracked files, re-checked on this commit) | nowhere on `main`. The only places that named the release before this file existed were `coord-data` (never pushed) and one untracked file in the retired `browser.stale-2026-10` working tree | the original M0 run that produced these bytes was on a different, since-replaced Mac (an Apple M4, 10-core, 24 GB, macOS 15.6 — `m0/M0_RESULTS.md:3` — not `mini`, which matches that spec but has a different home directory, and not this M6). Today's absence is observed on this M6 |
| 5 | Linux `~/hgba-m0/chromium-clang` (Chromium clang `llvmorg-23-init-19482-g53d18800-1`, rusty_v8's pin, 347 MB) and `~/hgba-m0/llvm22` (libclang 22.1.8 subset, 577 MB) | **Both gone** from `hueyj`, re-verified live by SSH 2026-12-18 (`ls -ld /home/joe/hgba-m0/chromium-clang` → No such file or directory; no `llvm22`; `find -iname '*clang*' -o -iname '*chromium*'` under `~/hgba-m0` to depth 3 → nothing; parent `~/hgba-m0` present, 17 MB, holding only `archives/` (SHA256SUMS + 2 `.rs` sources, no `.a`/`.a.gz`), `determinism-probe/`, `logs/`, `m0-tests/`, `mac-src/`, `scripts/`, `xplat/`, `submodules.log`). `llvm22` is the same shape as row 3 — `M0_LINUX_RESULTS.md` lines 172-180 record it as a public `LLVM-22.1.8-Linux-X64.tar.xz` GitHub release tarball, so it is re-fetchable and not at risk. `chromium-clang`'s exact pin (`llvmorg-23-init-19482-g53d18800-1`) is named (`M0_LINUX_RESULTS.md:36`) but whether that specific Chromium clang roll revision is still fetchable from its upstream host is **unmeasured** — stated as unmeasured, not assumed either way, per this row's own rule against reusing "verified recoverable" for anything short of a checked byte-identity | the pin, `M0_LINUX_RESULTS.md:34-36`; no pointer anywhere to whether it is still fetchable | `hueyj` (HueyTheDestroyer: Ubuntu 24.04.5 LTS, kernel 6.8.0-147-generic, 8 cores, 31 GB) — the host `M0_LINUX_RESULTS.md:3` names as "huey", confirmed by hostname/OS/kernel/core/memory match (hub-a3, 2026-11-29; re-confirmed live by SSH, this file, 2026-12-18) |

## The standing question

For anything kept because deleting it would make something else unrecoverable: **what does the
recoverability of what I am keeping rest on, and is that thing itself inventoried?** This table
is the answer for the five preconditions found so far in the M0 spike's build artefacts. It is
not a tool, it does not run anywhere, and it does not cover any artefact outside this list —
sweeping the rest of the repository or the machine for the same shape is explicitly out of
scope here (friction #59 on the hub board has the fuller reasoning).

## What is explicitly not decided here

Row 4 states that the 729 MiB of macOS archives are both absent locally and published. **This
file does not decide** whether to rebuild row 1's compiler cache against them, recover a
further local copy, or accept that the only remaining copy is the GitHub release — that
decision, including whatever follows for `~/.cache/v8-cppgc-ext`, is routed to the coordinator
as its own card and is not resolved by this inventory.
