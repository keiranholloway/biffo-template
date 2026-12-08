#!/usr/bin/env sh
#
# Proves py-dependency-audit.sh (#1673) distinguishes "this PR's diff
# introduced or upgraded to a vulnerable package version" from "an advisory
# was published against a version already sitting on the base branch,
# unrelated to this diff" -- rather than reporting an identical red for both.
#
# The real incident this guards against: PYSEC-2026-3721 was published
# against pip 26.1.2 on 2026-08-21 and turned the Python lane red on PRs
# #1669/#1670, neither of which touched uv.lock or any Python dependency --
# dev's own lockfile was already on that exact pip version, green, the same
# morning before the advisory existed. Case 1 below reconstructs exactly that
# shape: base and PR both pinned at the flagged version, PR diff untouched.
#
# Builds a real, tiny, throwaway git repo under mktemp (never under /tmp as
# a full worktree copy -- this is a from-scratch repo with a handful of
# files, not a copy of this repository's own object store) with a base
# branch and a PR-head state, and stubs `uv` on PATH so `uv run pip-audit -f
# json` returns a canned finding without any network access or real
# environment. `jq`, `git` and `awk` are used for real -- they are exactly
# what the target script itself depends on, so stubbing them would test
# nothing.
#
# Run: sh scripts/py-dependency-audit-classification.test.sh

set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
TARGET="$SCRIPT_DIR/py-dependency-audit.sh"

REPO_DIR=$(mktemp -d)
STUB_DIR=$(mktemp -d)
OUT_FILE=$(mktemp)
trap 'rm -rf "$REPO_DIR" "$STUB_DIR"; rm -f "$OUT_FILE"' EXIT

FAILURES=0

# --- uv stub -------------------------------------------------------------
# Implements only what the workspace path of the target script calls: `uv
# run pip-audit -f json`. Prints whatever JSON the current scenario staged
# at $STUB_DIR/pip-audit-output.json. Any other invocation is a test bug --
# fail loudly rather than silently returning nothing.
cat > "$STUB_DIR/uv" <<'STUB'
#!/usr/bin/env sh
if [ "$1" = "run" ] && [ "$2" = "pip-audit" ]; then
  # A crash scenario: nothing on stdout, a fatal error on stderr, the shell's
  # status for a process killed by SIGSEGV -- what pip-audit did on CPython
  # 3.15 (biffo-plugin-marketing#218).
  if [ -n "${PIPAUDIT_STUB_CRASH:-}" ]; then
    echo "Fatal Python error: Segmentation fault" >&2
    exit 139
  fi
  cat "$PIPAUDIT_STUB_OUTPUT"
  exit 0
fi
echo "uv stub: unexpected invocation: $*" >&2
exit 99
STUB
chmod +x "$STUB_DIR/uv"

# --- repo scaffolding ------------------------------------------------------
# One workspace-level uv.lock so discovery finds exactly one tree, matching
# the real incident (the workspace/root lockfile, not a vendored one).
_write_lock() {
  # $1 = destination file, $2 = package name, $3 = version
  cat > "$1" <<LOCK
version = 1
requires-python = ">=3.13"

[[package]]
name = "$2"
version = "$3"
source = { registry = "https://pypi.org/simple" }
LOCK
}

_write_lock_two() {
  # $1 = destination file, $2/$3 = first package name/version,
  # $4/$5 = second package name/version. Used only by the mixed-tree case.
  cat > "$1" <<LOCK
version = 1
requires-python = ">=3.13"

[[package]]
name = "$2"
version = "$3"
source = { registry = "https://pypi.org/simple" }

[[package]]
name = "$4"
version = "$5"
source = { registry = "https://pypi.org/simple" }
LOCK
}

_init_repo() {
  # $1 = base package version (what "dev" / origin/<base> holds)
  # $2 = head package version (what the PR branch under test holds)
  # $3 = package name (default "pip")
  base_version=$1
  head_version=$2
  pkg=${3:-pip}

  rm -rf "$REPO_DIR"
  mkdir -p "$REPO_DIR"
  ( cd "$REPO_DIR" \
    && git init -q -b trunk \
    && git config user.email test@example.com \
    && git config user.name "Test" )

  _write_lock "$REPO_DIR/uv.lock" "$pkg" "$base_version"
  ( cd "$REPO_DIR" && git add -A && git commit -q -m base )
  # A literal branch named "origin/<base>" -- git tolerates slashes in
  # branch names, so this resolves via `git show origin/<base>:<path>`
  # exactly like a real remote-tracking ref would, with no remote required.
  ( cd "$REPO_DIR" && git branch -q "origin/dev" )

  if [ "$head_version" != "$base_version" ]; then
    _write_lock "$REPO_DIR/uv.lock" "$pkg" "$head_version"
    ( cd "$REPO_DIR" && git add -A && git commit -q -m "pr change" )
  fi
}

