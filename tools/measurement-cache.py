#!/usr/bin/env python3
"""A measurement cache keyed by what the measurement actually read.

Friction #16, `no-measurement-cache-keyed-by`. This repository re-runs a
measurement because nothing records which tree it was measured against: the
same oracle numbers are re-read across pull requests and the same emptiness
is re-verified by hand. The tree-hash primitive already exists --
`tree_sha256_of` at tools/fetch-test-data.sh:79 -- but it keys external
INPUT data. Nothing keys a measurement's VERDICT, so there is nothing for a
re-verification to address. This stores the verdict and keys it.

A record declares the repo paths its measurement reads. The key for a path
is `git rev-parse <commit>:<path>`, so git supplies a content id per path
and nothing new is hashed. A re-verification recomputes only the keys:

    HIT    every declared input resolves and every key matches the record
    MISS   every input resolves and at least one key differs
    STALE  at least one declared input does not resolve at that commit

STALE IS NEVER REPORTED AS HIT. A verdict that quietly outlives the evidence
it was taken from is the failure this exists to refuse, so an input that
cannot be resolved ends the check rather than being skipped.

GRANULARITY IS PER INPUT SET, NOT PER FILE, AND THAT IS MEASURED RATHER THAN
CHOSEN. tools/test-data.toml holds 17 independently-versioned input sets. The
TX-1 oracle reads the `[unicode-ucd]` pin and no other. Between #94
(`7a52ac1`, the anchor for the 13 November 2026 TX-1 figures) and
`origin/main` at `6e3bae0` that file's blob id moved twice
(a808541 -> d6c2e1f -> 952ff01) while the `[unicode-ucd]` span stayed byte
identical at sha256 742c3ff8. A whole-file key therefore reports MISS and
re-runs the oracle when nothing the oracle reads has changed. A declaration
may name a set inside a file as `<path>#<table>`, whose key is the sha256 of
that table's raw span -- header line through the line before the next
top-level table header. Raw bytes, so a reformatting counts as a change: this
errs towards MISS, never towards a false HIT.

`keyed_date` and `keyed_host` are when and where THE KEY SET was computed,
which is not when or where the measurement ran: a key set can be recorded for
an old measurement from its anchor commit, and this file does that for TX-1.
The measurement's own provenance stays with the measurement.

Usage:
    tools/measurement-cache.py --check [--commit REV] [--store FILE] [--id ID]
    tools/measurement-cache.py --record ID --commit REV --verdict-file FILE
                               [--store FILE]
    tools/measurement-cache.py --selftest

Exit status: 0 every record HIT; 1 at least one MISS and no STALE; 2 at
least one STALE; 3 the invocation or the store could not be read. The verdict
is also printed per record, because a checker that only exits 0 is a report
that cannot be read.
"""

import hashlib
import json
import os
import platform
import subprocess
import sys
import tempfile
import time

DEFAULT_STORE = "measurements/milestones/m0-starts/measurement-keys.json"

HIT, MISS, STALE = "HIT", "MISS", "STALE"


class Unresolvable(Exception):
    """A declared input does not exist at the commit being checked."""


def git(repo, *args):
    """git in `repo`, stdout as text. Raises Unresolvable on a non-zero rc."""
    p = subprocess.run(
        ("git", "-C", repo) + args,
        capture_output=True, text=True,
    )
    if p.returncode != 0:
        raise Unresolvable("git %s: %s" % (" ".join(args), p.stderr.strip()))
    return p.stdout


def set_span(text, table):
    """The raw span of TOML table `table`: its header line through the line
    before the next top-level header. None when the table is absent."""
    lines = text.split("\n")
    head = "[%s]" % table
    if head not in lines:
        return None
    i = lines.index(head)
    out = [lines[i]]
    # A SUBTABLE IS PART OF ITS PARENT SET. Ending the span at any line
    # starting with "[" would drop `[<table>.sub]` and `[[<table>]]` out of
    # the key, so a change inside one would report a FALSE HIT -- the one
    # direction this tool must never err in.
    # Each prefix is TERMINATED: a bare "[[%s" would also swallow
    # `[[alphabet]]` into `[alpha]`'s span. That errs towards MISS rather
    # than HIT, so it is safe, but it keys bytes the measurement never read.
    sub = "[%s." % table
    arrs = ("[[%s]]" % table, "[[%s." % table)
    for line in lines[i + 1:]:
        if line.startswith("[") and not (line.startswith(sub)
                                         or line.startswith(arrs)):
            break
        out.append(line)
    return "\n".join(out) + "\n"


