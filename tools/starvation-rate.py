#!/usr/bin/env python3
"""Count runner starvation on main, and say whether the retry threshold is met.

A STARVED job is one the runner never scheduled: GitHub reports
`conclusion == "cancelled"` with an empty step list. It is not a failure.
Nothing was measured, which is why `gate` reports it as NEVER REPORTED rather
than as a verdict -- but since `gate` needs every fast job, a starved fast job
now BLOCKS a merge, where before it only went red in a context nothing
required. That widened the blast radius of macos-15 capacity from one required
context to three, and the owner's decision of 3 December 2026 was to absorb
that and COUNT it, with the retry committed in advance at a stated threshold.
This script is the counting. The threshold is below, and
measurements/ci/2026-12-04-runner-starvation.md holds the baseline it was set
from.

THE THRESHOLD IS ON DISTINCT DAYS, NOT OCCURRENCES, and that is the whole
design. In the 30-run baseline, three of the four starved runs fell on one day
inside four and a half hours. A threshold counting occurrences would have fired
on a single afternoon of GitHub capacity trouble -- which is precisely the case
absorbing handles well, and precisely the case a retry would paper over. Three
separate days is a standing problem; three runs in one afternoon is weather.

Three outcomes, kept apart on purpose:

    BELOW        exit 0   absorb: re-run the starved job
    MET          exit 1   build the retry; the trigger has fired
    CANNOT-JUDGE exit 2   not enough readable runs to say either way

A run whose jobs cannot be read is counted in NEITHER the numerator nor the
denominator. Scoring it clean is how a rate flatters itself, and scoring it
starved is how a rate panics.

Usage:
    tools/starvation-rate.py                  measure against the GitHub API
    tools/starvation-rate.py --from-file F    read a captured/fixture JSON
    tools/starvation-rate.py --selftest       planted cases, no network
"""

import argparse
import datetime
import json
import subprocess
import sys

REPO = "Rorqualx/izcal"
WORKFLOW = "checks.yml"

# --- the threshold, committed in advance (owner's decision, 3 Dec 2026) -------
RATE_RUNS = 30      # trailing push runs on main examined for the rate clause
RATE_TRIGGER = 5    # starved runs out of RATE_RUNS that fire it (baseline: 4)
DAYS_WINDOW = 14    # days in the persistence clause's window
DAYS_TRIGGER = 3    # distinct UTC days with any starvation that fire it
# A readable denominator below this cannot support the rate clause at all.
MIN_READABLE = 15


def _api(path):
    r = subprocess.run(["gh", "api", path], capture_output=True, text=True)
    if r.returncode != 0:
        return None, (r.stderr.strip().split("\n") or [""])[0]
    try:
        return json.loads(r.stdout), None
    except ValueError as e:
        return None, "unparseable response: %s" % e


def collect_from_api(limit):
    """-> {"runs": [{"created_at","head_sha","jobs":[...] or None}]}"""
    runs, err = _api("repos/%s/actions/workflows/%s/runs"
                     "?branch=main&event=push&per_page=%d" % (REPO, WORKFLOW, limit))
    if runs is None:
        raise SystemExit("starvation-rate: could not list runs: %s" % err)
    out = []
    for r in runs.get("workflow_runs", []):
        jobs, err = _api("repos/%s/actions/runs/%d/jobs?per_page=100" % (REPO, r["id"]))
        out.append({
            "created_at": r["created_at"],
            "head_sha": r["head_sha"],
            # None means UNREADABLE -- distinct from an empty list
            "jobs": None if jobs is None else jobs.get("jobs", []),
            "error": err,
        })
    return {"runs": out}


def starved_jobs(jobs):
    return sorted(j["name"] for j in jobs
                  if j.get("conclusion") == "cancelled" and not (j.get("steps") or []))