# --- pip-audit output staging ---------------------------------------------
_stage_finding() {
  # $1 = package name, $2 = version pip-audit reports as installed/flagged
  pkg=$1
  version=$2
  cat > "$STUB_DIR/pip-audit-output.json" <<JSON
{"dependencies": [{"name": "$pkg", "version": "$version", "vulns": [{"id": "PYSEC-2026-3721", "fix_versions": ["26.2.1"]}]}]}
JSON
}

_stage_clean() {
  cat > "$STUB_DIR/pip-audit-output.json" <<'JSON'
{"dependencies": [{"name": "pip", "version": "26.2.1", "vulns": []}]}
JSON
}

# --- runner ----------------------------------------------------------------
_run() {
  # Runs the target script with GITHUB_BASE_REF set from $1 (empty string
  # means unset -- a push/workflow_dispatch/merge_group context), cwd inside
  # the synthetic repo, uv stubbed, PATH otherwise untouched (jq/git/awk are
  # the real system tools, same as production).
  base_ref=$1
  (
    cd "$REPO_DIR" || exit 97
    PATH="$STUB_DIR:$PATH"
    export PATH
    PIPAUDIT_STUB_OUTPUT="$STUB_DIR/pip-audit-output.json"
    export PIPAUDIT_STUB_OUTPUT
    if [ -n "$base_ref" ]; then
      GITHUB_BASE_REF="$base_ref"
      export GITHUB_BASE_REF
    else
      unset GITHUB_BASE_REF
    fi
    sh "$TARGET"
  ) >"$OUT_FILE" 2>&1
  LAST_RC=$?
}

_assert_exit() {
  name=$1
  expected=$2
  if [ "$LAST_RC" -eq "$expected" ]; then
    echo "PASS: $name (exit $LAST_RC)"
  else
    echo "FAIL: $name -- expected exit $expected, got $LAST_RC"
    echo "--- output ---"
    cat "$OUT_FILE"
    echo "--------------"
    FAILURES=$((FAILURES + 1))
  fi
}

_assert_output_contains() {
  name=$1
  needle=$2
  if grep -qF "$needle" "$OUT_FILE"; then
    echo "PASS: $name mentions '$needle'"
  else
    echo "FAIL: $name -- expected output to mention '$needle'"
    echo "--- output ---"
    cat "$OUT_FILE"
    echo "--------------"
    FAILURES=$((FAILURES + 1))
  fi
}

_assert_output_not_contains() {
  name=$1
  needle=$2
  if grep -qF "$needle" "$OUT_FILE"; then
    echo "FAIL: $name -- expected output NOT to mention '$needle'"
    echo "--- output ---"
    cat "$OUT_FILE"
    echo "--------------"
    FAILURES=$((FAILURES + 1))
  else
    echo "PASS: $name does not mention '$needle'"
  fi
}

# ============================================================================
# Case table (must-NOT-block first, then must-block), each run against the
# real target script -- not a reimplementation of its logic.
# ============================================================================

# 1. PRE-EXISTING, PR context, package UNCHANGED from base (the PYSEC-2026-3721
#    / PR #1669 / #1670 shape: same version on both sides of the diff). Must
#    NOT block, and must say so as pre-existing rather than a flat red.
_init_repo "26.1.2" "26.1.2" pip
_stage_finding pip 26.1.2
_run dev
_assert_exit "pre-existing, version unchanged by diff" 0
_assert_output_contains "pre-existing case names it as pre-existing" "pre-existing"
_assert_output_contains "pre-existing case cites #1673" "#1673"
_assert_output_contains "pre-existing per-finding line (PR wording)" "pre-existing, not introduced by this diff"
_assert_output_contains "pre-existing summary line (PR wording)" "all pre-existing on origin/dev and unrelated to this diff"

# 2. INTRODUCED via upgrade: base had a clean version, this diff's uv.lock
#    moved it to the flagged version. Must block.
_init_repo "26.0.0" "26.1.2" pip
_stage_finding pip 26.1.2
_run dev
_assert_exit "introduced by upgrade" 1
_assert_output_contains "introduced per-finding line (PR wording)" "upgraded to this version by this diff"
_assert_output_contains "introduced summary line (PR wording)" "1 vulnerability(ies) introduced or upgraded by this diff"