def key_for(repo, commit, decl):
    """The content key for one declared input at `commit`.

    `path`         -> the blob or tree id git already stores for it
    `path#table`   -> sha256 of that table's raw span inside the file
    """
    if "#" in decl:
        path, table = decl.split("#", 1)
        text = git(repo, "show", "%s:%s" % (commit, path))
        span = set_span(text, table)
        if span is None:
            raise Unresolvable(
                "%s holds no [%s] table at %s" % (path, table, commit))
        return hashlib.sha256(span.encode("utf-8")).hexdigest()
    return git(repo, "rev-parse", "%s:%s" % (commit, decl)).strip()


def check_record(repo, rec, commit):
    """(verdict, [(decl, stored, found_or_reason)]) for one record."""
    rows, differs, stale = [], False, False
    for decl in sorted(rec.get("inputs", {})):
        stored = rec["inputs"][decl]
        try:
            found = key_for(repo, commit, decl)
        except Unresolvable as e:
            rows.append((decl, stored, "UNRESOLVABLE: %s" % e))
            stale = True
            continue
        rows.append((decl, stored, found))
        if found != stored:
            differs = True
    if stale:
        return STALE, rows
    if not rows:
        return STALE, rows
    return (MISS if differs else HIT), rows


def load(store):
    with open(store) as fh:
        return json.load(fh)


def save(store, data):
    with open(store, "w") as fh:
        json.dump(data, fh, indent=2, sort_keys=True)
        fh.write("\n")


def cmd_check(repo, store, commit, only):
    try:
        data = load(store)
    except (OSError, ValueError) as e:
        print("measurement-cache: cannot read %s: %s" % (store, e))
        return 3
    recs = [r for r in data.get("records", []) if not only or r.get("id") == only]
    if not recs:
        print("measurement-cache: no record to check in %s" % store)
        return 3
    try:
        resolved = git(repo, "rev-parse", commit).strip()
    except Unresolvable as e:
        # NOT a MISS. Exiting 1 here would report "the tree moved" for an
        # invocation that measured nothing at all.
        print("measurement-cache: %r is not a commit in this repository: %s"
              % (commit, e))
        return 3
    print("measurement-cache: %d record(s) against %s" % (len(recs), resolved[:12]))
    worst = HIT
    for rec in recs:
        verdict, rows = check_record(repo, rec, commit)
        print("\n  %-10s %s" % (verdict, rec.get("id", "?")))
        print("    measured at commit %s; key set computed %s on %s"
              % (str(rec.get("commit", "?"))[:12], rec.get("keyed_date", "?"),
                 rec.get("keyed_host", "?")))
        for decl, stored, found in rows:
            mark = "=" if stored == found else "!"
            # Printed whole, keys and reasons alike: a key is 40 or 64 hex
            # characters, and a check that cannot say WHY it refused is the
            # report this tool exists to replace.
            print("    %s %-40s %s" % (mark, decl, found))
            if stored != found:
                print("      stored %s" % str(stored)[:64])
        if verdict == STALE:
            worst = STALE
        elif verdict == MISS and worst != STALE:
            worst = MISS
    print("\nmeasurement-cache: %s" % worst)
    return {HIT: 0, MISS: 1, STALE: 2}[worst]


def cmd_record(repo, store, rec_id, commit, verdict_file):
    try:
        data = load(store)
    except (OSError, ValueError) as e:
        print("measurement-cache: cannot read %s: %s" % (store, e))
        return 3
    rec = next((r for r in data.get("records", []) if r.get("id") == rec_id), None)
    if rec is None:
        print("measurement-cache: no record declares id %r; add its `inputs` "
              "to %s first, because the input set is the measurement author's "
              "claim and not this tool's guess" % (rec_id, store))
        return 3
    with open(verdict_file) as fh:
        verdict = fh.read().strip()
    resolved = git(repo, "rev-parse", commit).strip()
    inputs = {}
    for decl in sorted(rec.get("inputs", {})):
        try:
            inputs[decl] = key_for(repo, commit, decl)
        except Unresolvable as e:
            print("measurement-cache: %s does not resolve at %s (%s); refusing "
                  "to record a key set with a hole in it" % (decl, resolved[:12], e))
            return 2
    rec["inputs"] = inputs
    rec["commit"] = resolved
    rec["verdict"] = verdict
    rec["keyed_date"] = time.strftime("%Y-%m-%d")
    rec["keyed_host"] = platform.node()
    save(store, data)
    print("measurement-cache: recorded %s at %s (%d input(s))"
          % (rec_id, resolved[:12], len(inputs)))
    return 0


