#!/usr/bin/env bash
# Izcal repository checks. One script for the git hooks and for CI, so both
# enforce the same rules (CONTRIBUTING.md, "Checks").
#
#   tools/checks.sh --staged             files staged for commit (pre-commit hook)
#   tools/checks.sh --range BASE HEAD    files changed in BASE..HEAD (pre-push, CI)
#
# Options: --review runs the AI code review (pre-commit does by default).
# Environment:
#   IZCAL_HOOKS_SKIP=check1,check2   skip named checks; the commit-msg hook
#                                    records them in a Hooks-Skipped trailer
#   IZCAL_REVIEW_MODEL=sonnet        model for the review (default sonnet)
#   IZCAL_REVIEW_MAX_LINES=4000      diff lines sent to the review
#
# Checks: conflict, size, binary, secrets, rustfmt, shellcheck, actionlint,
#         kanipkgs, gatecover, refusals, mutants, tokenaudit, mdlinks, revision,
#         anchors, provenance, security, graph, review.
# Bash 3.2 compatible (macOS /bin/bash).

set -u
MODE="" BASE="" HEAD="" REVIEW=0
while [ $# -gt 0 ]; do
  case "$1" in
    --staged) MODE=staged ;;
    --range) MODE=range; BASE=$2; HEAD=$3; shift 2 ;;
    --review) REVIEW=1 ;;
    *) echo "checks.sh: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$MODE" ] || { echo "usage: checks.sh --staged | --range BASE HEAD [--review]" >&2; exit 2; }

CHECKS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(git rev-parse --show-toplevel) || exit 2
cd "$ROOT" || exit 2
# An unresolvable range would yield an empty file list and a silent pass.
if [ "$MODE" = range ]; then
  for c in "$BASE" "$HEAD"; do
    git rev-parse -q --verify "$c^{commit}" >/dev/null || { echo "checks.sh: commit '$c' not found (fetch it, or check the range)" >&2; exit 2; }
  done
fi
SKIP=",${IZCAL_HOOKS_SKIP:-},"
MAX_BYTES=$((5 * 1024 * 1024))
FAILED="" WARNED=""
TMP=$(mktemp -d "${TMPDIR:-/tmp}/izcal-checks.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

if [ -t 1 ]; then RED=$'\e[31m' GRN=$'\e[32m' YEL=$'\e[33m' DIM=$'\e[2m' OFF=$'\e[0m'; else RED="" GRN="" YEL="" DIM="" OFF=""; fi
skipped() { case "$SKIP" in *",$1,"*) echo "${YEL}- $1: skipped (IZCAL_HOOKS_SKIP)${OFF}"; return 0 ;; esac; return 1; }
fail() { FAILED="$FAILED $1"; echo "${RED}x $1${OFF}"; }
warn() { WARNED="$WARNED $1"; echo "${YEL}! $1${OFF}"; }
ok() { echo "${GRN}ok${OFF} $1"; }
indent() { sed 's/^/    /'; }

# Submodule paths are gitlinks, not files.
SUBMODULES=$(git config -f .gitmodules --get-regexp '\.path$' 2>/dev/null | awk '{print $2}')
is_submodule() { for s in $SUBMODULES; do [ "$1" = "$s" ] && return 0; done; return 1; }

# Changed files (added, copied, modified, renamed), NUL-safe: reports have spaces.
list_files() {
  if [ "$MODE" = staged ]; then git diff --cached --name-only --diff-filter=ACMR -z
  else git diff --name-only --diff-filter=ACMR -z "$BASE" "$HEAD"; fi
}
FILES="$TMP/files"
: > "$FILES"
while IFS= read -r -d '' f; do is_submodule "$f" || printf '%s\n' "$f" >> "$FILES"; done < <(list_files)

# File content as committed (index for --staged), not the working tree, so a
# partially staged file is checked as it will be committed.
content() { if [ "$MODE" = staged ]; then git show ":$1"; else git show "$HEAD:$1"; fi; }
blob_size() { if [ "$MODE" = staged ]; then git cat-file -s ":$1"; else git cat-file -s "$HEAD:$1"; fi; }
exists_in_tree() {
  local p=$1
  if [ "$MODE" = staged ]; then git cat-file -e ":$p" 2>/dev/null || [ -n "$(git ls-files -- "$p/" | head -1)" ] || is_submodule "$p"
  else git cat-file -e "$HEAD:$p" 2>/dev/null; fi
}
diff_text() { if [ "$MODE" = staged ]; then git diff --cached "$@"; else git diff "$BASE" "$HEAD" "$@"; fi; }
files_matching() { grep -E "$1" "$FILES" || true; }

n=$(wc -l < "$FILES" | tr -d ' ')
echo "${DIM}izcal checks: $MODE, $n file(s)${OFF}"

# --- conflict: leftover merge-conflict markers --------------------------------
if ! skipped conflict; then
  bad=""
  while IFS= read -r f; do
    content "$f" | grep -qE '^(<<<<<<<|>>>>>>>) ' && bad="$bad
$f"
  done < "$FILES"
  if [ -n "$bad" ]; then fail conflict; echo "    merge-conflict markers in:$bad" | indent; else ok conflict; fi
fi

# --- size: nothing over 5 MB (archives belong in releases) -------------------
if ! skipped size; then
  bad=""
  while IFS= read -r f; do
    s=$(blob_size "$f" 2>/dev/null || echo 0)
    [ "$s" -gt "$MAX_BYTES" ] && bad="$bad
$f ($((s / 1048576)) MB)"
  done < "$FILES"
  if [ -n "$bad" ]; then fail size; printf '    files over 5 MB:%s\n    publish them as release assets instead (CONTRIBUTING.md)\n' "$bad"; else ok size; fi
fi

# --- binary: build outputs and archives --------------------------------------
if ! skipped binary; then
  bad=$(files_matching '\.(a|lib|o|obj|exe|dll|so|dylib|pdb|gz|xz|zst|tar|zip|7z)$')
  if [ -n "$bad" ]; then fail binary; echo "$bad" | indent; else ok binary; fi
fi