def evaluate(data, now):
    runs = data.get("runs", [])
    readable, unreadable = [], 0
    for r in runs:
        if r.get("jobs") is None:
            unreadable += 1
        else:
            readable.append(r)

    starved_runs, occurrences, days = 0, {}, set()
    rows = []
    for r in readable:
        st = starved_jobs(r["jobs"])
        if st:
            starved_runs += 1
            days.add(r["created_at"][:10])
            for n in st:
                occurrences[n] = occurrences.get(n, 0) + 1
        rows.append((r["created_at"], r["head_sha"][:9], st))

    cutoff = (now - datetime.timedelta(days=DAYS_WINDOW)).strftime("%Y-%m-%d")
    recent_days = sorted(d for d in days if d >= cutoff)

    rate_met = starved_runs >= RATE_TRIGGER
    days_met = len(recent_days) >= DAYS_TRIGGER
    judgeable = len(readable) >= MIN_READABLE

    return {
        "rows": rows,
        "readable": len(readable),
        "unreadable": unreadable,
        "starved_runs": starved_runs,
        "occurrences": occurrences,
        "days": sorted(days),
        "recent_days": recent_days,
        "cutoff": cutoff,
        "rate_met": rate_met,
        "days_met": days_met,
        # A met clause is a verdict even on a short sample: it cannot be
        # un-fired by having looked at fewer runs. Only BELOW needs the
        # denominator, because "no trigger seen" in 3 runs says nothing.
        "verdict": "MET" if (rate_met or days_met)
                   else ("BELOW" if judgeable else "CANNOT-JUDGE"),
    }


def report(v, verbose=True):
    if verbose:
        for created, sha, st in v["rows"]:
            print("  %-20s %-10s %s" % (created[:16], sha, ",".join(st) if st else "-"))
        print()
    print("readable push runs        : %d" % v["readable"])
    print("unreadable (excluded)     : %d" % v["unreadable"])
    print("runs with starvation      : %d  (trigger: >= %d of %d)"
          % (v["starved_runs"], RATE_TRIGGER, RATE_RUNS))
    print("distinct days, all        : %s" % (", ".join(v["days"]) or "none"))
    print("distinct days since %s: %s  (trigger: >= %d)"
          % (v["cutoff"], ", ".join(v["recent_days"]) or "none", DAYS_TRIGGER))
    if v["occurrences"]:
        print("occurrences by job        :")
        for n, c in sorted(v["occurrences"].items(), key=lambda kv: (-kv[1], kv[0])):
            print("   %-26s %d" % (n, c))
    print()
    which = [c for c, m in (("rate", v["rate_met"]), ("persistence", v["days_met"])) if m]
    if v["verdict"] == "MET":
        print("THRESHOLD MET (%s) -- build the retry. The owner's decision of "
              "3 December 2026 committed to it at this point." % ", ".join(which))
    elif v["verdict"] == "BELOW":
        print("BELOW THRESHOLD -- absorb: re-run the starved job and leave the "
              "retry unbuilt. Neither clause has fired.")
    else:
        print("CANNOT JUDGE -- only %d readable runs, fewer than the %d the rate "
              "clause needs. This is not a pass: nothing was established."
              % (v["readable"], MIN_READABLE))
    return {"BELOW": 0, "MET": 1, "CANNOT-JUDGE": 2}[v["verdict"]]


# --- selftest: every case must be able to produce the answer that refutes ----
def _run(jobs_per_run, base_day="2026-12-04", step_days=1):
    """jobs_per_run: list of lists of starved job names (None = unreadable run)"""
    d0 = datetime.date.fromisoformat(base_day)
    runs = []
    for i, st in enumerate(jobs_per_run):
        day = (d0 - datetime.timedelta(days=i * step_days)).isoformat()
        if st is None:
            runs.append({"created_at": day + "T12:00:00Z", "head_sha": "u" * 40, "jobs": None})
            continue
        jobs = [{"name": "test (ubuntu-24.04)", "conclusion": "success",
                 "steps": [{"name": "s"}]}]
        jobs += [{"name": n, "conclusion": "cancelled", "steps": []} for n in st]
        runs.append({"created_at": day + "T12:00:00Z", "head_sha": "%040d" % i, "jobs": jobs})
    return {"runs": runs}