# 3. INTRODUCED via new dependency: base's lockfile has no such package at
#    all; this diff added it at an already-vulnerable version. Must block.
_init_repo "0.0.0" "0.0.0" some-other-package
_write_lock "$REPO_DIR/uv.lock" "cryptography" "49.0.0"
( cd "$REPO_DIR" && git add -A && git commit -q -m "add new dependency" )
_stage_finding cryptography 49.0.0
_run dev
_assert_exit "introduced via brand-new dependency" 1
_assert_output_contains "new-dependency case names it as introduced" "introduced"

# 4. Non-PR context (push to the integration branch itself, or
#    workflow_dispatch/merge_group -- GITHUB_BASE_REF unset). No diff exists
#    to attribute the finding to, so the classification must NOT apply: any
#    finding blocks, exactly as before this fix. This is deliberately the
#    SAME lockfile shape as case 1 (unchanged version) to prove the
#    difference in outcome is driven by PR-context alone, matching #1671
#    (dev's own red had to be fixed, not reclassified away).
_init_repo "26.1.2" "26.1.2" pip
_stage_finding pip 26.1.2
_run ""
_assert_exit "no PR context -- always blocks" 1
_assert_output_contains "no PR context per-finding line" "pip@26.1.2 has an advisory — no base-branch comparison applies to this event"
_assert_output_contains "no PR context summary line" "1 vulnerability(ies) found; no base-branch comparison applies to this event"
_assert_output_not_contains "no PR context blames no diff" "this diff"

# 5. PR context, but the base ref cannot be resolved locally (e.g. a shallow
#    checkout, or a distributed copy running where fetch-depth: 0 was not
#    honoured). Comparison fails CLOSED: blocks, same as before this fix,
#    rather than silently waving a real regression through because the
#    comparison itself could not be made.
_init_repo "26.1.2" "26.1.2" pip
_stage_finding pip 26.1.2
_run "some-branch-that-was-never-fetched"
_assert_exit "base ref unresolvable -- fails closed to blocking" 1

# 6. Mixed tree: one pre-existing finding (another-pkg, unchanged from base)
#    and one introduced finding (pip, upgraded by this diff) in the same
#    run. Must still block overall (the introduced one), while the
#    pre-existing one is still named as such rather than folded into an
#    undifferentiated total.
rm -rf "$REPO_DIR"
mkdir -p "$REPO_DIR"
( cd "$REPO_DIR" \
  && git init -q -b trunk \
  && git config user.email test@example.com \
  && git config user.name "Test" )
_write_lock_two "$REPO_DIR/uv.lock" pip "26.0.0" another-pkg "1.0.0"
( cd "$REPO_DIR" && git add -A && git commit -q -m base )
( cd "$REPO_DIR" && git branch -q "origin/dev" )
# PR upgrades pip only; another-pkg's pin is untouched.
_write_lock_two "$REPO_DIR/uv.lock" pip "26.1.2" another-pkg "1.0.0"
( cd "$REPO_DIR" && git add -A && git commit -q -m "pr upgrades pip" )
cat > "$STUB_DIR/pip-audit-output.json" <<'JSON'
{"dependencies": [
  {"name": "pip", "version": "26.1.2", "vulns": [{"id": "PYSEC-2026-3721"}]},
  {"name": "another-pkg", "version": "1.0.0", "vulns": [{"id": "PYSEC-0000-0000"}]}
]}
JSON
_run dev
_assert_exit "mixed tree -- introduced finding still blocks" 1
_assert_output_contains "mixed tree -- introduced pip is named" "pip@26.1.2"
_assert_output_contains "mixed tree -- pre-existing another-pkg is named separately" "another-pkg@1.0.0"
_assert_output_contains "mixed tree -- pre-existing another-pkg says so" "pre-existing"

# 7. Sanity: a clean run (no vulnerabilities at all) is unaffected by any of
#    the above -- still exits 0, still audits normally with the new 3-arg
#    audit_deps signature.
_init_repo "26.2.1" "26.2.1" pip
_stage_clean
_run dev
_assert_exit "clean run unaffected" 0