# --- secrets: gitleaks, or a regex fallback ----------------------------------
if ! skipped secrets; then
  if command -v gitleaks >/dev/null; then
    if [ "$MODE" = staged ]; then
      out=$(gitleaks git --pre-commit --staged --redact --no-banner -v . 2>&1); rc=$?
    else
      out=$(gitleaks git --log-opts="$BASE..$HEAD" --redact --no-banner -v . 2>&1); rc=$?
    fi
    if [ $rc -eq 0 ]; then ok "secrets (gitleaks)"; else fail secrets; echo "$out" | grep -vE '^\s*$' | indent; fi
  else
    pat='(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|xox[baprs]-[A-Za-z0-9-]{10,}|sk-(ant-)?[A-Za-z0-9_-]{30,})'
    # Report where, never what: the matched text would leak into logs.
    hits=$(diff_text -U0 | grep -E '^(\+\+\+ |\+)' | PAT="$pat" awk '/^\+\+\+ / {f=substr($0,7); next} $0 ~ ENVIRON["PAT"] {print f ": added line matches a credential pattern (redacted)"}' | sort -u)
    if [ -n "$hits" ]; then fail secrets; echo "$hits" | indent; else ok "secrets (regex fallback; install gitleaks for full rules)"; fi
  fi
fi

# --- rustfmt: per file, with its crate's edition and rustfmt config ----------
# Runs from the file's directory, so rustup honours that crate's
# rust-toolchain.toml.
nearest() { # nearest file named $2 (or $3) from dir $1 up to the repo root
  local d=$1
  while :; do
    [ -f "$d/$2" ] && { echo "$d/$2"; return; }
    [ -n "${3:-}" ] && [ -f "$d/$3" ] && { echo "$d/$3"; return; }
    [ "$d" = "." ] || [ "$d" = "/" ] && return
    d=$(dirname "$d")
  done
}
if ! skipped rustfmt; then
  rs=$(files_matching '\.rs$' | grep -v '/third_party/' || true)
  if [ -z "$rs" ]; then ok "rustfmt (no Rust files)"
  elif ! command -v rustfmt >/dev/null; then warn "rustfmt not installed"
  else
    bad=""
    while IFS= read -r f; do
      dir=$(dirname "$f")
      manifest=$(nearest "$dir" Cargo.toml)
      ed=$( [ -n "$manifest" ] && sed -n 's/^edition *= *"\([0-9]*\)".*/\1/p' "$manifest" | head -1 )
      # edition.workspace = true (the standard's form, CS-ST-9) resolves
      # against the root manifest's [workspace.package] edition.
      if [ -z "$ed" ] && [ -n "$manifest" ] && grep -q '^edition\.workspace' "$manifest"; then
        ed=$(sed -n '/^\[workspace\.package\]/,/^\[/ s/^edition *= *"\([0-9]*\)".*/\1/p' "$ROOT/Cargo.toml" | head -1)
      fi
      cfg=$(nearest "$dir" rustfmt.toml .rustfmt.toml)
      args="--check --edition ${ed:-2021}"
      [ -n "$cfg" ] && args="$args --config-path $ROOT/$cfg"
      # shellcheck disable=SC2086 # args is a flag list
      # On stdin, rustfmt --check prints the diff but still exits 0, so a
      # diff in the output is the failure signal too.
      out=$(content "$f" | (cd "$dir" && rustfmt $args) 2>&1); rc=$?
      if [ $rc -ne 0 ] || printf '%s' "$out" | grep -q '^Diff in'; then
        bad="$bad
$f"
        echo "$out" | head -20 > "$TMP/rustfmt.$(echo "$f" | tr '/ ' '__')"
      fi
    done <<< "$rs"
    if [ -n "$bad" ]; then fail rustfmt; echo "    not formatted (run rustfmt):$bad" | indent; cat "$TMP"/rustfmt.* 2>/dev/null | head -30 | indent; else ok rustfmt; fi
  fi
fi

# --- shellcheck: warnings and errors ------------------------------------------
if ! skipped shellcheck; then
  # logs*/ folders hold scripts exactly as they ran in M0: records, not code.
  sh=$(files_matching '\.(sh|bash)$|^\.githooks/[^/.]+$' | grep -vE '(^|/)logs[^/]*/' || true)
  if [ -z "$sh" ]; then ok "shellcheck (no shell scripts)"
  elif ! command -v shellcheck >/dev/null; then warn "shellcheck not installed"
  else
    bad=""
    while IFS= read -r f; do
      out=$(content "$f" | shellcheck -S warning -s bash - 2>&1) || bad="$bad
== $f
$out"
    done <<< "$sh"
    if [ -n "$bad" ]; then fail shellcheck; echo "$bad" | head -60 | indent; else ok shellcheck; fi
  fi
fi

# --- actionlint: GitHub workflows ---------------------------------------------
if ! skipped actionlint; then
  wf=$(files_matching '^\.github/workflows/.*\.ya?ml$' || true)
  if [ -z "$wf" ]; then ok "actionlint (no workflows)"
  elif ! command -v actionlint >/dev/null; then warn "actionlint not installed"
  else
    bad=""
    while IFS= read -r f; do
      out=$(content "$f" | actionlint -stdin-filename "$f" - 2>&1) || bad="$bad
$out"
    done <<< "$wf"
    if [ -n "$bad" ]; then fail actionlint; echo "$bad" | head -40 | indent; else ok actionlint; fi
  fi
fi

# --- kanipkgs: the Kani matrix lists the packages kani.sh runs ---------------
# checks.yml's kani matrix and tools/kani.sh's default list are two copies
# of the same set, and the failure is silent in the direction that matters:
# a package added only to the script is never run in CI, so verification
# coverage shrinks with every check still green. Compare them.
if ! skipped kanipkgs; then
  wf=.github/workflows/checks.yml
  sh=tools/kani.sh
  if [ ! -f "$wf" ] || [ ! -f "$sh" ]; then
    ok "kanipkgs (no workflow or script)"
  else
    # the matrix's `- hg-…` entries, in order
    from_wf=$(sed -n '/^  kani:/,/^  [a-z]/p' "$wf" | sed -n 's/^          - \(hg-[A-Za-z0-9_-]*\)$/\1/p' | sort -u)
    # the script's default list, from its KANI_PACKAGES fallback
    # shellcheck disable=SC2016 # a sed script: ${…} must not expand here
    from_sh=$(sed -n 's/^packages=${KANI_PACKAGES:-"\(.*\)"}$/\1/p' "$sh" | tr ' ' '\n' | sed '/^$/d' | sort -u)
    if [ -z "$from_wf" ] || [ -z "$from_sh" ]; then
      fail kanipkgs
      echo "could not read both package lists (workflow: $(echo "$from_wf" | tr '\n' ' '); script: $(echo "$from_sh" | tr '\n' ' '))" | indent
    elif [ "$from_wf" != "$from_sh" ]; then
      fail kanipkgs
      echo "the kani matrix and tools/kani.sh disagree:" | indent
      diff <(echo "$from_wf") <(echo "$from_sh") | sed 's/^</  only in the workflow: /;s/^>/  only in kani.sh: /' | indent
    else
      ok "kanipkgs ($(echo "$from_sh" | wc -l | tr -d ' ') packages)"
    fi
  fi