def selftest():
    now = datetime.datetime(2026, 12, 4)
    fails = []

    def ck(name, got, want):
        ok = got == want
        print("  %-62s %s (%s)" % (name, "ok" if ok else "FAILED", got))
        if not ok:
            fails.append("%s: got %s want %s" % (name, got, want))

    # 1. the real baseline shape: 4 starved runs, 2 distinct days, 1 recent
    base = _run([[]] * 26 + [["raster-ref (macos-15)"]] * 3 + [["test (macos-15)"]],
                step_days=1)
    ck("baseline-like sample is BELOW", evaluate(base, now)["verdict"], "BELOW")

    # 2. POLARITY: the rate clause must be able to fire
    rate = _run([[]] * 25 + [["raster-ref (macos-15)"]] * 5, step_days=1)
    v = evaluate(rate, now)
    ck("5 starved runs fires the rate clause", v["verdict"], "MET")
    ck("  and names rate as the reason", v["rate_met"], True)

    # 3. POLARITY: the persistence clause must be able to fire on its own
    #    3 separate days inside the window, only 3 starved runs (rate not met)
    days = _run([["test (macos-15)"], [], ["test (macos-15)"], [], ["test (macos-15)"]]
                + [[]] * 25, step_days=1)
    v = evaluate(days, now)
    ck("3 distinct recent days fires persistence", v["days_met"], True)
    ck("  with the rate clause NOT met", v["rate_met"], False)
    ck("  verdict is MET on persistence alone", v["verdict"], "MET")

    # 4. the clustering case the threshold exists to NOT fire on:
    #    4 starved runs all on ONE day
    burst = _run([["raster-ref (macos-15)"]] * 4 + [[]] * 26, step_days=0)
    v = evaluate(burst, now)
    ck("4 starved runs on ONE day does not fire persistence", v["days_met"], False)
    ck("  and 4 is under the rate trigger, so BELOW", v["verdict"], "BELOW")

    # 5. old starvation must fall out of the persistence window
    old = _run([[]] * 3 + [["test (macos-15)"]] * 3, base_day="2026-10-01", step_days=1)
    ck("starvation older than the window is not recent",
       evaluate(old, now)["recent_days"], [])

    # 6. CANNOT-JUDGE: too few readable runs, and unreadable ones excluded
    thin = _run([None] * 20 + [[]] * 3)
    v = evaluate(thin, now)
    ck("20 unreadable + 3 readable is CANNOT-JUDGE", v["verdict"], "CANNOT-JUDGE")
    ck("  unreadable counted in neither side", (v["readable"], v["unreadable"]), (3, 20))

    # 7. a met clause still fires on a short sample -- it cannot be unfired
    #    by looking at fewer runs
    thin_met = _run([["a (macos-15)"], [], ["a (macos-15)"], [], ["a (macos-15)"]])
    ck("a fired clause outranks a thin denominator",
       evaluate(thin_met, now)["verdict"], "MET")

    # 8. a cancelled job WITH steps ran and was cancelled: not starvation
    withsteps = {"runs": [{"created_at": "2026-12-04T12:00:00Z", "head_sha": "0" * 40,
                           "jobs": [{"name": "test (macos-15)", "conclusion": "cancelled",
                                     "steps": [{"name": "Run tests"}]}]}] }
    ck("cancelled WITH steps is not starvation",
       evaluate(withsteps, now)["starved_runs"], 0)

    print()
    if fails:
        print("SELFTEST FAILED:")
        for f in fails:
            print("   " + f)
        return 1
    print("selftest: all cases ok, and both clauses were shown able to fire")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--from-file")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("--now", help="YYYY-MM-DD, for deterministic runs")
    a = ap.parse_args()

    if a.selftest:
        return selftest()

    now = (datetime.datetime.strptime(a.now, "%Y-%m-%d") if a.now
           else datetime.datetime.utcnow())
    if a.from_file:
        with open(a.from_file) as fh:
            data = json.load(fh)
    else:
        data = collect_from_api(RATE_RUNS)
    print("starvation on %s main, %s, as at %s"
          % (REPO, WORKFLOW, now.strftime("%Y-%m-%d")))
    print()
    return report(evaluate(data, now), verbose=not a.quiet)


if __name__ == "__main__":
    sys.exit(main())