# 8. pip-audit CRASHES (a segfault before any output) on every attempt. Must
#     fail closed (INCONCLUSIVE, exit 2), and the failure must carry the exit
#     status and the first stderr line -- with stderr and the status discarded,
#     a crash read exactly like a registry fault and the diagnosis went looking
#     at the network (biffo-plugin-marketing#218).
_init_repo "26.1.2" "26.1.2" pip
_stage_finding pip 26.1.2
PIPAUDIT_STUB_CRASH=1
export PIPAUDIT_STUB_CRASH
_run dev
unset PIPAUDIT_STUB_CRASH
_assert_exit "pip-audit crash fails closed" 2
_assert_output_contains "crash names the tree as unaudited" "INCONCLUSIVE"
_assert_output_contains "crash reports pip-audit's exit status" "pip-audit last exited 139"
_assert_output_contains "crash names it as a signal, not a network fault" "killed by signal 11"
_assert_output_contains "crash carries the first stderr line" "Fatal Python error: Segmentation fault"

# 9. A vulnerability that is counted but cannot be itemised (no name, no
#    version) is unclassifiable and must block, not read as pre-existing
#    (#2591).
_init_repo "26.1.2" "26.1.2" pip
_stage_finding "" ""
_run dev
_assert_exit "unitemised vulnerability blocks" 1
_assert_output_contains "unitemised vulnerability" "1 vulnerable package(s) counted but not itemised"

# 10. A vulnerability count that cannot be read is inconclusive, not zero.
_init_repo "26.1.2" "26.1.2" pip
echo '{"dependencies": "unexpected"}' > "$STUB_DIR/pip-audit-output.json"
_run dev
_assert_exit "unreadable vulnerability count -- inconclusive" 2
_assert_output_contains "unreadable count" "could not read the vulnerability count"

# ============================================================================
# PUSH and MERGE-QUEUE runs (#2593). No GITHUB_BASE_REF, but the event payload
# names the commit the branch moved from. Before this, every finding on a push
# to dev counted as new, so an advisory published overnight turned dev red.
# ============================================================================
_run_event() {
  # A run with no GITHUB_BASE_REF, set up as Actions does for event `$1`, with
  # `$2` as the event payload's JSON.
  printf '%s\n' "$2" > "$STUB_DIR/event.json"
  GITHUB_EVENT_NAME=$1
  GITHUB_EVENT_PATH="$STUB_DIR/event.json"
  export GITHUB_EVENT_NAME GITHUB_EVENT_PATH
  _run ""
  unset GITHUB_EVENT_NAME GITHUB_EVENT_PATH
}

_head_sha() {
  git -C "$REPO_DIR" rev-parse HEAD
}

_commit_all() {
  ( cd "$REPO_DIR" && git add -A && git commit -q --allow-empty -m "$1" )
}

# After a push, origin/dev is already the pushed commit. Set it so in every
# push case, so comparing against it (which would pass everything) fails here.
_land_on_dev() {
  git -C "$REPO_DIR" branch -q -f origin/dev HEAD
}

ZERO_SHA=0000000000000000000000000000000000000000

# Two pins; each case moves some of them and pushes.
_push_repo() {
  # $1 = pip version before the push, $2 = another-pkg version before it
  _init_repo "0" "0" placeholder
  _write_lock_two "$REPO_DIR/uv.lock" pip "$1" another-pkg "$2"
  _commit_all "dev before the push"
  BEFORE=$(_head_sha)
}

# P1. Pre-existing: the push touches no dependency. Must not block.
_push_repo "26.1.2" "1.0.0"
_commit_all "unrelated change"
_land_on_dev
_stage_finding pip 26.1.2
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "push: pre-existing finding does not block" 0
_assert_output_contains "push: named as pre-existing" "pre-existing, not introduced by this push"
_assert_output_contains "push: summary blames no PR diff" "all pre-existing on $BEFORE and unrelated to this push"
_assert_output_not_contains "push: no mention of a diff" "this diff"

# P2. The push adds a vulnerable package, next to a pre-existing one. The new
#     one blocks; the old one is still named pre-existing. The package arrives
#     in the FIRST of two pushed commits, so comparing against HEAD^ would miss.
_init_repo "0" "0" placeholder
_write_lock "$REPO_DIR/uv.lock" another-pkg "1.0.0"
_commit_all "dev before the push"
BEFORE=$(_head_sha)
_write_lock_two "$REPO_DIR/uv.lock" pip "26.1.2" another-pkg "1.0.0"
_commit_all "add a vulnerable package"
_commit_all "then something else"
_land_on_dev
cat > "$STUB_DIR/pip-audit-output.json" <<'JSON'
{"dependencies": [
  {"name": "pip", "version": "26.1.2", "vulns": [{"id": "PYSEC-2026-3721"}]},
  {"name": "another-pkg", "version": "1.0.0", "vulns": [{"id": "PYSEC-0000-0000"}]}
]}
JSON
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "push: newly introduced vulnerable package blocks" 1
_assert_output_contains "push: new package named" "pip@26.1.2 — new to this tree or upgraded to this version by this push"
_assert_output_contains "push: old one stays pre-existing" "another-pkg@1.0.0 has an advisory but is unchanged from"
_assert_output_contains "push: counts" "1 vulnerability(ies) introduced or upgraded by this push (1 more pre-existing"

