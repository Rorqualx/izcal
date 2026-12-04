# Runner starvation on `main`, and the threshold the retry is committed to

**Measured** 4 December 2026, from the GitHub Actions API on
`Rorqualx/izcal`, workflow `checks.yml`, `push` events on `main`.
**Build:** main at `8457634`. **Hardware:** none of ours — this measures
GitHub's hosted runner pool, which is the thing under examination.
**Tool:** `../../tools/starvation-rate.py`, run as
`tools/starvation-rate.py --now 2026-12-04`.

## What starvation is, and why it started mattering

A **starved** job is one the runner never scheduled: the API reports
`conclusion = "cancelled"` with an empty step list. It is not a failure.
Nothing was measured, which is why the `gate` job reports it as NEVER
REPORTED rather than as a verdict.

It began to matter on `8457634`. Before that commit, four of the workflow's
32 contexts were required, and exactly one of them — `clippy (macos-15)` —
ran on macos-15. The other two macos-15 legs, `test (macos-15)` and
`raster-ref (macos-15)`, were among the 18 unrequired contexts: when they
were starved, nothing blocked. `gate` needs all 15 fast jobs, two of which
carry macos-15 targets, so **macos-15 starvation went from one path to a
blocked merge to three.** That is a real cost of the gating decision, and it
is not among the costs that decision stated.

## The data

30 push runs, 12 November to 4 December 2026. **Thirty is a stated cap, not
the whole history.**

| | |
|---|---|
| readable push runs | 30 |
| unreadable (excluded from both numerator and denominator) | 0 |
| runs with at least one starved job | **4 / 30 (13.3%)** |
| starved job occurrences | 5 |
| distinct UTC days with any starvation | **2** — 16 and 30 November |
| platforms affected | **macos-15 only**; zero on ubuntu-24.04 or windows-2025 |

By job: `raster-ref (macos-15)` 3, `clippy (macos-15)` 1,
`test (macos-15)` 1.

**The distribution is the finding, not the rate.** Three of the four starved
runs fall on 30 November between 15:44 and 19:53 — one afternoon, inside four
and a half hours. The fourth is a fortnight earlier.

## The threshold

The owner's decision of 3 December 2026 was to absorb starvation — re-run the
starved job — and to count it, committing **in advance** to building a retry
at a stated threshold, because "measure first" with no trigger is how a
measurement becomes a habit of re-running forever.

The retry gets built when **either** clause fires:

| clause | trigger | at this baseline |
|---|---|---|
| **rate** | starvation in ≥ 5 of the trailing 30 push runs on `main` | 4 — not fired |
| **persistence** | starvation on ≥ 3 distinct UTC days in any trailing 14 days | 1 — not fired |

**Why distinct days and not occurrences.** An occurrence threshold set
anywhere near this baseline would have fired on 30 November, on a single
afternoon of hosted-runner scarcity. That is the case absorbing handles well:
one re-run and the merge proceeds. It is also the case a retry would paper
over, by turning a visible outage into a silent delay. Three separate days is
a standing problem; three runs in one afternoon is weather. The rate clause
is kept as well, for a slow rise that never clusters.

Both clauses are checked weekly by `.github/workflows/starvation.yml`, which
files an issue when either fires. A measurement nobody runs is an intention.

## What this measurement does not establish

- **One channel, not two.** The live tool reproduces an independently written
  ad-hoc count exactly (4/30, 5 occurrences, the same two days), which shows
  the implementation has no typo. It does **not** corroborate the definition:
  both use `cancelled` + zero steps on the same evidence, so they are one
  channel. If GitHub ever reports a never-scheduled job differently, both
  would miss it together.
- **The cause is unmeasured.** Every starved job is macos-15 and the obvious
  reading is hosted macOS capacity, but nothing here distinguishes that from
  a queue timeout, a concurrency limit or a repository-side cancellation. The
  threshold is deliberately set on observed frequency, which does not depend
  on knowing why.
- **Thirty runs spanning 22 days is a thin denominator for a rate**, and the
  merge pattern is bursty: five runs on 14 November, none for a fortnight.
  `CANNOT-JUDGE` exists in the tool for the case where too few runs are
  readable, and it is not a pass.