fi

# --- gatecover: the `gate` job covers every fast job in the workflow ---------
# The gating decision of 3 December 2026 made one job, `gate`, the required
# context standing for the
# fast checks, so branch protection no longer names them one by one. That moves
# the list into checks.yml -- and makes a new job's omission silent in the
# direction that matters: a fast job left out of `gate`'s `needs` still runs,
# still goes red, and still cannot block a merge. That is the under-reporting
# the decision set out to end, so compare the two lists on every commit.
#
# A job that should NOT gate belongs in ADVISORY below, which is a deliberate
# edit to this file rather than an omission in a YAML list.
if ! skipped gatecover; then
  wf=.github/workflows/checks.yml
  if [ ! -f "$wf" ]; then
    ok "gatecover (no workflow)"
  else
    # kani and miri are advisory by the decision; the rest are the gate's own
    # scaffolding or already required contexts in their own right.
    ADVISORY="checks clippy kani miri gate advisory-alarm"
    # every job key in the workflow
    all_jobs=$(sed -n '/^jobs:$/,$p' "$wf" | sed -n 's/^  \([a-z0-9][a-z0-9-]*\):$/\1/p' | sort -u)
    # what the gate claims to cover
    from_gate=$(sed -n '/^  gate:$/,/^  [a-z0-9-]*:$/p' "$wf" | sed -n 's/^      - \([a-z0-9][a-z0-9-]*\)$/\1/p' | sort -u)
    # what it should cover: every job that is not advisory
    expected=$(for j in $all_jobs; do
                 keep=1
                 for a in $ADVISORY; do [ "$j" = "$a" ] && keep=0; done
                 [ "$keep" = 1 ] && echo "$j"
               done | sort -u)
    if [ -z "$all_jobs" ] || [ -z "$from_gate" ]; then
      fail gatecover
      echo "could not read both lists (jobs: $(echo "$all_jobs" | tr '\n' ' '); gate needs: $(echo "$from_gate" | tr '\n' ' '))" | indent
    elif [ "$from_gate" != "$expected" ]; then
      fail gatecover
      echo "the gate job and the workflow's jobs disagree:" | indent
      diff <(echo "$expected") <(echo "$from_gate") \
        | sed 's/^</  runs but does not gate (add to gate.needs, or to ADVISORY in checks.sh): /;s/^>/  gated but no such job: /' | indent
    else
      ok "gatecover ($(echo "$from_gate" | wc -l | tr -d ' ') fast jobs gated)"
    fi
  fi
fi