# P3. The push upgrades a package into the flagged version. Must block.
_push_repo "26.0.0" "1.0.0"
_write_lock_two "$REPO_DIR/uv.lock" pip "26.1.2" another-pkg "1.0.0"
_commit_all "upgrade into the advisory"
_land_on_dev
_stage_finding pip 26.1.2
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "push: upgrade into a vulnerable version blocks" 1

# P4. UNRESOLVABLE base: nothing to compare against is never a pass. A new
#     branch (all zeros), a commit this checkout lacks, a payload with no
#     `before`, and no payload at all.
_push_repo "26.1.2" "1.0.0"
_commit_all "unrelated change"
_land_on_dev
_stage_finding pip 26.1.2
for payload in "{\"before\":\"$ZERO_SHA\"}" '{"before":"1111111111111111111111111111111111111111"}' '{}' 'not json'; do
  _run_event push "$payload"
  _assert_exit "push: unresolvable base blocks ($payload)" 1
  _assert_output_contains "push: unresolvable base says why ($payload)" "does not resolve locally"
  _assert_output_contains "push: unresolvable base blocks the finding ($payload)" "pip@26.1.2 has an advisory — no base-branch comparison applies to this event"
done
GITHUB_EVENT_NAME=push
export GITHUB_EVENT_NAME
unset GITHUB_EVENT_PATH
_run ""
unset GITHUB_EVENT_NAME
_assert_exit "push: no event payload file blocks" 1

# P5. A scheduled or manual run reports everything, whatever its payload holds:
#     the daily base-branch scan depends on it.
for event in schedule workflow_dispatch; do
  _run_event "$event" "{\"before\":\"$BEFORE\"}"
  _assert_exit "$event: every finding still blocks" 1
done

# P6. Merge queue: same comparison, from `.merge_group.base_sha`.
_run_event merge_group "{\"merge_group\":{\"base_sha\":\"$BEFORE\"}}"
_assert_exit "merge_group: pre-existing finding does not block" 0
_push_repo "26.0.0" "1.0.0"
_write_lock_two "$REPO_DIR/uv.lock" pip "26.1.2" another-pkg "1.0.0"
_commit_all "queued upgrade into the advisory"
_run_event merge_group "{\"merge_group\":{\"base_sha\":\"$BEFORE\"}}"
_assert_exit "merge_group: introduced finding blocks" 1
_assert_output_contains "merge_group: names the queue entry" "upgraded to this version by this merge group"

# ============================================================================
# PRODUCT-DOMAIN requirements (#2596). `sync-domain-deps.sh` installs
# `domains/<name>/requirements.txt` into the audited environment, and none of
# it is in uv.lock -- so every advisory against such a package read as new.
# ============================================================================
DOMAINS=services/api/src/api/domains

_domain_pins() {
  # $1 = domain directory name, remaining args = requirements.txt lines
  dp_dir="$REPO_DIR/$DOMAINS/$1"
  shift
  mkdir -p "$dp_dir"
  printf '%s\n' "$@" > "$dp_dir/requirements.txt"
}

_domain_repo() {
  # Base commit: a core lock, plus one domain pinning `$@`.
  _init_repo "26.2.1" "26.2.1" pip
  _domain_pins geo "$@"
  _commit_all "dev before the push"
  _land_on_dev
  BEFORE=$(_head_sha)
}

# D1. The reported repro: a push that touches nothing. Must not block.
_domain_repo "domain-only-pkg==1.0.0"
_commit_all "unrelated change"
_land_on_dev
_stage_finding domain-only-pkg 1.0.0
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: unchanged pin does not block a push" 0
_assert_output_contains "domain: names where the pin was found" "domain-only-pkg@1.0.0 has an advisory but is unchanged from $BEFORE's product-domain requirements"

# D2. The same on a PR and in the merge queue.
_run dev
_assert_exit "domain: unchanged pin does not block a PR" 0
_run_event merge_group "{\"merge_group\":{\"base_sha\":\"$BEFORE\"}}"
_assert_exit "domain: unchanged pin does not block a merge group" 0