# --- selftest -------------------------------------------------------------
#
# Every case runs against a real throwaway git repository and the real
# `git rev-parse`, because the thing under test is what git reports for a
# path at a commit. A selftest that stubbed git out would be testing this
# file's arithmetic and not the key.

_FAILED = 0


def case(name, got, want):
    global _FAILED
    ok = got == want
    if not ok:
        _FAILED += 1
    print("  %s %s" % ("PASS" if ok else "FAIL", name))
    if not ok:
        print("       got  %r" % (got,))
        print("       want %r" % (want,))


def _commit(repo, msg):
    git(repo, "add", "-A")
    git(repo, "-c", "user.email=selftest@izcal.invalid", "-c",
        "user.name=selftest", "commit", "-q", "-m", msg)
    return git(repo, "rev-parse", "HEAD").strip()


def selftest():
    repo = tempfile.mkdtemp(prefix="mcache-")
    git(repo, "init", "-q", "-b", "main")
    os.makedirs(os.path.join(repo, "src"))

    toml_a = "[alpha]\ncommit = \"aaa\"\nsha256 = \"111\"\n\n[beta]\ncommit = \"bbb\"\n"
    with open(os.path.join(repo, "data.toml"), "w") as fh:
        fh.write(toml_a)
    with open(os.path.join(repo, "src", "input.txt"), "w") as fh:
        fh.write("one\n")
    with open(os.path.join(repo, "src", "removed.txt"), "w") as fh:
        fh.write("here for now\n")
    c_base = _commit(repo, "base")

    # An UNRELATED set appended -- the [wycheproof] shape this row measured.
    with open(os.path.join(repo, "data.toml"), "w") as fh:
        fh.write(toml_a + "\n[gamma]\ncommit = \"ggg\"\n")
    c_append = _commit(repo, "append an unrelated set")

    # A change INSIDE the declared set.
    with open(os.path.join(repo, "data.toml"), "w") as fh:
        fh.write(toml_a.replace('sha256 = "111"', 'sha256 = "222"')
                 + "\n[gamma]\ncommit = \"ggg\"\n")
    c_inside = _commit(repo, "change the declared set itself")

    # The evidence disappears.
    os.unlink(os.path.join(repo, "src", "removed.txt"))
    c_gone = _commit(repo, "remove a declared input")

    def rec(inputs, at):
        return {"id": "t", "inputs": {d: key_for(repo, at, d) for d in inputs},
                "commit": at, "verdict": "v", "date": "d", "host": "h"}

    print("measurement-cache selftest")

    # 1. the plain pair
    r = rec(["src/input.txt"], c_base)
    case("an unchanged input is a HIT",
         check_record(repo, r, c_append)[0], HIT)

    r2 = rec(["data.toml"], c_base)
    case("a changed input is a MISS",
         check_record(repo, r2, c_append)[0], MISS)

    # 2. STALE, and it must not read as either of the other two
    r3 = rec(["src/removed.txt"], c_base)
    case("an input that no longer resolves is STALE",
         check_record(repo, r3, c_gone)[0], STALE)
    case("  and STALE is not reported as HIT",
         check_record(repo, r3, c_gone)[0] == HIT, False)

    # THE CASE THAT CATCHES A CHECKER WHICH FAILS OPEN, and the reason it is
    # here: the two cases above declare ONE input, so a checker that skips
    # what it cannot resolve still answers STALE for them -- via the
    # no-inputs-at-all branch, which is the right answer for the wrong
    # reason. A real record declares several (TX-1 declares four), so the
    # shape that matters is a record whose OTHER inputs still match. Skipping
    # the vanished one reports HIT, which is the verdict outliving its
    # evidence.
    r3b = rec(["src/input.txt", "src/removed.txt"], c_base)
    case("one vanished input makes the record STALE though the rest match",
         check_record(repo, r3b, c_gone)[0], STALE)

    # 3. THE LOAD-BEARING PAIR: per-set keying, with its own control.
    r4 = rec(["data.toml#alpha"], c_base)
    case("appending an unrelated set leaves the declared set a HIT",
         check_record(repo, r4, c_append)[0], HIT)
    case("  while the WHOLE FILE key MISSes over the same two commits",
         check_record(repo, rec(["data.toml"], c_base), c_append)[0], MISS)
    case("  and a change INSIDE the declared set is still a MISS",
         check_record(repo, r4, c_inside)[0], MISS)

    # 4. a set that is not in the file at all is STALE, not a silent HIT
    r5 = dict(r4)
    r5["inputs"] = {"data.toml#nosuch": "0" * 64}
    case("a declared set the file does not hold is STALE",
         check_record(repo, r5, c_append)[0], STALE)

    # 5. an empty declaration is STALE, never a vacuous HIT
    case("a record declaring no inputs is STALE, not a vacuous HIT",
         check_record(repo, {"id": "e", "inputs": {}}, c_base)[0], STALE)

    # 6. the span extractor, read directly
    span = set_span(toml_a, "alpha")
    case("a set's span stops before the next table header",
         span, "[alpha]\ncommit = \"aaa\"\nsha256 = \"111\"\n\n")
    case("  and an absent table has no span",
         set_span(toml_a, "nosuch"), None)

    # 7. A SUBTABLE BELONGS TO ITS PARENT SET. Ending a span at any "["
    # drops it out of the key, which is a FALSE HIT -- found by the project's
    # own review on the first commit of this file.
    toml_sub = "[alpha]\nk = 1\n\n[alpha.sub]\nk = 2\n\n[beta]\nk = 3\n"
    case("a subtable sits inside its parent set's span",
         "[alpha.sub]" in (set_span(toml_sub, "alpha") or ""), True)
    case("  and the neighbouring set does not",
         "[beta]" in (set_span(toml_sub, "alpha") or ""), False)

    with open(os.path.join(repo, "data2.toml"), "w") as fh:
        fh.write(toml_sub)
    c_sub0 = _commit(repo, "a file with a subtable")
    r6 = rec(["data2.toml#alpha"], c_sub0)
    with open(os.path.join(repo, "data2.toml"), "w") as fh:
        fh.write(toml_sub.replace("k = 2", "k = 99"))
    c_sub1 = _commit(repo, "change a value inside the subtable")
    case("a change inside a SUBTABLE of the declared set is a MISS",
         check_record(repo, r6, c_sub1)[0], MISS)
    with open(os.path.join(repo, "data2.toml"), "w") as fh:
        fh.write(toml_sub.replace("k = 3", "k = 777"))
    c_sub2 = _commit(repo, "change a neighbouring set instead")
    case("  while a change in a NEIGHBOURING set leaves it a HIT",
         check_record(repo, r6, c_sub2)[0], HIT)

    case("a longer set name is not swallowed by a shorter one's span",
         "[[alphabet]]" in (set_span(
             "[alpha]\nk = 1\n\n[[alphabet]]\nk = 2\n", "alpha") or ""),
         False)
    case("  and the shorter set's own array entry still is",
         "[[alpha]]" in (set_span(
             "[alpha]\nk = 1\n\n[[alpha]]\nk = 2\n", "alpha") or ""),
         True)

    # 8. AN INVOCATION ERROR IS NOT A VERDICT. Exiting 1 for a bad commit
    # would report "the tree moved" for a run that measured nothing.
    good = os.path.join(repo, "store.json")
    with open(good, "w") as fh:
        json.dump({"records": [rec(["src/input.txt"], c_base)]}, fh)
    case("a commit that does not exist exits 3, not MISS's 1",
         cmd_check(repo, good, "nosuchcommit", None), 3)
    bad = os.path.join(repo, "bad.json")
    with open(bad, "w") as fh:
        fh.write("{ not json")
    case("a malformed store exits 3, not MISS's 1",
         cmd_check(repo, bad, c_base, None), 3)
    case("  and a readable store at a real commit still exits 0",
         cmd_check(repo, good, c_base, None), 0)

    print("\n%d case(s) failed" % _FAILED)
    return 1 if _FAILED else 0


def main(argv):
    if "--selftest" in argv:
        return selftest()

    missing = []

    def opt(name, default=None):
        if name not in argv:
            return default
        i = argv.index(name) + 1
        # A missing value and a value that is really the NEXT FLAG are the
        # same mistake: `--record --store x` must not record a row called
        # "--store".
        if i >= len(argv) or argv[i].startswith("--"):
            missing.append(name)
            return default
        return argv[i]

    repo = git(".", "rev-parse", "--show-toplevel").strip()
    store = opt("--store") or os.path.join(repo, DEFAULT_STORE)
    commit = opt("--commit", "HEAD")

    if missing:
        print("measurement-cache: %s needs a value" % ", ".join(missing))
        return 3

    if "--record" in argv:
        rec_id = opt("--record")
        verdict_file = opt("--verdict-file")
        if not rec_id or not verdict_file:
            print(__doc__)
            return 3
        try:
            return cmd_record(repo, store, rec_id, commit, verdict_file)
        except (OSError, Unresolvable) as e:
            print("measurement-cache: %s" % e)
            return 3
    if "--check" in argv:
        return cmd_check(repo, store, commit, opt("--id"))
    print(__doc__)
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