# --- wptcachekey: the WPT archive cache keys on wpt-css2's own pin -----------
# friction #623. The wpt-css2 cache entry exists because codeload 429s on the
# whole web-platform-tests tarball, and friction #16 is the defect it must not
# bring back: a key computed from the whole of tools/test-data.toml evicts this
# ~100 MB archive whenever any other set is edited, forcing a fresh fetch of
# the largest archive on GitHub for a change that never touched it. So the step
# `wpt-css2-pin` reads THIS set's own commit and refuses an empty one -- a
# silently-constant key is the failure that stays green while serving a stale
# archive for ever.
#
# THIS CHECK DOES NOT READ THE WORKFLOW AS YAML. Three earlier rounds of it did,
# lifting the step's `run:` block with awk, and thirteen defects came out of
# that one decision -- keys that pass while never hitting, reds about a cargo
# cache in another job, controls that stopped applying when the key was quoted,
# and a lifter that `run: |-` made step over the real block and EXECUTE the
# cargo one. Every one was a consequence of interpreting a moving file with a
# line matcher, so the interpretation is gone.
#
# Instead: tools/wpt-css2-cache.frozen holds the two blocks verbatim, and this
# check asserts those exact lines occur exactly ONCE in the workflow. Any edit
# to them -- right or wrong -- turns it red with one message, because this
# check cannot tell a good change from a bad one and should not pretend to. A
# false red here is the intended question: change the frozen copy with it.
# The stored copy of the step's script is then RUN against four fixtures, so
# the frozen text is not merely identical but still does its job.
#
# WHAT THIS CHECK DOES NOT JUDGE, and does not pretend to. It does not judge a
# change made in BOTH the workflow and this frozen copy -- which is the natural
# answer to its own red message -- so a key moved to github.run_id, to
# hashFiles() or to a literal in both files passes; the message names #623 and
# #16 because a human has to make that call. It does not judge a field added
# AFTER the block at the step's own indent (`if: false`,
# `continue-on-error: true`, or a `restore-keys:` that joins the same `with:`
# map), nor a second actions/cache step on the same path placed after it.
# A BLANK LINE DOES NOT END A YAML MAPPING: the blank the frozen copy ends with
# makes a field inserted directly UNDER the `key:` line red, and that is all it
# does -- it is not a bound on the step, and an earlier version of this comment's
# commit message said it was. Those edits are deliberate and are the operator's
# to accept; this check guards the two blocks against drift, not the reviewer
# against a decision.
if ! skipped wptcachekey; then
  wf=.github/workflows/checks.yml
  toml=tools/test-data.toml
  frozen=tools/wpt-css2-cache.frozen
  if [ ! -f "$wf" ]; then
    ok "wptcachekey (no workflow)"
  else
    bad=""
    # A MISSING FROZEN COPY IS NOT A REASON TO PASS. These two used to share
    # the "nothing to check" branch with a missing workflow, so deleting or
    # renaming the file this check compares the workflow against turned the
    # check green -- a false green reachable with `git rm`, which disables the
    # whole guard and reports that all is well. With the workflow present,
    # both must be here or this check cannot speak.
    [ -f "$frozen" ] || bad="$frozen is missing while $wf is here, and it is the copy this check compares the workflow against -- without it nothing is guarded. Restore it from the wpt-css2-pin step and the actions/cache step in $wf, or remove those blocks and this check together."
    [ -f "$toml" ] || bad="$bad${bad:+
}$toml is missing while $wf is here, and the stored step reads it, so the fixtures cannot run."
    if [ -z "$bad" ]; then
    hits=$(awk '
      NR == FNR { want[FNR] = $0; n = FNR; next }
                { line[FNR] = $0 }
      END {
        for (i = 1; i + n - 1 <= FNR; i++) {
          same = 1
          for (j = 1; j <= n; j++) if (line[i + j - 1] != want[j]) { same = 0; break }
          if (same) hits++
        }
        print hits + 0
      }' "$frozen" "$wf")
    if [ "$hits" != 1 ]; then
      bad="the cache key of the wpt archive was changed: $frozen's lines occur $hits times in $wf, want exactly 1. Read friction #623 and #16 -- a constant key serves a stale archive for ever, and a whole-file or per-run key downloads ~100 MB every run -- then change $frozen with it."
    else
      tmp=$(mktemp -d) || tmp=./.wptcachekey.$$
      mkdir -p "$tmp"
      sed -n '/^        run: |$/,/^$/p' "$frozen" | sed '1d; s/^          //; /^$/d' > "$tmp/step.sh"
      step=$(cd "$tmp" && pwd)/step.sh
      if [ ! -s "$step" ] || ! grep -q 'wpt-css2' "$step"; then
        bad="the stored step script came out empty from $frozen, so the fixtures below would prove nothing"
      else
        run_step() {  # $1 = fixture dir; prints the commit, returns the script's own status
          ( cd "$1" && : > out && GITHUB_OUTPUT=out sh "$step" >log 2>&1 )
          rc=$?
          sed -n 's/^commit=//p' "$1/out"
          return $rc
        }
        want=$(sed -n '/^\[wpt-css2\]$/,/^\[/ s/^[[:space:]]*commit[[:space:]]*=[[:space:]]*"\([0-9a-f][0-9a-f]*\)".*/\1/p' "$toml" | head -1)
        # (a) the stored step and sed agree on the real file
        mkdir -p "$tmp/real/tools" && cp "$toml" "$tmp/real/tools/test-data.toml"
        got=$(run_step "$tmp/real"); rc=$?
        { [ "$got" = "$want" ] && [ "$rc" = 0 ]; } || bad="$bad${bad:+
}on the real $toml the stored step gave '$got' and exited $rc; sed reads '$want'"
        # (b) no commit: it must print NOTHING *and* exit non-zero. Printing
        #     nothing is not enough -- a guard that echoes its error and drops
        #     the `exit 1` lets the job carry on with a constant key.
        mkdir -p "$tmp/nocommit/tools"
        sed '/^\[wpt-css2\]$/,/^\[/ s/^\([[:space:]]*commit[[:space:]]*=\)/#\1/' "$toml" > "$tmp/nocommit/tools/test-data.toml"
        got=$(run_step "$tmp/nocommit"); rc=$?
        { [ -z "$got" ] && [ "$rc" != 0 ]; } || bad="$bad${bad:+
}with [wpt-css2]'s commit commented out the stored step gave '$got' and exited $rc; it must print nothing AND fail"
        # (c) friction #16: another set's edit must not move this key
        mkdir -p "$tmp/other/tools"
        { printf '[zzz-probe-before]\ncommit = "%s"\n\n' 0000000000000000000000000000000000000000
          cat "$toml"
          printf '\n[zzz-probe-after]\ncommit = "%s"\n' 1111111111111111111111111111111111111111
        } > "$tmp/other/tools/test-data.toml"
        [ "$(run_step "$tmp/other")" = "$want" ] || bad="$bad${bad:+
}another set's commit changed this key -- it is keyed on the file, not on [wpt-css2] (friction #16)"
        # (d) and this set's own edit must
        mkdir -p "$tmp/moved/tools"
        sed "s/$want/2222222222222222222222222222222222222222/" "$toml" > "$tmp/moved/tools/test-data.toml"
        [ "$(run_step "$tmp/moved")" != "$want" ] || bad="$bad${bad:+
}[wpt-css2]'s own commit changed and the key did not -- the key is constant"
      fi
      rm -rf "$tmp"
      fi
    fi
    if [ -n "$bad" ]; then
      fail wptcachekey
      echo "$bad" | indent
    else
      ok "wptcachekey (the frozen blocks occur once, and the stored step keys on ${want%"${want#????????}"}... and fails on an empty pin)"
    fi
  fi
fi


# --- refusals: the code the compiler must refuse, still refused ---------------
# `hg-heap`'s soundness rests on what its types make unsayable (JS-D18,
# CS-TY-10): a `Gc` cannot cross a GC point, a `Root` cannot leave its
# scope, nothing of one agent heap can be used with another's mutator, and
# no host function can reach a mutator, so script cannot re-enter. None of
# that is a runtime check, so no test can observe it; the only evidence is
# that the compiler refuses the code. The failure is silent in the
# direction that matters — a variance or signature change that quietly
# makes one of them legal breaks no test — so the refusals are checked
# here (tools/refusals.sh; CS-D3 criteria 1 and 4, and the four cross-heap
# cases).
if ! skipped refusals; then
  if [ ! -x tools/refusals.sh ]; then
    ok "refusals (no script)"
  elif ! command -v cargo > /dev/null 2>&1; then
    warn refusals
    echo "cargo is not in PATH, so the refusals were not checked" | indent
  else
    if out=$(tools/refusals.sh "$TMP/refusals" 2>&1); then
      ok "refusals ($(printf '%s' "$out" | tail -1))"
    else
      fail refusals
      printf '%s\n' "$out" | awk 'NR==1 || /FAIL/ || /refusals.sh/ || /did not behave/' | head -30 | indent
    fi
  fi
fi

# --- mutants: JS-10 (b)'s variants of each planted bug, still caught ----------
# The refusals above are JS-10 (a): one planted case per class. (b) asks
# for at least 20 mutation variants of each, because a mechanism can
# catch the one spelling a case uses and miss the family — which is what
# happened to H-3's lint, caught by the first variant written for it.
# `tools/mutants.py` generates the variants from the axes the classes
# turn on and `tools/mutants.sh` compiles each with its twin.
#
# The full set is 166 variants (18 s); outside CI this runs the thinner
# `--sample` set, one variant per axis value (6 s), because the gate runs
# on every commit and the covering array's value is in CI.
if ! skipped mutants; then
  if [ ! -x tools/mutants.sh ]; then
    ok "mutants (no script)"
  elif ! command -v cargo > /dev/null 2>&1; then
    warn mutants
    echo "cargo is not in PATH, so the planted-bug variants were not checked" | indent
  else
    mset=--sample
    [ -n "${CI:-}" ] && mset=""
    if out=$(tools/mutants.sh "$TMP/mutants" $mset 2>&1); then
      ok "mutants ($(printf '%s' "$out" | tail -1))"
    else
      fail mutants
      printf '%s\n' "$out" | awk 'NR==1 || /FAIL/ || /mutants\.(sh|py)/ || /did not behave/' | head -30 | indent
    fi
  fi
fi

# --- tokenaudit: the script token guards every path to user code --------------
# CS-D3 criterion 2. Each `runtime` declaration in hg-js-ops/ops/*.hgop
# says whether it `call_user`s, and hg-opgen gives a `&mut ScriptToken` to
# exactly those; a drift either way means an operation can run user code
# with nothing marking the re-entry, or the operation facts understate what
# it does. Both are silent today: the code compiles and every test passes.
if ! skipped tokenaudit; then
  if [ ! -f tools/token-audit.py ]; then
    ok "tokenaudit (no script)"
  elif ! command -v python3 > /dev/null 2>&1; then
    warn tokenaudit
    echo "python3 is not in PATH, so the script token's reach was not checked" | indent
  else
    if out=$(python3 tools/token-audit.py . 2>&1); then
      ok "tokenaudit ($(printf '%s' "$out" | sed 's/^token-audit.py: //' | tail -1))"
    else
      fail tokenaudit
      printf '%s\n' "$out" | head -20 | indent
    fi
  fi
fi

# --- mdlinks: relative links in Markdown resolve -------------------------------
if ! skipped mdlinks; then
  md=$(files_matching '\.md$' || true)
  if [ -z "$md" ]; then ok "mdlinks (no Markdown)"
  else
    bad=""
    while IFS= read -r f; do
      dir=$(dirname "$f")
      # [text](target) with a relative target; drop #anchors, <>, %20.
      targets=$(content "$f" | python3 -c '
import re, sys, urllib.parse
text = sys.stdin.read()
text = re.sub(r"```.*?```", "", text, flags=re.S)  # ignore fenced code
text = re.sub(r"`[^`\n]*`", "", text)              # and inline code
for m in re.finditer(r"\]\(\s*(<[^>]+>|[^)\s]+)", text):
    t = m.group(1).strip("<>")
    if re.match(r"^([a-z][a-z0-9+.-]*:|#|/)", t, re.I):
        continue
    t = urllib.parse.unquote(t.split("#", 1)[0])
    if t:
        print(t)
')
      [ -n "$targets" ] || continue
      while IFS= read -r t; do
        p=$(python3 -c 'import os,sys; print(os.path.normpath(os.path.join(sys.argv[1], sys.argv[2])))' "$dir" "$t")
        exists_in_tree "$p" || bad="$bad
$f -> $t"
      done <<< "$targets"
    done <<< "$md"
    if [ -n "$bad" ]; then fail mdlinks; echo "    broken relative links:$bad" | indent; else ok mdlinks; fi
  fi
fi

# --- revision: a changed spec records a revision ------------------------------
# The frozen specs keep a revision log in their header. A content change must
# add or edit a "*Revision" or "Status:" line (CONTRIBUTING.md, "Specs").
if ! skipped revision; then
  bad=""
  for spec in "reports/HGBA 2 browser architecture spec.md" "reports/Future software browser engine.md" "reports/HGBA Stage 1 architecture design.md"; do
    grep -qxF "$spec" "$FILES" || continue
    diff_text -U0 -- "$spec" | grep -E '^\+' | grep -v '^+++' | grep -qE '^\+\*?(\*\*)?(Revision|Status)|Status: draft|frozen at' || bad="$bad
$spec"
  done
  if [ -n "$bad" ]; then fail revision; echo "    spec changed without a revision line:$bad" | indent; else ok revision; fi
fi

# --- anchors: a cited branch name carries a permanent anchor -------------------
# A branch name is not an anchor. Branches merge and are deleted -- this repo
# sets delete_branch_on_merge -- so "measured on branch `x/y`" names a ref the
# reader cannot resolve, and the evidence behind it becomes an assertion.
# Measured 15 November 2026: all 14 branch names then cited across the corpus
# had already stopped resolving, three of them in milestone measurement
# records, and one had been deleted hours earlier by a branch sweep that had
# correctly verified the branch's CONTENT was on main and never checked
# whether a document cited its NAME.
# So a line naming a branch must also carry a permanent anchor on the same
# line: a PR reference (#123) or a commit sha (7-40 hex in backticks). `main`
# is exempt: it is a protected branch that cannot be force-pushed or deleted.
# The ellipsis below is a LITERAL U+2026, not an escape: POSIX ERE has no \x,
# so '\xe2\x80\xa6' would match the text 'xe2x80xa6' and flag the placeholder.
if ! skipped anchors; then
  bad=""
  while IFS= read -r f; do
    case "$f" in reports/*.md|research_notes/*.md|measurements/*.md) ;; *) continue ;; esac
    [ -f "$f" ] || continue
    # Lines naming a branch, excluding a placeholder (an ellipsis or a glob)
    # and excluding `main`, which cannot be deleted.
    hits=$(grep -nE 'branch `[^`]+`' "$f" \
           | grep -vE 'branch `(main|[^`]*[.][.][.][^`]*|[^`]*…[^`]*|[^`]*[*][^`]*)`' \
           | grep -vE '#[0-9]+|`[0-9a-f]{7,40}`') || true
    if [ -n "$hits" ]; then bad="$bad
$f:
$(echo "$hits" | sed 's/^/  /')"; fi
  done < "$FILES"
  if [ -n "$bad" ]; then
    fail anchors
    echo "    a cited branch name needs a permanent anchor (#PR or \`sha\`) on the same line:$bad" | indent
  else ok anchors; fi
fi

# --- provenance: no code from other browsers (Stage 1 design D-S10) ----------
# Flags added lines in code files that carry another browser project's
# copyright or license header. Docs may cite them, so only code is checked.
if ! skipped provenance; then
  code=$(files_matching '\.(rs|cc|cpp|c|h|hpp|mm|m|py|js|ts|gn|gni|idl|webidl|sh)$' | grep -v '/third_party/' || true)
  bad=""
  if [ -n "$code" ]; then
    printf '%s\n' "$code" | tr '\n' '\0' > "$TMP/prov_paths"
    # The [o]/[P] brackets keep this line from matching its own pattern.
    pat='C[o]pyright.{0,40}(Chromium Authors|V8 project authors|Servo Project Developers|M[o]zilla Foundation|Apple Inc|Google (Inc|LLC)|KDE|SerenityOS|Ladybird)|M[o]zilla Public License|S[P]DX-License-Identifier: *(MPL|GPL|LGPL|AGPL)'
    if [ "$MODE" = staged ]; then xargs -0 git diff --cached -U0 -- < "$TMP/prov_paths" > "$TMP/prov.diff"
    else xargs -0 git diff -U0 "$BASE" "$HEAD" -- < "$TMP/prov_paths" > "$TMP/prov.diff"; fi
    bad=$(PAT="$pat" awk '/^\+\+\+ / {f=substr($0,7); next} /^\+/ && $0 ~ ENVIRON["PAT"] {print f ": " substr($0,2,100)}' "$TMP/prov.diff")
  fi
  if [ -n "$bad" ]; then fail provenance; echo "    code with another browser project's copyright or license (D-S10):"; echo "$bad" | indent | indent; else ok provenance; fi
fi

# --- security: known-dangerous patterns, workflows and dependencies ---------
# Four deterministic parts, each on what this change adds:
#   (1) Rust `unsafe` blocks and impls need a `// SAFETY:` comment just above
#       them, saying why the invariants hold: in the three lines before, or
#       anywhere in the comment block that ends on the line before. Standalone
#       probe crates under research_notes/ (their own Cargo.toml `[workspace]`,
#       outside Izcal's workspace and never shipped) are exempt: they are
#       black-box measurements of raw OS calls, and every commit that added
#       one recorded the skip and its reason;
#   (2) risky patterns: TLS verification turned off, a download piped into a
#       shell, world-writable permissions;
#   (3) GitHub workflows pass zizmor (unpinned actions, credential
#       persistence, cache poisoning, template injection);
#   (4) a changed Cargo.lock has no known advisory (cargo-deny, RustSec),
#       and outside the archived m0 spikes every shipped crate is
#       available under MIT (cargo-deny licenses, HGBA-2 M-1 part 1).
if ! skipped security; then
  sec_bad=""
  rs=$(files_matching '\.rs$' | grep -v '/third_party/' || true)
  # Drop standalone probe crates: a .rs file under research_notes/ whose
  # nearest Cargo.toml, read at the commit being checked, has a [workspace]
  # table.
  if [ -n "$rs" ]; then
    kept=""
    while IFS= read -r f; do
      case "$f" in
        research_notes/*)
          d=$(dirname "$f"); probe=0
          while [ "$d" != "research_notes" ] && [ "$d" != "." ]; do
            if [ "$MODE" = staged ]; then toml=$(git show ":$d/Cargo.toml" 2>/dev/null)
            else toml=$(git show "$HEAD:$d/Cargo.toml" 2>/dev/null); fi
            if [ -n "$toml" ]; then
              printf '%s\n' "$toml" | grep -q '^\[workspace\]' && probe=1
              break
            fi
            d=$(dirname "$d")
          done
          [ "$probe" = 1 ] && continue ;;
      esac
      kept="$kept$f
"
    done <<EOF_RS
$rs
EOF_RS
    rs=$(printf '%s' "$kept" | sed '/^$/d')
  fi
  if [ -n "$rs" ]; then
    printf '%s\n' "$rs" | tr '\n' '\0' > "$TMP/sec_rs"
    if [ "$MODE" = staged ]; then xargs -0 git diff --cached -U3 -- < "$TMP/sec_rs" > "$TMP/sec_rs.diff"
    else xargs -0 git diff -U3 "$BASE" "$HEAD" -- < "$TMP/sec_rs" > "$TMP/sec_rs.diff"; fi
    # Added lines with `unsafe {` or `unsafe impl`, with no SAFETY: comment
    # in the three lines before them (added or context), nor in the comment
    # block ending on the line before. A block that starts above the diff's
    # context is not seen, so such a hit is a false alarm to fix by moving
    # the SAFETY: line down, never a pass.
    unsafe_hits=$(awk '
      /^\+\+\+ / {f=substr($0,7); split("", prev); inc=0; blk=0; next}
      /^@@/ {split("", prev); inc=0; blk=0; next}
      /^[ +]/ {
        line=substr($0,2)
        if ($0 ~ /^\+/ && line ~ /unsafe[ \t]*(\{|impl)/ && line !~ /^[ \t]*\/\//) {
          ok=0; for (i=1;i<=3;i++) if (prev[i] ~ /SAFETY:/) ok=1
          if (line ~ /SAFETY:/) ok=1
          if (inc && blk) ok=1
          if (!ok) print f ": unsafe without a SAFETY: comment: " substr(line,1,80)
        }
        if (line ~ /^[ \t]*\/\//) { if (!inc) blk=0; inc=1; if (line ~ /SAFETY:/) blk=1 }
        else { inc=0; blk=0 }
        prev[3]=prev[2]; prev[2]=prev[1]; prev[1]=line
      }' "$TMP/sec_rs.diff")
    [ -n "$unsafe_hits" ] && sec_bad="$sec_bad
$unsafe_hits"
  fi
  risky_files=$(files_matching '\.(rs|cc|cpp|h|py|sh|bash|ya?ml|toml|js|ts|bat|ps1)$|^\.githooks/' | grep -v '/third_party/' | grep -v '^tools/checks\.sh$' || true)
  if [ -n "$risky_files" ]; then
    printf '%s\n' "$risky_files" | tr '\n' '\0' > "$TMP/sec_risky"
    if [ "$MODE" = staged ]; then xargs -0 git diff --cached -U0 -- < "$TMP/sec_risky" > "$TMP/sec_risky.diff"
    else xargs -0 git diff -U0 "$BASE" "$HEAD" -- < "$TMP/sec_risky" > "$TMP/sec_risky.diff"; fi
    # The [x] brackets keep this file from matching its own patterns.
    # Passed through the environment, not awk -v: -v would process the
    # backslash escapes and silently change the pattern. POSIX awk has no \b.
    rpat='d[a]nger_accept_invalid_(certs|hostnames)|d[a]ngerous_configuration|I[n]secureSkipVerify|v[e]rify *= *False|N[O]DE_TLS_REJECT_UNAUTHORIZED *= *0|G[I]T_SSL_NO_VERIFY|(c[u]rl|w[g]et)[^|#]*[|] *(sudo +)?(ba|z)?sh( |;|$)|(ba|z)?s[h] +<[(] *(c[u]rl|w[g]et)|c[h]mod +(-R +)?(0?777|a[+]w)|--[i]nsecure( |$)'
    risky_hits=$(RPAT="$rpat" awk '/^\+\+\+ / {f=substr($0,7); next} /^\+/ && $0 ~ ENVIRON["RPAT"] {print f ": risky pattern: " substr($0,2,90)}' "$TMP/sec_risky.diff")
    [ -n "$risky_hits" ] && sec_bad="$sec_bad
$risky_hits"
  fi
  sec_warn=""
  wf=$(files_matching '^\.github/workflows/.*\.ya?ml$' || true)
  if [ -n "$wf" ]; then
    if command -v zizmor >/dev/null; then
      while IFS= read -r f; do
        content "$f" > "$TMP/zz.yml"
        zout=$(zizmor --offline --min-severity medium --no-progress --format plain "$TMP/zz.yml" 2>&1) || sec_bad="$sec_bad
== zizmor: $f
$(printf '%s\n' "$zout" | grep -E '^(error|warning)\[|^ *--> |\^' | sed "s|$TMP/zz.yml|$f|" | head -20)"
      done <<< "$wf"
    else sec_warn="$sec_warn zizmor"; fi
  fi
  locks=$(files_matching '(^|/)Cargo\.lock$' | grep -v '/third_party/' || true)
  if [ -n "$locks" ]; then
    if command -v cargo-deny >/dev/null; then
      while IFS= read -r lock; do
        dir=$(dirname "$lock")
        # --config goes before `check`: cargo-deny 0.20 rejects it after
        # (exit 2, "unexpected argument"), whatever `check --help` suggests.
        if ! dout=$(cd "$dir" && cargo-deny --log-level error --config "$CHECKS_DIR/deny.toml" check advisories 2>&1); then
          if printf '%s' "$dout" | grep -qiE 'failed to (fetch|open)|network|could not resolve|unable to (fetch|load)'; then
            sec_warn="$sec_warn cargo-deny(no advisory database: offline?)"
          else
            sec_bad="$sec_bad
== cargo-deny advisories: $lock
$(printf '%s\n' "$dout" | grep -E '^(error|warning)\[|ID:|Crate:|Title:|^ +[a-z_-]+ [0-9.]+' | head -20)"
          fi
        fi
        # The archived m0 spikes (HGBA-2 2.3.0) keep their historical
        # dependencies. Research measurement crates are probes, never
        # shipped, so their dependencies are outside the MIT-only rule
        # (HGBA-2 2.3.2 covers shipped dependencies). Test-only crates
        # may carry any licence, so dev-dependencies are left out of
        # this run only.
        case "$dir" in m0|m0/*|research_notes|research_notes/*) continue ;; esac
        if ! lout=$(cd "$dir" && cargo-deny --log-level error --exclude-dev --config "$CHECKS_DIR/deny.toml" check licenses 2>&1); then
          sec_bad="$sec_bad
== cargo-deny licenses (MIT only): $lock
$(printf '%s\n' "$lout" | grep -E '^[0-9]+ │ license = |^ +├ [A-Za-z0-9_-]+ v[0-9]' | sed -e 's/^[0-9]* │ /    /' -e 's/^ *├ /    crate: /' | head -20)"
        fi
      done <<< "$locks"
    else sec_warn="$sec_warn cargo-deny"; fi
  fi
  if [ -n "$sec_bad" ]; then
    fail security; echo "$sec_bad" | sed '/^$/d' | indent
    echo "    fix it, or skip with IZCAL_HOOKS_SKIP=security and say why in the commit body" | indent
  else ok security; fi
  [ -n "$sec_warn" ] && warn "security: not checked (tool missing or offline):$sec_warn"
fi

# --- graph: the crate-graph lint (hg-graph-lint) ----------------------------
# Stage 1 2.2's crate rules, Q-CS-1 (only the simulation and replay
# binaries link hg-substrate-sim) and the coding standard's A.6 graph
# checks, on cargo metadata for Linux, macOS and Windows. The tree being
# checked (the index for --staged, HEAD for --range) is exported to a
# temporary directory first, so a partially staged change is linted as it
# will be committed. Runs always with --range (CI; A.5 "always", 60 s T0
# budget), and with --staged when a manifest, the lockfile, a file the
# lint reads, or Rust code changed. Without ast-grep the code-level half
# (crate-root forbid(unsafe_code), inventory reasons, the crypto check)
# is skipped with a warning; CI installs it.
if ! skipped graph; then
  # The last three patterns are 8.1a's `started` clauses: the oracle job
  # lives in the workflow, and the review and interlock documents live
  # outside `crates`. Without them a change that deleted a claimed
  # track's review would not run this check at all.
  graph_files=$(files_matching '(^|/)Cargo\.(toml|lock)$|^tools/(tiers|graph-rules)\.toml$|^unsafe-inventory\.toml$|^\.cargo/config\.toml$|^crates/.*\.rs$|^\.github/workflows/checks\.yml$|^research_notes/[A-Z]+-M0 design review/|^measurements/milestones/m0-starts/' || true)
  if [ "$MODE" = staged ] && [ -z "$graph_files" ]; then ok "graph (no manifest, gate-file or Rust changes)"
  elif ! command -v cargo >/dev/null; then warn "graph: cargo not installed"
  else
    tree="$TMP/graph-tree"
    mkdir -p "$tree"
    graph_paths=""
    # `.github`, `research_notes` and `measurements` are here for 8.1a's
    # `started` clauses 3, 4 and 5, whose artefacts are a workflow job
    # and two documents. The lint is given a tree, so what it cannot see
    # it reports as missing.
    for p in Cargo.toml Cargo.lock crates tools unsafe-inventory.toml .cargo \
             .github research_notes measurements; do
      if [ "$MODE" = staged ]; then [ -n "$(git ls-files -- "$p" | head -1)" ] && graph_paths="$graph_paths $p"
      else git cat-file -e "$HEAD:$p" 2>/dev/null && graph_paths="$graph_paths $p"; fi
    done
    # shellcheck disable=SC2086 # graph_paths is a list of fixed names
    if [ "$MODE" = staged ]; then git ls-files -z -- $graph_paths | xargs -0 git checkout-index --prefix="$tree/" --
    else git archive "$HEAD" -- $graph_paths | tar -x -C "$tree"; fi
    code_flag=""
    command -v ast-grep >/dev/null || { code_flag="--no-code-checks"; warn "graph: ast-grep not installed; code-level checks skipped"; }
    start=$(date +%s)
    # The lint is built from the working tree's hg-graph-lint, and lints
    # the exported tree.
    # shellcheck disable=SC2086 # code_flag is empty or one flag
    gout=$(cargo run -q --locked -p hg-graph-lint -- --root "$tree" --locked $code_flag 2>&1); grc=$?
    secs=$(( $(date +%s) - start ))
    if [ $grc -eq 0 ]; then ok "graph (${secs}s)"
    else
      fail "graph"
      printf '%s\n' "$gout" | head -40 | indent
      echo "    see tools/graph-rules.toml and tools/tiers.toml; a rule or tier change is a gate change (CS-GA-1)" | indent
    fi
  fi
fi

# --- review: AI code review of the diff (code only) ---------------------------
# Blocks only on a high-severity finding. If the reviewer cannot run (no CLI,
# no network, timeout), it warns and lets the commit through: an outage must
# not stop work, and CI re-runs the deterministic checks anyway.
if [ "$REVIEW" = 1 ] && ! skipped review; then
  code=$(files_matching '\.(rs|cc|cpp|h|hpp|py|sh|bash|toml|ya?ml|gn|gni|js|ts)$|^\.githooks/' | grep -v '/third_party/' || true)
  if [ -z "$code" ]; then ok "review (no code changes)"
  elif ! command -v claude >/dev/null; then warn "review: claude CLI not found"
  else
    max=${IZCAL_REVIEW_MAX_LINES:-4000}
    # NUL-separated pathspecs for the code files only.
    printf '%s\n' "$code" | tr '\n' '\0' > "$TMP/paths"
    if [ "$MODE" = staged ]; then xargs -0 git diff --cached -U5 -- < "$TMP/paths" > "$TMP/diff"
    else xargs -0 git diff -U5 "$BASE" "$HEAD" -- < "$TMP/paths" > "$TMP/diff"; fi
    total=$(wc -l < "$TMP/diff" | tr -d ' ')
    head -n "$max" "$TMP/diff" > "$TMP/diff.cut"
    note=""; [ "$total" -gt "$max" ] && note="The diff was cut to its first $max of $total lines; say so if that hides context you need."
    schema='{"type":"object","properties":{"verdict":{"enum":["pass","warn","block"]},"findings":{"type":"array","items":{"type":"object","properties":{"severity":{"enum":["high","medium","low"]},"file":{"type":"string"},"line":{"type":"integer"},"issue":{"type":"string"}},"required":["severity","file","issue"]}}},"required":["verdict","findings"]}'
    prompt="You are reviewing a staged change to Izcal, a Rust browser engine built from the ground up (HGBA-2 2.3.0: the engine is Izcal's own — no V8, no fork). The unified diff is on stdin. Report only real defects: correctness bugs, memory or thread safety (unsafe, the cage rules H-1/H-2, the token-cell discipline CS-V8-1, SAFETY arguments), security, broken builds or CI, security defects (for Izcal: unvalidated data crossing a process or IPC boundary, a capability or handle passed further than needed, ambient authority in a sandboxed process, untrusted input parsed in a privileged process, cross-site data reaching one process (HGBA-2 P1, I-1, I-2), secrets or credentials logged or exported, missing consent or origin checks on inspection, automation or agent surfaces (B9, B10), weak or hand-rolled cryptography, unsafe Rust whose SAFETY argument does not hold, injection into shells, SQL or HTML), violations of the project's written rules, and code that appears copied, ported or translated from another browser engine (Servo, Chromium/Blink, WebKit, Gecko/Firefox, Ladybird), which is forbidden by Stage 1 design D-S10 and is always high severity. You may read files in the repository for context: CONTRIBUTING.md, the specs in reports/ (HGBA-2 targets such as S-4a/S-4c, the Stage 1 design's crate rules G1-G9). Do not report style or formatting (other checks cover those) or speculation. Severity high = would ship a bug or break the build; medium = likely bug; low = minor. verdict: block if any high finding, warn if any medium, else pass. Keep each issue to one or two sentences. $note"
    start=$(date +%s)
    if command -v timeout >/dev/null; then TO="timeout 300"; elif command -v gtimeout >/dev/null; then TO="gtimeout 300"; else TO=""; fi
    # shellcheck disable=SC2086 # TO is a command prefix
    $TO claude -p --model "${IZCAL_REVIEW_MODEL:-sonnet}" --tools "Read,Grep,Glob" --allowedTools "Read,Grep,Glob" \
      --output-format json --json-schema "$schema" "$prompt" < "$TMP/diff.cut" > "$TMP/review.json" 2> "$TMP/review.err"
    rc=$?
    secs=$(( $(date +%s) - start ))
    verdict=$(python3 - "$TMP/review.json" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
res = d[-1] if isinstance(d, list) else d
out = res.get("structured_output")
if not isinstance(out, dict) or res.get("is_error"):
    sys.exit(1)
print(out["verdict"], f"{res.get('total_cost_usd', 0):.3f}")
for f in out.get("findings", []):
    loc = f["file"] + (f":{f['line']}" if f.get("line") else "")
    print(f"  [{f['severity']}] {loc}: {f['issue']}")
PY
)
    if [ $rc -ne 0 ] || [ -z "$verdict" ]; then
      warn "review could not run (exit $rc after ${secs}s); not blocking"
      head -5 "$TMP/review.err" | indent
    else
      head=$(echo "$verdict" | head -1); v=${head%% *}; cost=${head##* }
      body=$(echo "$verdict" | tail -n +2)
      label="review ($total diff lines, ${secs}s, \$$cost)"
      case "$v" in
        block) fail "$label: high-severity findings"; echo "$body" | indent
               echo "    fix them, or skip with IZCAL_HOOKS_SKIP=review and say why in the commit body" | indent ;;
        warn)  warn "$label: findings to consider"; echo "$body" | indent ;;
        *)     ok "$label"; [ -n "$body" ] && echo "$body" | indent ;;
      esac
    fi
  fi
fi

if [ -n "$FAILED" ]; then
  echo "${RED}checks failed:${FAILED}${OFF}"
  echo "${DIM}skip a check only with a reason: IZCAL_HOOKS_SKIP=<name> git commit ... (recorded in the commit)${OFF}"
  exit 1
fi
[ -n "$WARNED" ] && echo "${YEL}warnings:${WARNED}${OFF}"
exit 0