# D3. With nothing to compare against, it still blocks.
_run_event schedule "{}"
_assert_exit "domain: scheduled scan still reports it" 1
_run_event push "{\"before\":\"$ZERO_SHA\"}"
_assert_exit "domain: unresolvable base still blocks" 1
_run "some-branch-that-was-never-fetched"
_assert_exit "domain: unresolvable PR base still blocks" 1

# D4. The push upgrades the domain pin into the flagged version.
_domain_repo "domain-only-pkg==0.9.0"
_domain_pins geo "domain-only-pkg==1.0.0"
_commit_all "upgrade the domain pin"
_land_on_dev
_stage_finding domain-only-pkg 1.0.0
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: upgrade into a vulnerable version blocks" 1
_assert_output_contains "domain: upgrade named" "domain-only-pkg@1.0.0 — new to this tree or upgraded to this version by this push"

# D5. The push adds the package: to an existing file, then in a new domain.
_domain_repo "something-else==1.0.0"
_domain_pins geo "something-else==1.0.0" "domain-only-pkg==1.0.0"
_commit_all "add a vulnerable domain dependency"
_stage_finding domain-only-pkg 1.0.0
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: newly added dependency blocks" 1
_domain_repo "something-else==1.0.0"
_domain_pins billing "domain-only-pkg==1.0.0"
_commit_all "add a domain with a vulnerable dependency"
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: newly added domain blocks" 1

# D6. A pin is matched as the installer reads it: any spelling of the name
#     (PEP 503), extras, markers, comments, CRLF, a later domain, `2.0` for
#     an installed 2.0.0.
_domain_repo "# first domain" "unrelated==3.0"
_domain_pins zeta "Domain_Only.Pkg[extra]==2.0 ; python_version >= \"3.13\"  # why" \
  "crlf-pkg==1.0.0$(printf '\r')"
_commit_all "dev before the push"
BEFORE=$(_head_sha)
_stage_finding domain-only-pkg 2.0.0
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: normalised name and version match" 0
_stage_finding crlf-pkg 1.0.0
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: CRLF file matches" 0
_stage_finding domain-only-pkg 2.0.1
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: a different version still blocks" 1

# D6b. Any PEP 440 spelling of the installed version matches, and only that.
_domain_repo "domain-only-pkg==2024.01.0-RC1" "other-pkg==v0!1.0_alpha+Ubuntu-01" \
  "post-pkg==1.0-1"
_commit_all "unrelated change"
for spelled in "domain-only-pkg 2024.1rc1" "other-pkg 1.0a0+ubuntu.1" "post-pkg 1.0.post1"; do
  _stage_finding ${spelled% *} ${spelled#* }
  _run_event push "{\"before\":\"$BEFORE\"}"
  _assert_exit "domain: another spelling of $spelled matches" 0
done
_stage_finding domain-only-pkg 2024.1rc2
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: another pre-release still blocks" 1

# D7. Only the files sync-domain-deps.sh installs count: not a commented-out
#     pin, not a `_`-prefixed directory, not a requirements.txt elsewhere.
_domain_repo "# domain-only-pkg==1.0.0"
_domain_pins _scratch "domain-only-pkg==1.0.0"
_domain_pins geo/nested "domain-only-pkg==1.0.0"
printf 'domain-only-pkg==1.0.0\n' > "$REPO_DIR/requirements.txt"
_commit_all "dev before the push"
BEFORE=$(_head_sha)
_stage_finding domain-only-pkg 1.0.0
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: files that are never installed excuse nothing" 1

# D8. A core package upgraded by the push is judged by uv.lock alone.
_domain_repo "pip==26.1.2"
_write_lock "$REPO_DIR/uv.lock" pip "26.1.2"
_commit_all "upgrade pip into the advisory"
_stage_finding pip 26.1.2
_run_event push "{\"before\":\"$BEFORE\"}"
_assert_exit "domain: does not override the base uv.lock version" 1

# ============================================================================
# uv WORKSPACE MEMBERS (#2120). The export and the classification must read
# the SAME lockfile. `uv export` run inside a workspace member resolves the
# WORKSPACE ROOT's uv.lock, not <member>/uv.lock; the classifier then compared
# that root-lock version against the member's own lock on the base branch, so a
# pre-existing root-lock advisory read as "introduced by this diff" for every
# member tree, and the member's own lock was never audited at all. Observed in
# biffo-platform PR 197 (anyio 4.14.1 in the root lock, 4.14.2 in both member
# locks).
#
# These cases use the REAL `uv export` (offline, --frozen, hand-written locks)
# because the defect lives in uv's workspace discovery -- a stubbed export
# would test nothing. Only `uv run pip-audit` is stubbed: for `-r <file>` it
# reports an advisory on anyio==4.14.1 (fixed in 4.14.2) found in THAT file,
# and it records the file so the test can assert which lock was audited.
# ============================================================================
REAL_UV=$(command -v uv 2>/dev/null || true)
if [ -z "$REAL_UV" ]; then
  echo "FAIL: workspace-member cases need a real uv on PATH (they exercise uv's workspace discovery) -- not skipping, a skipped case reads as a pass"
  FAILURES=$((FAILURES + 1))
else
  cat > "$STUB_DIR/uv" <<STUB
#!/usr/bin/env sh
if [ "\$1" = "run" ] && [ "\$2" = "pip-audit" ]; then
  reqs=""
  while [ \$# -gt 0 ]; do
    if [ "\$1" = "-r" ]; then reqs="\$2"; fi
    shift
  done
  if [ -z "\$reqs" ]; then
    cat "\$PIPAUDIT_STUB_OUTPUT"
    exit 0
  fi
  cat "\$reqs" >> "\$AUDITED_LOG"
  printf '{"dependencies": ['
  sep=""
  grep -E '^[A-Za-z0-9_.-]+==' "\$reqs" | sed 's/ .*//' | while IFS='=' read -r n _ v; do
    vulns='[]'
    if [ "\$n" = anyio ] && [ "\$v" = 4.14.1 ]; then vulns='[{"id":"GHSA-test-anyio"}]'; fi
    printf '%s{"name":"%s","version":"%s","vulns":%s}' "\$sep" "\$n" "\$v" "\$vulns"
    sep=","
  done
  printf ']}\n'
  exit 0
fi
exec "$REAL_UV" "\$@"
STUB
  chmod +x "$STUB_DIR/uv"
  AUDITED_LOG="$STUB_DIR/audited.log"
  export AUDITED_LOG

  _ws_lock() {
    # $1 = dest, $2 = anyio version. Member locks (uv resolves a lone member
    # as its own project) hold only that member; the workspace ROOT lock holds
    # the root and every member, exactly as `uv lock` writes them.
    # $3 = "root" for the workspace root lock, "member" for a member's own.
    cat > "$1" <<LOCK
version = 1
revision = 3
requires-python = ">=3.12"
LOCK
    if [ "$3" = root ]; then
      cat >> "$1" <<'LOCK'

[manifest]
members = ["m", "root"]
LOCK
    fi
    cat >> "$1" <<LOCK

[[package]]
name = "anyio"
version = "$2"
source = { registry = "https://pypi.org/simple" }

[[package]]
name = "m"
version = "0.1.0"
source = { virtual = "$([ "$3" = root ] && echo services/m || echo .)" }
dependencies = [{ name = "anyio" }]
LOCK
    if [ "$3" = root ]; then
      cat >> "$1" <<'LOCK'

[[package]]
name = "root"
version = "0.1.0"
source = { virtual = "." }
dependencies = [{ name = "anyio" }]
LOCK
    fi
  }

  _ws_repo() {
    # $1 = root-lock anyio, $2 = member-lock anyio ON BASE,
    # $3 = member-lock anyio on the PR head (== $2 when the PR leaves it alone)
    rm -rf "$REPO_DIR"
    mkdir -p "$REPO_DIR/services/m"
    ( cd "$REPO_DIR" \
      && git init -q -b trunk \
      && git config user.email test@example.com \
      && git config user.name "Test" )
    cat > "$REPO_DIR/pyproject.toml" <<'PYP'
[project]
name = "root"
version = "0.1.0"
requires-python = ">=3.12"
dependencies = ["anyio"]
[tool.uv.workspace]
members = ["services/*"]
PYP
    cat > "$REPO_DIR/services/m/pyproject.toml" <<'PYP'
[project]
name = "m"
version = "0.1.0"
requires-python = ">=3.12"
dependencies = ["anyio"]
PYP
    _ws_lock "$REPO_DIR/uv.lock" "$1" root
    _ws_lock "$REPO_DIR/services/m/uv.lock" "$2" member
    ( cd "$REPO_DIR" && git add -A && git commit -q -m base && git branch -q origin/dev )
    if [ "$3" != "$2" ]; then
      _ws_lock "$REPO_DIR/services/m/uv.lock" "$3" member
      ( cd "$REPO_DIR" && git add -A && git commit -q -m "pr bumps member lock" )
    fi
    : > "$AUDITED_LOG"
    _stage_clean
  }

  _assert_audited() {
    # $1 = name, $2 = requirement line the MEMBER audit must have received
    if grep -qxF "$2" "$AUDITED_LOG"; then
      echo "PASS: $1 audited '$2'"
    else
      echo "FAIL: $1 -- expected the member tree's OWN lock to be audited ('$2'); pip-audit was given:"
      cat "$AUDITED_LOG"
      FAILURES=$((FAILURES + 1))
    fi
  }

  _assert_not_audited() {
    if grep -qxF "$2" "$AUDITED_LOG"; then
      echo "FAIL: $1 -- pip-audit was given '$2', i.e. the ROOT lock's version, not the member's own"
      FAILURES=$((FAILURES + 1))
    else
      echo "PASS: $1 did not audit '$2'"
    fi
  }

  # 8. The reported shape. Root lock has the vulnerable anyio 4.14.1; the
  #    member's own lock is already fixed (4.14.2); the PR touches neither.
  #    The member's audit must read ITS lock (4.14.2, clean) -- before #2120 it
  #    read the root lock (4.14.1), classified that against the member's base
  #    lock (4.14.2) and blocked on a finding the diff did not introduce.
  _ws_repo "4.14.1" "4.14.2" "4.14.2"
  _run dev
  _assert_exit "workspace member: root-lock advisory not blamed on the diff" 0
  _assert_audited "workspace member (own lock fixed)" "anyio==4.14.2"
  _assert_not_audited "workspace member (own lock fixed)" "anyio==4.14.1"

  # 9. Inverse: the MEMBER's own lock carries the advisory (unchanged from
  #    base), the root is fine. Before #2120 the member lock was never audited,
  #    so this read as a clean pass. It must be audited, and reported as
  #    pre-existing rather than silently skipped or blamed on the diff.
  _ws_repo "4.14.2" "4.14.1" "4.14.1"
  _run dev
  _assert_exit "workspace member: own-lock pre-existing advisory does not block" 0
  _assert_audited "workspace member (own lock vulnerable)" "anyio==4.14.1"
  _assert_output_contains "workspace member: own-lock advisory named pre-existing" "pre-existing"

  # 10. The PR itself bumps the member's own lock INTO the advisory: a real
  #     regression in the file that was previously never looked at. Must block.
  _ws_repo "4.14.2" "4.14.2" "4.14.1"
  _run dev
  _assert_exit "workspace member: PR bumping own lock into an advisory blocks" 1
  _assert_output_contains "workspace member: regression named as introduced" "introduced"

  # Domain requirements are installed into the workspace environment only, so
  # they excuse nothing in a tree audited from its own lockfile (#2596).
  _ws_repo "4.14.2" "4.14.2" "4.14.2"
  _domain_pins geo "anyio==4.14.1"
  # The member's base lock must not hold anyio at all for the case to bite.
  sed -i 's/^name = "anyio"$/name = "not-anyio"/' "$REPO_DIR/services/m/uv.lock"
  _commit_all "base: domain pins anyio, member lock does not"
  _land_on_dev
  _ws_lock "$REPO_DIR/services/m/uv.lock" "4.14.1" member
  _commit_all "member lock gains the vulnerable anyio"
  _run dev
  _assert_exit "domain pin does not excuse another tree's finding" 1

  # 11. A scratch directory INSIDE the repository would put the workspace root
  #     back above the staged copy and silently restore the wrong-lock export.
  #     TMPDIR pointed under the repo must fail closed (INCONCLUSIVE, exit 2),
  #     never fall back to exporting in place.
  _ws_repo "4.14.1" "4.14.2" "4.14.2"
  mkdir -p "$REPO_DIR/scratch"
  (
    cd "$REPO_DIR" || exit 97
    PATH="$STUB_DIR:$PATH"; export PATH
    PIPAUDIT_STUB_OUTPUT="$STUB_DIR/pip-audit-output.json"; export PIPAUDIT_STUB_OUTPUT
    TMPDIR="$REPO_DIR/scratch"; export TMPDIR
    GITHUB_BASE_REF=dev; export GITHUB_BASE_REF
    sh "$TARGET"
  ) >"$OUT_FILE" 2>&1
  LAST_RC=$?
  _assert_exit "scratch dir inside the repo fails closed" 2
  _assert_output_contains "scratch-inside-repo names the tree as unaudited" "INCONCLUSIVE"
fi

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "py-dependency-audit-classification.test.sh: all checks passed."
  exit 0
else
  echo "py-dependency-audit-classification.test.sh: $FAILURES check(s) failed."
  exit 1
fi
