#!/usr/bin/env bash
#
# Distribute the template's shared files to the repos `biffo core upgrade`
# cannot reach, and make drift visible when it happens.
#
# ## Why this exists
#
# Instances carry `biffo.core.json` and a `core-manifest.json`, so the CLI
# three-way-merges template-owned paths into them. **Sibling apps and plugin
# repos are separate repositories with neither.** The documented channel to them
# was "vendor it into the skeleton, plus a one-time manual copy-in for existing
# ones", which is not a mechanism: the skeleton only helps repos created
# afterwards, and nothing ever prompts the copy-in.
#
# The cost, twice over:
#
#   - AGENTS.md drifted 68 lines behind in tabsii, missing the very workflow
#     guardrails the template had already written (#559).
#   - Eight repos ran a local gate two versions old. `tabsii-crm` checked ONE
#     thing in eight on a 700-line change and printed `verify passed` (#855).
#
# Both were found by a human noticing, months and hours late respectively. This
# turns that into a command that reports, and a `--check` that fails.
#
# ## What it is not
#
# A **one-way overwrite**, not a merge. `shared-files.json` may only list files
# every sibling and plugin should hold verbatim. Anything a repo is expected to
# customise does not belong in it — that is what the instance manifest's
# three-way merge is for, and this deliberately has no such subtlety.
#
# ## Rehearsal: why a distribution run is two phases
#
# Measured on 2026-07-29: **84 `chore(shared): sync template-shared files` PRs
# merged across 12 satellites in one day** — 7 rounds, where one would have done.
# That is 33.5% of the estate's entire merge volume for the day, and every one of
# those PRs is classified `toil` by the practices collector, which read 60.2%.
# Six of the seven rounds carried `scripts/verify.sh` **alone**: the gate was
# being iterated downstream, one estate-wide lap per defect found (root-only
# checks, `--no-cov` in a repo without pytest-cov, the pytest opt-in, `--list`
# disagreeing with the gate).
#
# The reason a lap cost 12 PRs rather than 1 is that this script used to be a
# single pass: for each repo in turn, stage -> push -> open a PR. A defect
# discovered while staging repo 7 left 6 PRs already open, so fixing it meant a
# whole new round rather than a correction.
#
# So: **rehearse every target before touching any of them.** Phase 1 stages the
# candidate files into each repo and runs that repo's own gate against them,
# locally, with no push and no PR. Phase 2 ships — and only if phase 1 was clean
# everywhere. All 14 satellite clones are already on disk under `--estate`, so
# proving the estate costs seconds; proving it through GitHub costs 12 PRs and 12
# CI runs per lap.
#
# **It is not enough to let the target repo's pre-push hook catch this**, which
# is what the push in phase 2 relies on. That hook is exactly the thing that was
# silently DEAD in every fresh worktree until #845, and `scripts/hook-audit.sh`
# exists because the failure was invisible. A repo whose hook is dead pushes
# happily and opens a PR carrying an unproven gate — the fail-open shape this
# whole file set exists to remove. Rehearsal runs the gate itself and reads its
# exit code, so it does not depend on the hook being armed.
#
# Usage:
#   sh scripts/shared-sync.sh --check --estate ~/code    # report drift, exit 1 if any
#   sh scripts/shared-sync.sh --rehearse --estate ~/code # prove the candidates, ship nothing
#   sh scripts/shared-sync.sh --estate ~/code            # rehearse, then open a PR per repo
#                                                         # (also delivers any missing overridesFloor key, #1352, and tightens a
#                                                         # strictly wider `>=A` / `>=A <B` override value to canonical, #2642)
#   sh scripts/shared-sync.sh --estate ~/code --repo tabsii-crm
#   sh scripts/shared-sync.sh --estate ~/code --no-rehearse  # ship unproven, loudly
#   sh scripts/shared-sync.sh --candidates --estate ~/code   # unlisted paths worth triaging (#1108)
#   sh scripts/shared-sync.sh --backfill --estate ~/code     # skeleton files older repos never got (#1109)
#   sh scripts/shared-sync.sh --skeleton-adoption --estate ~/code  # skeleton paths not held by EVERY applicable repo (#1271)
#   sh scripts/shared-sync.sh --deliver-overrides --estate ~/code  # PREVIEW only: what the next ordinary round would deliver for overridesFloor. Never pushes; the real delivery rides the default path above.
#
# ## `--skeleton-adoption`: enumerate, don't threshold (#1271)
#
# `--candidates` (below) is blind to exactly the case it would be most useful
# for. It requires a path in >=5 repos before it reports it, so a file the
# skeleton gained recently -- which few or no siblings have adopted yet -- is
# invisible, and the fewer repos that hold it the LESS visible it is. Signal
# runs backwards against need. Measured 2026-08-04: 15 of the 76 paths the
# sibling skeleton owns sat below that threshold, entirely unreported,
# including one at 0/7.
#
# This mode has no threshold to be blind below, because it does not sample --
# it enumerates. The skeleton's file list is already known (it is whatever
# `_skeletons/<name>/` contains), so instead of asking "what do many repos
# happen to hold?" it asks the direct question: "of the paths a skeleton
# actually owns, which ones does every applicable repo hold?" A path held by
# 0 repos is exactly as reportable as one held by 6 of 7 -- both are "not
# held by all" -- so unlike `--backfill` this does NOT skip the
# nobody-has-it case (that is scaffolding for `--backfill`'s purpose, but for
# adoption tracking a 0/7 is the loudest possible signal, not noise).
#
# "Repo skeleton" is discovered the same way
# `cli/src/lib/skeleton-governance-workflows.test.ts` discovers it: a
# directory under `_skeletons/` that ships `.github/workflows/ci.yml`. Not a
# hardcoded name list -- `_skeletons/registry/` is plugin-registry *content*
# (`plugins.json` and its schema), never scaffolded into a repo, and ships no
# CI workflow at all, so it is excluded by construction rather than by an
# exception someone has to remember to add.
#
# Advisory only, exactly like `--candidates` and `--backfill`: this is a
# question for a human to triage (declare the deliberate ones, backfill the
# rest, or add a channel for the ones with none), never a build failure. It
# always exits 0. A per-path baseline ratchet, so a NEW gap can fail CI while
# pre-existing residue does not, is the natural next step (`shared-files.json`
# would carry it, the way `mustBeUniform` baselines do) but is deliberately
# not built here -- that is a decision for whoever owns the ratchet, not a
# side effect of the report existing.
#
# ## `mustBeUniform` and `--candidates` (#1108)
#
# `files` / `filesIfPresent` / `filesFromSkeleton` all WRITE. `mustBeUniform` is
# the fourth list and the only one that does not: it asserts that a path should
# read identically across the repos that hold it, without ever overwriting any
# of them. `_extract_detail` was written twice, independently, in two different
# siblings, for the same defect -- because nothing said "this shape already
# exists elsewhere, go look". A one-way overwrite cannot be the answer for a
# path that has not been reconciled (see "Reconcile before you distribute" in
# AGENTS.md section 9 -- `auth.ts` alone diverges 29-247 lines across seven
# repos); `mustBeUniform` is how the debt gets TRACKED before it can be paid
# down. `--check` fails only when a path's variant count exceeds the baseline
# recorded for it in shared-files.json -- copying the posture
# `biffo.orphan-baseline.json` established for the orphan ratchet
# (cli/src/lib/core-upgrade.ts): pre-existing residue never hard-blocks, only a
# regression does. It always reads `origin/<base>`, never a working tree --
# measuring from a stale local clone once reported api-client.ts at 4 variants
# when the estate, from its remote refs, was actually at 1.
#
# `--candidates` is a SEPARATE, advisory-only mode: it walks every applicable
# repo's tree and reports unlisted paths held in 5+ repos, bucketed by variant
# count, so a human can triage them into `mustBeUniform` (divergent) or `files`
# / `filesIfPresent` (uniform). It never fails -- always exits 0 -- because it is
# a question for a human, not a gate.

set -u
# `pipefail` is not POSIX, and this file is documented and invoked as
# `sh scripts/shared-sync.sh` -- including by scripts/practices-daily.sh.
#
# It carried a bare `set -uo pipefail` for as long as it only ever ran on the
# workstation, whose /bin/sh is dash 0.5.12, a version that happens to accept
# `-o pipefail`. The first time anything executed it elsewhere -- a test, on a
# CI runner with an older sh -- it died at this line with
# `set: Illegal option -o pipefail`, before parsing a single argument. Nothing
# had noticed, because nothing had ever run it anywhere else.
#
# That is the third instance of this class in the corpus: the same one-version
# difference in the same shell made js-dependency-audit.sh mangle every advisory
# payload while exiting 0 (#883). Enable it where it exists, carry on where it
# does not.
(set -o pipefail) 2>/dev/null && set -o pipefail || true

TEMPLATE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# ---- worktree lifecycle log (#1160) -----------------------------------------
#
# On 2026-08-02 two repos in a 13-repo round reached phase 2 with their staged
# worktree gone. Three hypotheses were written and discarded against THAT
# transcript specifically: a concurrent SHIP run (the four overlapping runs
# that day were all `--check`, which never reaches `stage_repo`), an unchecked
# `worktree add` (checked since #856), and a missing base ref (the ship path
# takes its base from `gh repo view`).
#
# The mechanism is now established and fixed, even though it does not explain
# that specific day's transcript. `$d/.worktrees/shared-sync` was a FIXED,
# unclaimed path per repo and `stage_repo` removed whatever sat there
# unconditionally -- so a second full round touching the same repo, at any
# point between the first round's phase 1 (staged) and phase 2 (shipped),
# silently deleted the first round's staged tree. Reproduced with two
# genuinely concurrent `sh scripts/shared-sync.sh` processes against one
# fixture repo (shared-sync-concurrent-runs.test.ts): without a lock, the
# second round's `stage_repo` deletes the first's staged worktree and the
# first reaches `ship_repo` to find it gone -- the exact `MISSING-AT-SHIP`
# symptom below, reproduced on demand rather than waited for. The fix is
# `acquire_stage_lock`/`release_stage_lock`, defined just above `stage_repo`.
#
# This log stays. It is what let the mechanism be confirmed in the first
# place, it is unrelated to which mechanism is live, and a lock that is itself
# buggy (a stale holder never reclaimed, say) would reproduce a DIFFERENT
# unexplained disappearance with nothing to read afterwards otherwise.
#
# **Always on, deliberately.** An opt-in flag would be off when a rare
# non-deterministic failure happens, which is the only time it is worth having.
# The cost is a handful of short lines per run.
#
# Appended, never read by this script, and failure to write is ignored: this is
# a side channel, not a gate. That is NOT the `2>/dev/null` antipattern recorded
# for the fetch in #1158 -- there the suppressed error changed the meaning of
# everything after it, whereas a log that cannot be written changes nothing
# except that the next occurrence stays unexplained. Lines are short and appends
# are atomic under PIPE_BUF, so concurrent runs interleave cleanly rather than
# tearing.
SYNC_WT_LOG="${SHARED_SYNC_WT_LOG:-$HOME/.shared-sync-worktrees.log}"

wt_log() {
  # event, repo label, path
  printf '%s\tpid=%s\t%-20s\t%-26s\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$$" "$1" "$2" "${3:-}" >> "$SYNC_WT_LOG" 2>/dev/null || true
}
MANIFEST="$TEMPLATE_ROOT/shared-files.json"
[ -f "$MANIFEST" ] || { echo "no shared-files.json beside $0" >&2; exit 2; }

CHECK=""
ESTATE=""
ONLY=""
REHEARSE_ONLY=""
NO_REHEARSE=""
CANDIDATES=""
BACKFILL=""
ADOPTION=""
DELIVER=""
SCHEDULED=""
NOW=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=1; shift ;;
    --rehearse) REHEARSE_ONLY=1; shift ;;
    # In the open, per AGENTS.md section 7: a gate that can be skipped silently
    # is not a gate. This prints the reason on every line it lets through, so a
    # transcript shows what was shipped unproven.
    --no-rehearse) NO_REHEARSE=1; shift ;;
    # Advisory discovery, not the guard (#1108) -- see the block comment above.
    --candidates) CANDIDATES=1; shift ;;
    # The other discovery direction (#1109) -- see its block comment below.
    --backfill) BACKFILL=1; shift ;;
    # Enumerate rather than threshold (#1271) -- see the block comment above.
    --skeleton-adoption) ADOPTION=1; shift ;;
    # Preview of the writer half of #1352 (see the block comment above the
    # DELIVER branch below). Dry-run/report only -- never pushes, never opens
    # a PR, in this version.
    --deliver-overrides) DELIVER=1; shift ;;
    # The two halves of the round gate below. `--scheduled` marks the daily
    # round (scripts/shared-sync-daily.sh); `--now` is the human override for a
    # change that must not wait for it.
    --scheduled) SCHEDULED=1; shift ;;
    --now) NOW=1; shift ;;
    --estate) ESTATE="$2"; shift 2 ;;
    --repo) ONLY="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$ESTATE" ] || { echo "--estate <dir> is required" >&2; exit 2; }

# Bracket the run before any work: a second process operating inside another's
# round is only visible if both ends are recorded.
SYNC_RUN_MODE=ship
[ -n "$CHECK" ] && SYNC_RUN_MODE=check
[ -n "$REHEARSE_ONLY" ] && SYNC_RUN_MODE=rehearse
[ -n "$NO_REHEARSE" ] && SYNC_RUN_MODE=ship-unproven
[ -n "$CANDIDATES" ] && SYNC_RUN_MODE=candidates
[ -n "$BACKFILL" ] && SYNC_RUN_MODE=backfill
[ -n "$ADOPTION" ] && SYNC_RUN_MODE=skeleton-adoption
[ -n "$DELIVER" ] && SYNC_RUN_MODE=deliver-overrides
wt_log "run-start($SYNC_RUN_MODE)" "${ONLY:-<all repos>}" "$ESTATE"

# `trap ... EXIT` REPLACES any previous EXIT trap, and two more are set further
# down (the --candidates temp file, and TARGETS/VERDICTS). A bare trap here
# would therefore be silently dead in every run that reaches them -- which is
# most runs, and exactly the ones worth logging. So every EXIT trap in this file
# calls this, and adding another means calling it too.
wt_log_run_end() {
  wt_log "run-end($SYNC_RUN_MODE)" "${ONLY:-<all repos>}" "$ESTATE"
}
trap wt_log_run_end EXIT
[ -n "$REHEARSE_ONLY" ] && [ -n "$NO_REHEARSE" ] && {
  echo "--rehearse and --no-rehearse are opposites" >&2; exit 2; }

FILES=$(node -e "console.log(JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).files.join('\n'))")
MARKERS=$(node -e "console.log(JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).appliesTo.join(' '))")

# `requiresPython`: a subset of $FILES (Python-only guard scripts) that must be
# skipped entirely -- both for drift-detection and for staging -- in a target
# repo with no Python anywhere in its tree. See requiresPythonNote in
# shared-files.json (#1958): a pure TS/JS repo like tabsii-offline was
# receiving updated copies of error_branch_coverage.py and the pip-audit
# scripts on every sync round with nothing ever executing them.
REQUIRES_PYTHON=$(node -e "console.log((JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).requiresPython||[]).join('\n'))")

# `excludes`: repos removed from the measured set, DECLARED with a reason
# (shared-files.json). A repo that cannot receive a change -- an archived one --
# is not drift and counting it as such makes a ratchet unsatisfiable forever.
#
# But shrinking a denominator is exactly how a check starts lying, so this is
# never silent: `--check` prints every exclusion and its reason before it
# reports anything else. `scripts/protection-audit.sh` was rewritten for this
# (#1145) after four repos answering 404 were dropped and "27 branches checked,
# all protected and binding" was a true statement about a set that had quietly
# lost the repos least likely to be protected.
EXCLUDES=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).excludes||{};console.log(Object.keys(m).join(' '))")
EXCLUDES_WHY=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).excludes||{};console.log(Object.entries(m).map(([r,w])=>r+': '+w).join('\n'))")

# `filesIfPresent`: files kept in step ONLY in the repos that already hold them,
# never created in the ones that do not. Emitted as `target<TAB>source`, because
# unlike `files` the template's copy does not live at the same path -- the
# canonical copy of a sibling's `apps/frontend/...` is in the SKELETON, since
# this repo has `apps/portal/` and no `apps/frontend/` at all.
#
# Why a second list rather than more entries in `files`:
#
#   - `files` CREATES what is absent (`mkdir -p` + `cp` in stage_repo, and
#     diff_files reports a missing copy as drift). That is right for a gate
#     every repo must run, and wrong for frontend source: it would write
#     `apps/frontend/src/lib/api-client.ts` into two plugin repos, two runner
#     repos and a design repo that have no frontend at all.
#   - Backfilling a file into a repo that never had one is a materially
#     different and riskier operation than keeping existing copies in step, and
#     it should be a decision somebody makes, not a side effect of adding a line
#     to a manifest. The mechanism CAN do it -- that is what `files` is -- so
#     this list exists to say when it must not.
CONDITIONAL=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).filesIfPresent||{};console.log(Object.entries(m).map(([t,s])=>t+'\t'+s).join('\n'))")

# `filesFromSkeleton`: the THIRD list (#1150). Files whose canonical copy lives in
# the SKELETON matching the receiving repo's flavour, emitted as `path=policy`
# lines. Paths and policies never contain whitespace, so this is iterated with
# plain word splitting exactly like $FILES.
#
# Why neither of the other two lists could do this job:
#
#   - `files` CREATES what is absent, which is precisely what backfilling eleven
#     bare repos needs -- but it is a plain list, same path both sides, and the
#     satellite ruleset is NOT this repo's root AGENTS.md. That one carries
#     section 9's template->instance distribution, core-manifest.json and the
#     upgrade flow; none of it applies to a satellite.
#   - `filesIfPresent` takes exactly the target->source remap that is needed, and
#     deliberately never creates. Creating is the whole job.
#
# And why this is a third list rather than teaching `files` the remap:
#
#   - THE SOURCE IS NOT ONE FILE. `_skeletons/plugin-template/AGENTS.md` differs
#     from the sibling one by 50 lines of birth-time branch-protection and
#     runner-grant checklist (#714, written because both plugin repos ran with no
#     branch protection at all). A single-source remap would delete that from the
#     plugin repos or force it into every sibling -- and
#     shared-files-parity.test.ts requires every `files` entry byte-identical in
#     EVERY skeleton, which these two must never be. So the source is resolved per
#     repo, from its marker, through $SKELETON_FOR below.
#   - THE TWO FILES NEED OPPOSITE POLICIES ON AN EXISTING COPY. See $FROM_SKELETON
#     usage in diff_files/stage_repo: `sync` is one-way overwrite (AGENTS.md must
#     not drift -- 68 lines behind in tabsii is #559, the injury this whole
#     mechanism exists for); `seed` creates where absent and never touches it
#     again (CLAUDE.md carries a per-repo "What this repo is" paragraph, and four
#     of the repos being backfilled are not sibling apps at all, so overwriting it
#     would assert in each of them that they are one).
#
#   - AN ENTRY MAY BE SCOPED TO PARTICULAR MARKERS (#1445). A value is either a
#     bare policy string (unscoped -- every applicable repo, the original
#     behaviour) or `{"policy": ..., "markers": [...]}`. Repos carrying NEITHER
#     marker reach $SKELETON_DEFAULT, which is the sibling skeleton; that is
#     right for AGENTS.md/CLAUDE.md, which every satellite genuinely needs, and
#     wrong for anything sibling-shaped. Unscoped, the frontend-to-BFF guard
#     would have been CREATED in the two runner fleets, the design repo,
#     tabsii-map and tabsii-ui -- a file doing `from api.main import app` in five
#     repos with no `services/api` at all. #1431 already made exactly this
#     argument for plugin repos (hence their inert placeholder); the marker-less
#     repos were missed because the fallback silently calls them siblings.
#
#     Emitted as THREE fields, `path=policy=markers`, with `*` for unscoped, so
#     the shell never has to decide whether a second `=` was present.
#
#   - A `sync` ENTRY MAY DECLARE PER-REPO `exceptions` (#2051). `policy`/
#     `markers` answer "which repos get this file"; `exceptions` answers "which
#     NAMED repo keeps its own diverged copy forever, because that repo has an
#     owner-approved reason a byte-identical copy cannot work for it." Built for
#     `.github/workflows/release-guards.yml`: `biffo-plugin-ideation` folds a
#     JS-dependency-audit step into that workflow because it is one of that
#     repo's REQUIRED status checks and the fleet's token cannot add a new one
#     via branch protection -- an ordinary `sync` round correctly saw that as
#     drift and deleted it, undoing the owner-approved fix a second time. See
#     `filesFromSkeletonNote`'s 2026-09-22 entry in shared-files.json for the
#     full reasoning, in particular why this could not simply move the file to
#     `mustBeUniform` (which never writes, and every OTHER repo here must keep
#     getting the ordinary overwrite) or to `seed` (which would stop protecting
#     every OTHER repo too). A NAMED repo is matched by directory basename, the
#     same identifier `excludes` already uses -- see `in_skeleton_exceptions`.
#     Emitted as a FOURTH field, comma-separated repo basenames or `-` for none,
#     so an entry with no `exceptions` key parses identically to before this
#     existed.
FROM_SKELETON=$(node -e "
const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).filesFromSkeleton||{};
console.log(Object.entries(m).map(([p,v])=>{
  const policy = typeof v === 'string' ? v : v.policy;
  const markers = (typeof v === 'string' || !v.markers) ? '*' : v.markers.join(',');
  const exceptions = (typeof v === 'string' || !v.exceptions) ? '-' : Object.keys(v.exceptions).join(',');
  return p+'='+policy+'='+markers+'='+exceptions;
}).join('\n'))")
SKELETON_FOR=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).skeletonForMarker||{};console.log(Object.entries(m).map(([mk,sk])=>mk+'='+sk).join('\n'))")
SKELETON_DEFAULT=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8'));console.log(m.skeletonDefault||'')")

# `mustBeUniform`: the FOURTH list (#1108), and the only one that never writes.
# `path<TAB>baseline` lines -- a path this repo asserts should read identically
# across every repo that holds it, plus the variant count it was measured at
# when declared. See the block comment near the top of this file for why a
# baselined ratchet rather than a hard "must be 1" gate.
UNIFORM=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).mustBeUniform||{};console.log(Object.entries(m).map(([p,b])=>p+'\t'+b).join('\n'))")

# `overridesFloor`: the FIFTH list, which writes only narrow edits.
#
# `pnpm.overrides` is a security floor that lives INSIDE package.json, which is
# legitimately per-repo — name, scripts, dependencies. So none of the four file
# lists can carry it: `files` and `filesIfPresent` are whole-file overwrites and
# would clobber everything around the key. There was therefore no channel at all,
# and the cost was measured, not theoretical (#1352): five tabsii repos sat on a
# js-yaml advisory the template had fixed the day before; biffo-platform-app hit
# the same one hours later; nanoid then reddened the estate. Each was found
# because CI happened to run, not because anything looked.
#
# Emitted as `target<TAB>canonical`. One direction only: a repo may declare
# extra overrides, but must not be MISSING one the canonical declares, nor hold
# a plain-range value LOOSER than the canonical one (#2640). Absence is a defect
# because an override that is not there is indistinguishable from one that was
# never needed; a looser value lets the package resolve a version the floor
# excludes. `--check` reports both. A round delivers missing keys, and rewrites
# a value only when it is a plain range strictly wider than canonical (#2642).
OVERRIDES_FLOOR=$(node -e "const m=JSON.parse(require('fs').readFileSync('$MANIFEST','utf8')).overridesFloor||{};console.log(Object.entries(m).map(([t,c])=>t+'\t'+c).join('\n'))")

# `keyMustBeUniform`: the SIXTH list (#1352, #1367), and like `mustBeUniform`
# it never writes -- see `keyMustBeUniformNote` in
# shared-files.json for the full reasoning, including why writing is
# deliberately not built yet. It is deliberately NOT a replacement for
# `overridesFloor` above: that list catches a key MISSING outright (the
# #1352 shape) or holding a looser plain range than canonical; this one catches
# repos disagreeing on a VALUE in any form (the #1367 shape), and treats
# absence as one more disagreeing value rather than a separate check --
# so a repo `overridesFloor` already flags as MISSING is also counted here as
# a variant, and the two reports corroborate rather than duplicate.
# `file<TAB>keyPath<TAB>baseline` lines, flattened from the manifest's nested
# `file -> keyPath -> baseline` shape. Unlike `mustBeUniform`, the unit being
# compared is not the whole file's blob SHA -- it's the canonicalised JSON
# VALUE at a dotted key path inside it, because `apps/frontend/package.json`
# is legitimately different per repo (`name`, `version`, `dependencies`) while
# a specific subtree of it (`pnpm.overrides`, the estate's mechanism for
# pinning a transitive dependency above a security advisory) must not be.
KEY_UNIFORM=$(node -e "
const m = JSON.parse(require('fs').readFileSync('$MANIFEST', 'utf8')).keyMustBeUniform || {};
const rows = [];
for (const [file, keys] of Object.entries(m)) {
  for (const [keyPath, baseline] of Object.entries(keys)) {
    rows.push(file + '\t' + keyPath + '\t' + baseline);
  }
}
console.log(rows.join('\n'));
")

# Canonicalises the JSON value at a dotted KEY PATH within file content read
# from stdin, so two repos' package.json -- deliberately different in
# `name`/`version`/`dependencies` -- can be compared at just the one subtree
# that must not diverge. Recursively sorts object keys (so field order alone
# cannot manufacture a false variant); arrays keep their order, since nothing
# tracked here today is an array. Prints `<absent>` for a missing key -- the
# #1352 shape: a sibling silently missing an override is a VARIANT, not a
# non-holder, and must count as one -- and `<unparsable>` for content that is
# not valid JSON at all, so a syntax error reads as one more variant rather
# than crashing the whole measurement. Path segments split on a literal `.`;
# see keyMustBeUniformNote for why that is exact for every entry declared
# today and what a future entry needing a literal dot in a segment would need
# instead.
key_canon() {
  node -e '
const segments = (process.argv[1] || "").split(".").filter(Boolean);
let data;
try {
  data = JSON.parse(require("fs").readFileSync(0, "utf8"));
} catch (e) {
  console.log("<unparsable>");
  process.exit(0);
}
let cur = data;
for (const seg of segments) {
  if (cur !== null && typeof cur === "object" && Object.prototype.hasOwnProperty.call(cur, seg)) {
    cur = cur[seg];
  } else {
    console.log("<absent>");
    process.exit(0);
  }
}
function canon(v) {
  if (Array.isArray(v)) return v.map(canon);
  if (v !== null && typeof v === "object") {
    const out = {};
    for (const k of Object.keys(v).sort()) out[k] = canon(v[k]);
    return out;
  }
  return v;
}
console.log(JSON.stringify(canon(cur)));
' "$1"
}

# Joins the newline-separated override keys on stdin with $1, for display. A
# `pnpm.overrides` key may contain a space (`cross-spawn@>=7.0.0 <7.1.0`), so
# keys are carried one per line and never word-split.
join_keys() {
  awk -v sep="$1" 'NR > 1 { printf "%s", sep } { printf "%s", $0 }'
}

# Drift of a target package.json (stdin) against the canonical copy ($1):
# prints `missing <key>`, `superseded <key>`, `looser <key>` and `wider <key>`
# lines.
# Superseded = a `pkg@<X` key the canonical lacks, for a package the canonical
# carries as `pkg@<Y` with Y > X (mirrors apply_overrides_floor). Looser = a key
# both hold, both values plain `>=A` or `>=A <B` ranges, and the target's admits
# a version the canonical one excludes; no other value form is judged. Wider =
# the looser keys a round rewrites (#2642): strictly wider than canonical, so
# floor no higher and upper bound absent or no lower (mirrors
# apply_overrides_floor). A looser key that is not wider has a higher floor or
# a lower upper bound, and is only reported. Exits 3 on bad JSON.
overrides_drift() {
  node -e '
  const fs = require("fs")
let s = ""
process.stdin.on("data", (d) => (s += d)).on("end", () => {
  try {
    const cur = (JSON.parse(s).pnpm || {}).overrides || {}
    const canon = (JSON.parse(fs.readFileSync(process.argv[1], "utf8")).pnpm || {}).overrides || {}
    const parse = (k) => {
      const m = k.match(/^(@?[^@]+)@<(\d+(?:\.\d+)*)$/)
      return m ? { name: m[1], ver: m[2].split(".").map(Number) } : null
    }
    const gt = (a, b) => {
      for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
        const d = (a[i] || 0) - (b[i] || 0)
        if (d !== 0) return d > 0
      }
      return false
    }
    const cp = Object.keys(canon).map(parse).filter(Boolean)
    const missing = Object.keys(canon).filter((k) => !(k in cur))
    const superseded = Object.keys(cur).filter((k) => {
      if (k in canon) return false
      const p = parse(k)
      return p && cp.some((c) => c.name === p.name && gt(c.ver, p.ver))
    })
    const range = (v) => {
      const m = String(v).trim().match(/^>=\s*(\d+(?:\.\d+)*)(?:\s+<\s*(\d+(?:\.\d+)*))?$/)
      return m && { lo: m[1].split(".").map(Number), hi: m[2] ? m[2].split(".").map(Number) : null }
    }
    const looser = Object.keys(canon).filter((k) => {
      const a = k in cur && range(cur[k])
      const b = range(canon[k])
      if (!a || !b) return false
      return gt(b.lo, a.lo) || (b.hi !== null && (a.hi === null || gt(a.hi, b.hi)))
    })
    const wider = looser.filter((k) => {
      const a = range(cur[k])
      const b = range(canon[k])
      return !gt(a.lo, b.lo) && (a.hi === null || (b.hi !== null && !gt(b.hi, a.hi)))
    })
    for (const k of missing) console.log("missing " + k)
    for (const k of superseded) console.log("superseded " + k)
    for (const k of looser) console.log("looser " + k)
    for (const k of wider) console.log("wider " + k)
  } catch (e) {
    process.exit(3)
  }
})
' "$1"
}

# The writer half of `overridesFloor` (#1352). Mutates `$1` (the target
# package.json) in place, adding every `pnpm.overrides` key `$2` (the canonical
# copy) declares that `$1` is missing entirely. It leaves a key `$1` already has
# alone, with two narrow exceptions: a SUPERSEDED key is removed, and (#2642) a
# value STRICTLY WIDER than canonical is replaced by it -- both plain `>=A` /
# `>=A <B` ranges, the floor of `$1` no higher, its upper bound absent or no
# lower, and the two ranges different. So a rewrite can only narrow: it never
# lowers a floor, and any other value form (`^0.35.0`) is never judged. Only the
# value on that one line changes.
#
# That restriction is the whole safety argument, not an incidental limit.
# `keyMustBeUniformNote` records why writing stayed unbuilt: a one-way
# overwrite of a value that has already diverged destroys the evidence about
# which copy is right, and #1352's own `sharp` divergence (`^0.35.0` in three
# siblings, `>=0.35.0` in three others, only reconciled by hand across six PRs
# in #1380/#1381) is the worked example of that risk being real. But the risk
# is scoped to a key that is PRESENT with a value that might disagree -- it
# does not apply to a key that is simply ABSENT, because there is no existing
# value to destroy. `overridesFloor` already treats absence as the
# unambiguous defect (the `nanoid`/`js-yaml` cost this issue leads with: a
# pin the template held and six repos silently lacked, blocking every open PR
# in each for up to 38 minutes). So this function closes that half of the
# class, plus the one present-value case with no dispute in it (strictly wider,
# above), and leaves every other DIVERGENCE to `keyMustBeUniform`'s
# measure-only ratchet.
#
# Writes via a TEXTUAL SPLICE, not a `JSON.stringify`-and-rewrite, so that
# `name`/`version`/`scripts`/`dependencies` -- legitimately different in
# every repo, which is why `pnpm.overrides` could not go in `files` or
# `filesIfPresent` in the first place -- are never touched or reformatted.
# Only new lines are inserted, immediately after `"overrides": {`; every
# other byte of the file is untouched. That is precondition (3) from
# `keyMustBeUniformNote` ("confidence the JSON write does not produce a
# reformatter diff") made structural rather than merely tested.
#
# Prints the applied keys (one per line; `-key` removed, `~key` tightened) on success with something to
# apply, or nothing when the floor was already met -- both exit 0. Exits 1
# and writes nothing when it cannot be sure: `$1`/`$2` do not parse as JSON,
# `$1` has no literal `"overrides": {` line to anchor on, or a key to remove or
# tighten is not found on exactly one line of its own. A
# repo with `pnpm.overrides` expressed any other way (multi-line values,
# unusual spacing before the brace) is exactly the case a regex should not
# guess at, so it refuses rather than risk a corrupt write.
# The JS body is indented two spaces throughout, deliberately: a line that is
# a bare `}` at column zero is indistinguishable, to a naive line-scanner,
# from this shell function's own closing brace, and
# `shared-sync-overrides-delivery.test.ts` extracts this function the same
# way `shared-sync-ship-guard.test.ts` extracts `require_staged_worktree` --
# by finding the first line that reads exactly `}`. Keeping every JS-level
# brace indented is what makes that extraction find the right one.
apply_overrides_floor() {
  node -e '
  const fs = require("fs")
  const [target, canonicalPath] = process.argv.slice(1)

  let raw, data
  try {
    raw = fs.readFileSync(target, "utf8")
    data = JSON.parse(raw)
  } catch (e) {
    console.error("target unreadable or unparsable: " + e.message)
    process.exit(1)
  }

  let canonical
  try {
    canonical = JSON.parse(fs.readFileSync(canonicalPath, "utf8"))
  } catch (e) {
    console.error("canonical unreadable or unparsable: " + e.message)
    process.exit(1)
  }

  const canonOverrides = (canonical.pnpm && canonical.pnpm.overrides) || {}
  const curOverrides = (data.pnpm && data.pnpm.overrides) || {}
  const missing = Object.keys(canonOverrides).filter((k) => !(k in curOverrides))

  // Narrow exception to "never touch an existing key": a key `pkg@<X` the
  // canonical does not carry, for a package the canonical carries as
  // `pkg@<Y` with Y > X, is SUPERSEDED (the template raised the floor by
  // introducing a new key). Left in place beside its replacement it can pin
  // the vulnerable version. Anything else existing stays untouched.
  const parse = (k) => {
    const m = k.match(/^(@?[^@]+)@<(\d+(?:\.\d+)*)$/)
    return m ? { name: m[1], ver: m[2].split(".").map(Number) } : null
  }
  const gt = (a, b) => {
    for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
      const d = (a[i] || 0) - (b[i] || 0)
      if (d !== 0) return d > 0
    }
    return false
  }
  const canonParsed = Object.keys(canonOverrides).map(parse).filter(Boolean)
  const superseded = Object.keys(curOverrides).filter((k) => {
    if (k in canonOverrides) return false
    const p = parse(k)
    return p && canonParsed.some((c) => c.name === p.name && gt(c.ver, p.ver))
  })

  // Second narrow exception (#2642): a plain range strictly wider than the
  // canonical plain range. Anything else, a higher floor included, stays.
  const range = (v) => {
    const m = String(v).trim().match(/^>=\s*(\d+(?:\.\d+)*)(?:\s+<\s*(\d+(?:\.\d+)*))?$/)
    return m && { lo: m[1].split(".").map(Number), hi: m[2] ? m[2].split(".").map(Number) : null }
  }
  const wider = Object.keys(canonOverrides).filter((k) => {
    const a = k in curOverrides && range(curOverrides[k])
    const b = range(canonOverrides[k])
    if (!a || !b) return false
    if (gt(a.lo, b.lo)) return false
    if (a.hi !== null && (b.hi === null || gt(b.hi, a.hi))) return false
    const differs = gt(b.lo, a.lo) || (a.hi === null ? b.hi !== null : gt(a.hi, b.hi))
    return differs
  })

  if (missing.length === 0 && superseded.length === 0 && wider.length === 0) {
    // Floor already met. True no-op -- exit before touching the file at all.
    process.exit(0)
  }

  let lines = raw.split("\n")
  const idx = lines.findIndex((l) => /"overrides"\s*:\s*\{/.test(l))
  if (idx === -1) {
    console.error("no \"overrides\": { line found -- refusing a synthetic insert")
    process.exit(1)
  }

  // Match the existing block'"'"'s indentation rather than assuming one, so a
  // repo that reformats with a different width still gets a clean insert.
  let indent = "    "
  for (let i = idx + 1; i < lines.length; i += 1) {
    const m = lines[i].match(/^(\s+)"/)
    if (m) {
      indent = m[1]
      break
    }
  }

  // The line of an entry inside the block: exactly one, else refuse. Group 1
  // is everything before the value, group 2 the comma and line ending.
  const locate = (k, what) => {
    const key = JSON.stringify(k).replace(/[.*+?^${}()|[\]\\]/g, "\\$&")
    const re = new RegExp("^(\\s*" + key + "\\s*:\\s*)\"[^\"]*\"(\\s*,?\\s*)$")
    const hits = lines.map((l, i) => (re.test(l) ? i : -1)).filter((i) => i > idx)
    if (hits.length !== 1) {
      console.error("cannot locate " + what + " key " + k + " on a single line -- refusing")
      process.exit(1)
    }
    return { at: hits[0], m: lines[hits[0]].match(re) }
  }

  // Replace only the value of each wider entry.
  for (const k of wider) {
    const { at, m } = locate(k, "wider")
    lines[at] = m[1] + JSON.stringify(canonOverrides[k]) + m[2]
  }

  const newLines = missing.map((k) => indent + JSON.stringify(k) + ": " + JSON.stringify(canonOverrides[k]) + ",")
  lines.splice(idx + 1, 0, ...newLines)

  // Remove each superseded key: exactly one single-line entry, else refuse.
  for (const k of superseded) {
    const { at } = locate(k, "superseded")
    const hadComma = /,\s*$/.test(lines[at])
    lines.splice(at, 1)
    // Removed the last entry: the previous entry must lose its comma.
    if (!hadComma && at - 1 > idx) lines[at - 1] = lines[at - 1].replace(/,(\s*)$/, "$1")
  }
  const out = lines.join("\n")

  // Verify before writing: re-parse the spliced text and confirm every
  // missing key now reads exactly the canonical value. A splice that LOOKS
  // right and is not would be worse than refusing outright.
  let check
  try {
    check = JSON.parse(out)
  } catch (e) {
    console.error("post-splice content is not valid JSON -- refusing to write: " + e.message)
    process.exit(1)
  }
  const nowOverrides = (check.pnpm && check.pnpm.overrides) || {}
  for (const k of superseded) {
    if (k in nowOverrides) {
      console.error("post-splice verification failed: superseded key " + k + " still present")
      process.exit(1)
    }
  }
  for (const k of missing.concat(wider)) {
    if (JSON.stringify(nowOverrides[k]) !== JSON.stringify(canonOverrides[k])) {
      console.error("post-splice verification failed for key " + k)
      process.exit(1)
    }
  }

  fs.writeFileSync(target, out)
  console.log(missing.concat(superseded.map((k) => "-" + k), wider.map((k) => "~" + k)).join("\n"))
' "$1" "$2"
}

drifted=0
synced=0
current=0
failed=0
considered=0
# A drifted repo that already carries an OPEN sync PR is a distinct condition
# from ordinary drift (biffo-template#2004 defect 2): nothing merges these PRs
# automatically, so one left untouched round after round falls BEHIND its base
# and, once base has moved far enough past it, goes DIRTY -- a real merge
# conflict that then needs hand work to recover. `rotting` counts how many were
# already in that state when this round started (see the survey loop below);
# `rotting_refreshed` counts how many had their branch rebuilt onto the current
# base THIS round regardless of whether today's candidate content passed
# rehearsal in that repo (see refresh_rotting_pr below) -- refusing to refresh
# an already-open channel on a rehearsal failure is what let the branch rot in
# the first place, and is a different thing from refusing to open a NEW one.
rotting=0
rotting_refreshed=0

# Field separator for the two state files below. A literal tab in a `grep`
# pattern or a `${var%%...}` expansion is invisible in a diff and one editor
# away from becoming spaces.
TAB=$(printf '\t')

applies() {
  # Declared exclusions first -- see EXCLUDES above. Reported, never silent.
  for x in $EXCLUDES; do [ "$(basename "$1")" = "$x" ] && return 1; done
  # Instances are NOT in scope: they carry biffo.core.json and a
  # core-manifest.json, so `biffo core upgrade` three-way-merges these paths
  # into them. Two mechanisms writing the same files would fight, and the
  # core-ownership guard would refuse this script's commit anyway -- correctly,
  # since these are template-owned paths in an instance.
  [ -f "$1/biffo.core.json" ] && return 1
  for m in $MARKERS; do [ -f "$1/$m" ] && return 0; done
  # Also: any repo already receiving shared distribution. The runner repos and
  # tabsii-map have neither marker but are in scope, and a
  # mechanism that distributes a file once and then stops tracking it is the
  # drift this script exists to end -- it would have recreated the exact hole in
  # the exact repos nobody watches.
  #
  # This clause used to test `scripts/verify.sh`, and #1241 moved that file into
  # the CLI package and swept the copies. It was therefore DEAD, and dead in the
  # most misleading way available: all four repos still resolved because their
  # local working trees carried a `verify.sh` that no longer exists on their
  # `origin/dev` -- and all four are checkouts `checkout-audit.sh` reports as
  # parked or behind. The next `git pull` in any of them would have dropped it
  # out of scope silently, shrinking the denominator with no error, which is the
  # #1145 shape AGENTS.md section 2 names: a check that cannot evaluate an input
  # drops it and reports the remainder as the whole.
  #
  # `scripts/biffo.sh` is the successor because it is the bridge every satellite
  # holds and the first entry in `files` -- "already receiving distribution" is
  # exactly what the old clause meant by "already carrying the gate".
  #
  # Read from `origin/<base>`, NOT the working tree, and that distinction is the
  # whole point rather than a detail. #1290 swapped the filename in this clause
  # and kept the `[ -f ... ]`, which dropped all four marker-less repos out of
  # scope on the very next run: their checkouts are parked on `main` or behind
  # (`checkout-audit.sh` reports every one of them), so they hold the PREVIOUS
  # generation's `scripts/verify.sh` and not the bridge. The round went from 14
  # repos to 10 in silence.
  #
  # That is the same defect the swap was meant to fix, one filename later: a
  # scope test against a working tree measures whoever last ran `git pull` on
  # this machine, not the estate. `shared-files.json`'s `mustBeUniform` note
  # already records the identical lesson from the other direction -- it reads
  # `origin/<base>` refs precisely so a stale checkout cannot move the number --
  # and this clause should have been written that way to begin with.
  #
  # The working tree stays as a fallback for a clone with no fetched origin,
  # where the ref genuinely cannot be read and refusing scope would be worse.
  _base=$(resolve_base "$1")
  git -C "$1" rev-parse -q --verify "origin/$_base:scripts/biffo.sh" >/dev/null 2>&1 && return 0
  [ -f "$1/scripts/biffo.sh" ] && return 0
  return 1
}

# Which skeleton is the canonical source of `filesFromSkeleton` entries for this
# repo. Resolved from the repo's own marker, so a plugin repo gets the plugin
# skeleton's ruleset and a sibling gets the sibling one.
#
#   $1  repo directory
#   $2  optional git ref to read the markers from. diff_files must ask
#       origin/<base> (there is no worktree yet, and the primary checkout may be
#       parked anywhere); stage_repo asks the staged worktree, which IS
#       origin/<base>. Reading markers off whichever branch a clone happens to be
#       sitting on is how a drift report ends up describing a different repo than
#       the one that ships.
#
# Repos with NEITHER marker fall through to $SKELETON_DEFAULT. They are in scope
# via the `scripts/biffo.sh` clause in applies() -- the runner repos and
# tabsii-map (tabsii-data-model-design is in `excludes`, out of every upgrade path
# since 2026-10-10) -- and the satellite ruleset applies to them
# unchanged: it is dev-branch, worktrees, commits, PRs, never-merge-red, honest
# pushes and security, with no deploy clause for a repo without a deploy to trim.
skeleton_for() {
  for _pair in $SKELETON_FOR; do
    _marker=${_pair%%=*}
    _skel=${_pair#*=}
    if [ -n "${2:-}" ]; then
      git -C "$1" cat-file -e "$2:$_marker" 2>/dev/null && { printf '%s' "$_skel"; return 0; }
    else
      [ -f "$1/$_marker" ] && { printf '%s' "$_skel"; return 0; }
    fi
  done
  printf '%s' "$SKELETON_DEFAULT"
}

# Does this repo fall inside a `filesFromSkeleton` entry's marker scope (#1445)?
#
#   $1  repo directory
#   $2  comma-separated marker list, or `*` for unscoped
#   $3  optional git ref to read markers from -- same reason skeleton_for takes
#       one: reading markers off whichever branch a clone is parked on describes
#       a different repo than the one that ships.
#
# `*` admits everything, which is what every pre-#1445 entry means and why the
# change is backward compatible. Otherwise the repo must carry one of the named
# markers -- so a repo with NEITHER, which skeleton_for correctly resolves to
# $SKELETON_DEFAULT for AGENTS.md's sake, is excluded from sibling-shaped
# entries rather than silently treated as a sibling.
in_marker_scope() {
  [ "$2" = "*" ] && return 0
  _saved_ifs=$IFS
  IFS=,
  for _mk in $2; do
    IFS=$_saved_ifs
    if [ -n "${3:-}" ]; then
      git -C "$1" cat-file -e "$3:$_mk" 2>/dev/null && return 0
    else
      [ -f "$1/$_mk" ] && return 0
    fi
    IFS=,
  done
  IFS=$_saved_ifs
  return 1
}

# Is `$1` (a repo or worktree directory) named in a `filesFromSkeleton` `sync`
# entry's declared `exceptions` map (#2051)? `$2` is that entry's comma-
# separated exceptions field from $FROM_SKELETON -- `-` when the entry
# declares none, which can never match a real directory basename, so callers
# need no separate "none declared" branch.
#
# Matched by basename, the same identifier `EXCLUDES` already uses (see its
# check a few lines below this function's own vintage) -- there is no other
# stable, human-typable name for "this one satellite" available to a manifest
# that never clones anything itself.
#
# A match makes the WHOLE entry inert for this repo: not reported as drift,
# not created if absent, not overwritten if present. That is deliberately
# broader than "keep the diverged content" -- it is "this repo is out of
# scope for this path, the same as failing marker_scope", so a repo that
# later loses its own copy is not silently handed the canonical one back.
in_skeleton_exceptions() {
  case ",$2," in
    *",$(basename "$1"),"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Fail closed on a manifest that names a source which is not there. `cp` writes
# its complaint to a stderr this script discards, so the repo would receive
# nothing while the run reported success -- the silent-empty-copy failure
# shared-files-parity.test.ts's `filesIfPresent` assertions were written for.
# Checked here too, against every skeleton the marker table can select, because
# the test proves the template's manifest and this proves whatever manifest is
# actually being run.
if [ -n "$FROM_SKELETON" ]; then
  for _pair in $SKELETON_FOR $(printf 'x=%s' "$SKELETON_DEFAULT"); do
    _skel=${_pair#*=}
    [ -n "$_skel" ] || continue
    for _entry in $FROM_SKELETON; do
      _target=${_entry%%=*}
      _rest=${_entry#*=}
      _mode=${_rest%%=*}
      _rest=${_rest#*=}
      _markers=${_rest%%=*}
      # _exceptions (the fourth field) is not validated here: this loop checks
      # the manifest against the skeletons, not against any real repo, and a
      # repo basename cannot be confirmed to exist without cloning it.
      case "$_mode" in
        sync|seed) ;;
        *) echo "filesFromSkeleton['$_target'] must be 'sync' or 'seed', got '$_mode'" >&2; exit 2 ;;
      esac
      # Only require the source in skeletons this entry can actually be
      # delivered from. A scoped entry naming only `biffo.sibling.json` has no
      # business being present in plugin-template, and demanding it there would
      # force exactly the inert-placeholder busywork the scoping removes.
      _skel_marker=""
      for _p in $SKELETON_FOR; do
        [ "${_p#*=}" = "$_skel" ] && _skel_marker=${_p%%=*} && break
      done
      if [ "$_markers" != "*" ] && [ -n "$_skel_marker" ]; then
        case ",$_markers," in *",$_skel_marker,"*) ;; *) continue ;; esac
      fi
      [ -f "$TEMPLATE_ROOT/_skeletons/$_skel/$_target" ] || {
        echo "filesFromSkeleton names _skeletons/$_skel/$_target, which does not exist" >&2
        exit 2
      }
    done
  done
fi

# Which branch a repo's shared-set comparisons read against: `dev` if it has
# one, else whatever `origin/HEAD` resolves to, else whatever the clone
# happens to be on. `dev` first, per AGENTS.md section 2 -- it is the
# integration branch in every Biffo repo. `origin/HEAD` is NOT a substitute:
# it points at `main` in several clones, and `main` is a stale release branch
# that legitimately does not carry these files.
#
# Factored out of `diff_files` so `applicable_repo_list` below -- which the
# mustBeUniform ratchet and --candidates both need, and neither of which is
# the drift check -- resolves the SAME branch the same way, rather than a
# second copy of this logic drifting from the first.
resolve_base() {
  d="$1"
  if git -C "$d" rev-parse --verify --quiet origin/dev >/dev/null 2>&1; then
    echo dev
    return
  fi
  b=$(git -C "$d" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')
  [ -n "$b" ] || b=$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null)
  echo "$b"
}

# True if `$f` is one of the Python-only guard scripts in `requiresPython`
# (shared-files.json). Plain linear scan over a handful of paths -- same
# idiom as $FILES/$CONDITIONAL, word-split on whitespace, which is safe
# because none of these paths contain one.
is_python_only() {
  f="$1"
  for rp in $REQUIRES_PYTHON; do
    [ "$rp" = "$f" ] && return 0
  done
  return 1
}

# Whether `$d` has Python anywhere in its tree at `origin/$base` -- a
# `pyproject.toml` at any depth, not just the root (mirrors scripts/verify.sh's
# `py_dirs()`, which exists because the root-only version of this exact check
# silently skipped every sibling's `services/api/pyproject.toml`, #855).
#
# Reads git objects at `origin/$base`, never the working tree, for the same
# reason `diff_files` below does: a clone that has not been pulled must not
# make this check pass or fail differently from what the remote actually
# holds (see that function's header comment -- this was fixed once already,
# for the file-drift check itself, after a stale checkout reported twelve
# current repos as DRIFTED).
#
# `git ls-tree | grep -q` used to fold TWO different exit statuses into one --
# grep's, since it is the last command in the pipe. That is the exact
# `cmd | tail` trap AGENTS.md's own "Checking exit status through a pipe"
# section names: a `git ls-tree` that fails for ANY reason (a transient lock,
# a resource hiccup under a loaded runner -- the fetch immediately before every
# call site already handles the ref genuinely not existing, via $UNFETCHABLE
# in diff_files and stage_repo's own `|| return 1`) hands grep an EMPTY
# stdin, grep correctly finds no match on nothing, and the function reports
# "no python" -- indistinguishable from a real Python-less repo. That is a
# silent fail-open in the direction that costs the most: it makes `stage_repo`
# skip a real Python-only guard script for a repo that DOES have Python,
# rather than the harmless direction (briefly delivering dead content to a
# repo that does not, which the next round's `has_python` call corrects).
# `git`'s own exit status is now checked on its own terms, before grep ever
# runs, and a failure there is treated as "cannot tell, so do not withhold" --
# the same fail-closed posture the reduction guard elsewhere in this file
# already takes for irreversible actions.
has_python() {
  d="$1"
  base="$2"
  # quotePath=false: a quoted non-ASCII path ends in `"` and would not match.
  _hp_tree=$(git -c core.quotePath=false -C "$d" ls-tree -r --name-only "origin/$base" 2>/dev/null)
  _hp_rc=$?
  [ "$_hp_rc" -eq 0 ] || return 0
  printf '%s\n' "$_hp_tree" | grep -q '\(^\|/\)pyproject\.toml$'
}

# Copies a repo with NO Python still holds of `requiresPython` paths. The skip
# above meant a copy delivered before it existed (#1958) was never updated,
# removed or reported. One line per held path:
#
#   remove<TAB>path           deleted by this round's sync PR
#   keep<TAB>path<TAB>why     reported only
#
# Prints nothing unless `has_python` says no, which it only does after a
# SUCCESSFUL tree read -- a failed `git ls-tree` removes nothing.
python_leftovers() {
  _pl_d="$1"
  _pl_ref="origin/$2"
  has_python "$_pl_d" "$2" && return 0
  _pl_remove=""
  _pl_keep=""
  for _pl_f in $REQUIRES_PYTHON; do
    git -C "$_pl_d" cat-file -e "$_pl_ref:$_pl_f" 2>/dev/null || continue
    # A repo may own an interpreter pin for its own reasons.
    if [ "$_pl_f" = .python-version ] && ! sync_delivered "$_pl_d" "$_pl_ref" "$_pl_f"; then
      _pl_keep="$_pl_keep$_pl_f$(printf '\t')the sync cannot be shown to have delivered it
"
      continue
    fi
    _pl_remove="$_pl_remove $_pl_f"
  done
  # Repeat until nothing changes: a file that is kept because something calls it
  # is itself a caller of whatever it calls.
  _pl_changed=1
  while [ -n "$_pl_changed" ]; do
    _pl_changed=""
    _pl_next=""
    for _pl_f in $_pl_remove; do
      if _pl_by=$(called_by "$_pl_d" "$_pl_ref" "$_pl_f" "$_pl_remove"); then
        _pl_keep="$_pl_keep$_pl_f$(printf '\t')$_pl_by
"
        _pl_changed=1
      else
        _pl_next="$_pl_next $_pl_f"
      fi
    done
    _pl_remove="$_pl_next"
  done
  for _pl_f in $_pl_remove; do
    printf 'remove\t%s\n' "$_pl_f"
  done
  printf '%s' "$_pl_keep" | while IFS= read -r _pl_line; do
    printf 'keep\t%s\n' "$_pl_line"
  done
}

# True only if the LAST commit to touch `$3` at `$2` is a sync commit (a squash
# merge appends ` (#N)` to the subject). Edited since, or hand-written: no. A
# shallow clone's boundary commit appears to add every file, so it proves
# nothing.
sync_delivered() {
  _sd_sha=$(git -C "$1" log -1 --format=%H "$2" -- "$3" 2>/dev/null) || return 1
  [ -n "$_sd_sha" ] || return 1
  if [ "$(git -C "$1" rev-parse --is-shallow-repository 2>/dev/null)" != false ]; then
    git -C "$1" rev-parse -q --verify "$_sd_sha^" >/dev/null 2>&1 || return 1
  fi
  case "$(git -C "$1" log -1 --format=%s "$_sd_sha" 2>/dev/null)" in
    "chore(shared): sync template-shared files"*) return 0 ;;
  esac
  return 1
}

# True (and says by what) if the repo's own workflows or scripts at `$2` name
# `$3` outside a comment line. `$4` lists the removal candidates, whose
# references to themselves and each other do not count. A search that fails
# counts as called: deleting on "cannot tell" is the wrong direction.
called_by() {
  _cb_hits=$(git -C "$1" grep -I -F -e "$(basename "$3")" "$2" -- \
    '.github' '.githooks' '.husky' ':(glob)**/scripts/**' \
    '*.sh' '*.bash' '*.js' '*.cjs' '*.mjs' '*.ts' '*.yml' '*.yaml' \
    '*package.json' '*Makefile' '*justfile' '*Dockerfile' 2>/dev/null)
  _cb_rc=$?
  [ "$_cb_rc" -eq 1 ] && return 1
  if [ "$_cb_rc" -ne 0 ]; then
    printf 'could not search the repo for callers'
    return 0
  fi
  _cb_by=$(printf '%s\n' "$_cb_hits" | CB_REF="$2:" CB_SKIP="$4" awk '
    BEGIN { n = split(ENVIRON["CB_SKIP"], a, " "); for (i = 1; i <= n; i++) skip[a[i]] = 1 }
    {
      line = substr($0, length(ENVIRON["CB_REF"]) + 1)
      i = index(line, ":")
      path = substr(line, 1, i - 1)
      text = substr(line, i + 1)
      if (path in skip) next
      if (text ~ /^[[:space:]]*(#|\/\/|\/\*|\*[[:space:]])/) next
      print path
      exit
    }')
  [ -n "$_cb_by" ] || return 1
  printf 'still called by %s' "$_cb_by"
}

# Sentinel `diff_files` returns when the clone could not be fetched at all,
# as distinct from its files having drifted. Deliberately not a valid path.
UNFETCHABLE='__fetch-failed__'

# Which of the shared files differ in this repo. Missing counts as drifted: a
# repo that never received a file is exactly as unprotected as one holding a
# stale copy, and reporting them differently invites triaging only the second.
diff_files() {
  d="$1"
  out=""
  # Compare against the REPO's integration branch, not the local working copy.
  #
  # The first version read "$d/$f" straight off disk, so a clone that had not
  # been pulled reported DRIFTED for twelve repos that were entirely current --
  # right after their sync PRs merged. The question is "is this repository
  # current", not "is my laptop current", and a drift detector that fires on a
  # stale checkout is one you learn to ignore.
  # --prune, or a merged sync PR breaks this repo's sync permanently (#943).
  # GitHub deletes chore/sync-shared when the PR merges; a plain fetch leaves the
  # local refs/remotes/origin/chore/sync-shared behind, and --force-with-lease
  # below then compares against a ref the remote no longer has and refuses with
  # "stale info". Measured on biffo-runners and tabsii-data-model-design today:
  # both had a tracking ref for a branch that was gone, and both failed every run
  # until pruned. Success was self-limiting -- the first merge poisoned the next
  # sync.
  # `2>/dev/null` used to hide the one failure that matters here. A clone whose
  # refspec is pinned to a branch the remote no longer has — a `--single-branch`
  # clone of `main` after the `main` -> `dev` migration (#1145) — fails with
  # `fatal: couldn't find remote ref refs/heads/main` and therefore **prunes
  # nothing**, so the dead `refs/remotes/origin/main` survives. Everything
  # downstream then reads a ref that no longer exists on the remote: the files
  # are reported against a frozen commit, and phase 2 pushes toward a branch
  # that is gone. Swallowing the error is what makes that silent.
  if ! fetch_err=$(git -C "$d" fetch origin --prune 2>&1); then
    echo "$UNFETCHABLE$(printf '\t')$(printf '%s' "$fetch_err" | tr '\n' ' ')"
    return 0
  fi
  base=$(resolve_base "$d")
  # Computed once per repo, not per file: a Python-only guard script (#1958,
  # requiresPython) is skipped entirely for a repo with no Python anywhere in
  # its tree -- absent is not drift there, the same posture $CONDITIONAL takes
  # below, because such a repo can never execute one and re-reporting it every
  # round just re-delivers dead content forever.
  repo_has_python=1
  has_python "$d" "$base" && repo_has_python=0
  for f in $FILES; do
    if is_python_only "$f" && [ "$repo_has_python" -ne 0 ]; then
      continue
    fi
    remote=$(git -C "$d" show "origin/$base:$f" 2>/dev/null)
    if [ -z "$remote" ]; then
      out="$out $f(missing)"
    elif [ "$remote" != "$(cat "$TEMPLATE_ROOT/$f")" ]; then
      out="$out $f"
    fi
  done
  # Removable leftovers are drift: that is what makes the repo a ship target.
  # Report-only ones are printed by the survey loop and are not.
  out="$out$(python_leftovers "$d" "$base" | while IFS="$TAB" read -r _verb _path _why; do
    [ "$_verb" != remove ] || printf ' %s(no-python:remove)' "$_path"
  done)"
  # Conditional files: absent is NOT drift. A repo with no frontend is not
  # behind on a frontend file, and reporting it as such would make `--check`
  # permanently red in five repos that can never satisfy it.
  if [ -n "$CONDITIONAL" ]; then
    # Captured rather than printed: the `while` runs in a subshell (it is on the
    # right of a pipe), so it cannot append to `$out` directly, and printing
    # straight to stdout would interleave ahead of the line below.
    out="$out$(printf '%s\n' "$CONDITIONAL" | while IFS="$TAB" read -r target source; do
      [ -n "$target" ] || continue
      remote=$(git -C "$d" show "origin/$base:$target" 2>/dev/null)
      [ -n "$remote" ] || continue
      [ "$remote" = "$(cat "$TEMPLATE_ROOT/$source")" ] || printf ' %s' "$target"
    done)"
  fi
  # Skeleton-sourced files. `sync` behaves like `files` -- missing or differing is
  # drift. `seed` reports ONLY missing: a differing copy is the repo exercising
  # the ownership `seed` exists to grant it, and reporting that as drift would
  # make --check permanently red in every repo that wrote its own identity
  # paragraph, i.e. exactly the repos that did the right thing.
  if [ -n "$FROM_SKELETON" ]; then
    skel=$(skeleton_for "$d" "origin/$base")
    for entry in $FROM_SKELETON; do
      target=${entry%%=*}
      _rest=${entry#*=}
      mode=${_rest%%=*}
      _rest=${_rest#*=}
      markers=${_rest%%=*}
      exceptions=${_rest#*=}
      # Out of scope is NOT drift (#1445). A repo this entry was never meant for
      # must not be reported missing it, or the report grows a permanent red
      # nobody can clear and people stop reading it.
      in_marker_scope "$d" "$markers" "origin/$base" || continue
      # A repo with a declared exception (#2051) is not drift either, by the
      # same reasoning: it has a documented, owner-approved reason its copy
      # cannot be byte-identical, so reporting it would be exactly the
      # permanent-red-nobody-can-clear failure the marker-scope check above
      # already exists to avoid.
      in_skeleton_exceptions "$d" "$exceptions" && continue
      remote=$(git -C "$d" show "origin/$base:$target" 2>/dev/null)
      if [ -z "$remote" ]; then
        out="$out $target(missing)"
      elif [ "$mode" = sync ] &&
        [ "$remote" != "$(cat "$TEMPLATE_ROOT/_skeletons/$skel/$target")" ]; then
        out="$out $target"
      fi
    done
  fi
  # `overridesFloor`: a repo holding the target file but MISSING a key the
  # canonical copy declares is drift, same as a missing `files` entry -- an
  # absent security pin is exactly as unprotected as a stale one. A repo
  # that does not hold the target at all (no frontend) is not drift, same
  # rule `CONDITIONAL` above already applies. This is what makes such a repo
  # a SHIP TARGET even when every other list reports it current -- without
  # it, `stage_repo`'s splice below would never run, because the survey loop
  # only stages a repo `diff_files` already called drifted. A `wider` value is
  # drift for the same reason: a round rewrites it (#2642). A `looser` value
  # that is not wider is not: a round cannot fix it (`--check` reports it).
  if [ -n "$OVERRIDES_FLOOR" ]; then
    out="$out$(printf '%s\n' "$OVERRIDES_FLOOR" | while IFS="$TAB" read -r target canonical; do
      [ -n "$target" ] || continue
      remote=$(git -C "$d" show "origin/$base:$target" 2>/dev/null)
      [ -n "$remote" ] || continue
      _drift=$(printf '%s' "$remote" | overrides_drift "$TEMPLATE_ROOT/$canonical" 2>/dev/null) || _drift=""
      missing=$(printf '%s\n' "$_drift" | sed -n 's/^missing //p')
      _sup=$(printf '%s\n' "$_drift" | sed -n 's/^superseded //p')
      [ -n "$_sup" ] && printf ' %s(overrides-superseded:%s)' "$target" "$(printf '%s' "$_sup" | join_keys ,)"
      [ -n "$missing" ] && printf ' %s(overrides:%s)' "$target" "$(printf '%s' "$missing" | join_keys ,)"
      _wider=$(printf '%s\n' "$_drift" | sed -n 's/^wider //p')
      [ -n "$_wider" ] && printf ' %s(overrides-wider:%s)' "$target" "$(printf '%s' "$_wider" | join_keys ,)"
    done)"
  fi
  echo "$out"
}

repo_slug() {
  # Lower-case FIRST, then extract/strip. GitHub slugs are case-insensitive,
  # and doing this the other way round -- extract, strip a literal (therefore
  # case-sensitive) `.git`, lower-case last -- leaves an upper-cased `.GIT`
  # suffix un-stripped, so two URLs differing only in case resolve to
  # DIFFERENT slugs (`foo/bar` vs `foo/bar.git`) instead of the same one.
  # Caught live by shared-sync-template-clone-identity.test.ts (#1843).
  git -C "$1" remote get-url "${2:-origin}" 2>/dev/null |
    tr '[:upper:]' '[:lower:]' |
    sed -E 's#.*[:/]([^/]+/[^/]+)$#\1#; s#\.git$##'
}

# The absolute path of a working tree's shared git directory, which is the same
# for a primary checkout and every worktree linked to it -- i.e. an identity for
# the REPOSITORY rather than for one of its working trees.
repo_dir() {
  (cd "$1" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd)
}

TEMPLATE_REPO=$(repo_dir "$TEMPLATE_ROOT")
[ -n "$TEMPLATE_REPO" ] || { echo "$TEMPLATE_ROOT is not a git repository" >&2; exit 2; }

# The template's own `origin` remote, normalised to `owner/repo` by
# repo_slug() (handles both `git@host:owner/repo.git` and
# `https://host/owner/repo.git`, and lower-cases the result -- GitHub slugs
# are case-insensitive, so `KeiranHolloway/Biffo-Template` and
# `keiranholloway/biffo-template` name the same repo). Empty when the
# template checkout has no `origin` remote at all -- CI's detached-merge-ref
# checkout is one such case -- in which case is_template_dir() below falls
# back to the git-common-dir check alone rather than matching every
# remote-less directory against every other.
TEMPLATE_REMOTE_SLUG=$(repo_slug "$TEMPLATE_ROOT")

# Is $1 "the template", for the purpose of excluding it from the estate walk?
#
# biffo-template#1785 fixed this for a WORKTREE of the real checkout:
# `repo_dir()` (git-common-dir) is an identity for one working tree, and a
# worktree shares its primary's `.git`, so it matches.
#
# biffo-template#1841 is the other gap in the same exclusion: an
# INDEPENDENT second `git clone` of the template's own GitHub remote, sitting
# anywhere directly under $ESTATE, gets its own `.git` -- a different
# git-common-dir -- so the worktree check alone never fires for it, and
# `applies()` then accepts it as a satellite because it carries the same
# `scripts/biffo.sh` bridge any template clone does. Matching by remote
# identity in ADDITION to git-common-dir catches both shapes: a worktree of
# the real checkout (same git-common-dir, remote match is redundant) and an
# independent clone of the same remote (different git-common-dir, but the
# same resolved owner/repo).
#
# biffo-template#1843 is the residual gap in *that* fix, found live against
# #1841's own diff: the comparison was a bare case-sensitive `[ = ]`, and the
# only short-circuit was on the TEMPLATE side having no `origin` -- not on the
# CANDIDATE side. Two real shapes fell through:
#
#   1. A case-differing origin URL for the SAME repo (GitHub is
#      case-insensitive: `KeiranHolloway/Biffo-Template` and
#      `keiranholloway/biffo-template` resolve to one repository). repo_slug()
#      now lower-cases its output, so this compares equal.
#   2. A candidate clone whose `origin` remote was renamed away (e.g. to
#      `upstream` -- exactly the shape of #1841's own abandoned scratch
#      clone). `repo_slug "$1"` alone only ever asks for a remote literally
#      named `origin`, so a renamed remote made it return empty and the
#      comparison silently read as "not the template" instead of "cannot
#      tell". Checking every remote name the candidate carries (not just
#      `origin`) closes this without inventing a new short-circuit: a clone
#      with NO remotes at all still falls through to `return 1`, same as
#      before.
#
# Both shapes previously reproduced #1841's exact symptom one layer down:
# accepted by applies() as an ordinary satellite, then failing to fetch,
# aborting the whole shipping round fail-closed.
is_template_dir() {
  [ "$(repo_dir "$1")" = "$TEMPLATE_REPO" ] && return 0
  [ -n "$TEMPLATE_REMOTE_SLUG" ] || return 1
  local _remote
  for _remote in $(git -C "$1" remote 2>/dev/null); do
    [ "$(repo_slug "$1" "$_remote")" = "$TEMPLATE_REMOTE_SLUG" ] && return 0
  done
  return 1
}

# Refuse to ship from a stale template checkout.
#
# This mechanism reads the SATELLITE side from `origin/<base>` refs, never a
# working tree -- deliberately, because a stale checkout on the measuring
# machine once produced a fake 4-variant reading of api-client.ts. The TEMPLATE
# side had no such protection: every file distributed, and every comparison
# `--check` makes, is read from `$TEMPLATE_ROOT` -- whatever tree you happen to
# be standing in.
#
# That asymmetry bit three times in one session on 2026-08-03:
#   - `--check` reported `1 current` against a manifest two commits old, which
#     is a true statement about the wrong question;
#   - a sweep shipped the PREVIOUS .githooks/pre-push and scripts/verify.sh to
#     14 repos, which would have deleted a guard script while leaving the
#     `[ -f ... ]` caller that warns and continues -- silently disabling the
#     force-push guard estate-wide;
#   - and both times the output looked confident and well-formed, because being
#     behind produces a wrong ANSWER rather than an error.
#
# Only enforced when HEAD is on the integration branch: CI checks out a detached
# merge ref, and a feature branch is a legitimate place to test an unmerged
# change. Exit 2 is "cannot tell", the same convention wait-for-checks.sh and
# branch-health.sh use, and it is never a pass.
_tpl_branch=$(git -C "$TEMPLATE_ROOT" symbolic-ref --quiet --short HEAD 2>/dev/null || echo "")
if [ "$_tpl_branch" = "dev" ]; then
  # Only claim "behind" when the fetch actually SUCCEEDED. A clone that cannot
  # reach its remote still has a local `origin/dev` ref, and it can legitimately
  # be behind it -- but "you are behind, run git pull" is the wrong diagnosis
  # for a repo whose fetch just failed, and it masked the real message
  # ("cannot fetch") that shared-sync already prints for exactly that case.
  #
  # Found when #1220 stopped this suite serving a cached pass: two tests that
  # assert the fetch-failure path had been green without running. A guard that
  # answers a question it could not ask is the same defect this preflight
  # exists to catch, one level in.
  if git -C "$TEMPLATE_ROOT" fetch -q origin dev 2>/dev/null; then
    _behind=$(git -C "$TEMPLATE_ROOT" rev-list --count HEAD..origin/dev 2>/dev/null || echo 0)
  else
    _behind=0
  fi
  if [ "${_behind:-0}" -gt 0 ]; then
    echo "shared-sync: this template checkout is $_behind commit(s) behind origin/dev." >&2
    echo "  Everything it would ship, and everything --check compares against, comes from" >&2
    echo "  THIS tree. Run: git pull --ff-only origin dev" >&2
    exit 2
  fi
  # Only on the SHIPPING path. `--check`, `--candidates`, `--backfill` and
  # `--skeleton-adoption` write nothing, and refusing to report on a dirty tree
  # would block the very command you reach for while editing shared files.
  if [ "${CHECK:-0}" = 0 ] && [ "${CANDIDATES:-0}" = 0 ] && [ "${BACKFILL:-0}" = 0 ] &&
    [ "${ADOPTION:-0}" = 0 ] &&
    ! git -C "$TEMPLATE_ROOT" diff --quiet HEAD -- "$MANIFEST" scripts .githooks _skeletons 2>/dev/null; then
    echo "shared-sync: uncommitted changes to distributed paths in this checkout." >&2
    echo "  Shipping them would push content no satellite can trace to a commit." >&2
    echo "  Commit them, or stash with: git stash push -m shared-sync" >&2
    exit 2
  fi
fi

# The repos this run's scope reaches: same selection as the drift survey below
# (applies(), template excluded, --repo honoured), fetched and resolved to
# their base branch. Emitted as `label<TAB>dir<TAB>base`.
#
# A second walk of $ESTATE rather than reusing the drift survey's, because
# neither of this function's two callers -- the mustBeUniform ratchet and
# --candidates -- write anything or open a PR, and both need to run whether or
# not any `files`/`filesIfPresent`/`filesFromSkeleton` entry drifted. The
# repeated `fetch --prune` per repo is a no-op in the common case (the main
# survey below just did it) and cheap in the uncommon one.
applicable_repo_list() {
  for d in "$ESTATE"/*/; do
    d="${d%/}"
    [ -e "$d/.git" ] || continue
    is_template_dir "$d" && continue
    [ -n "$ONLY" ] && [ "$(basename "$d")" != "$ONLY" ] && continue
    applies "$d" || continue
    git -C "$d" fetch origin --prune --quiet 2>/dev/null
    printf '%s\t%s\t%s\n' "$(basename "$d")" "$d" "$(resolve_base "$d")"
  done
}

# --backfill: the OTHER discovery direction (#1109), advisory-only like
# --candidates.
#
# `--candidates` walks the satellites and asks "what do lots of repos hold that
# the manifest does not govern?". It cannot see this issue's shape at all,
# because it requires a path in >=5 repos: a file the skeleton gained last month
# lives in the one repo scaffolded since, and is invisible at 1 holder.
#
# This walks the SKELETONS and asks the reverse: "what does a skeleton ship that
# some of its repos have and others lack?". Improving a skeleton helps only
# repos scaffolded AFTERWARDS -- existing ones keep whatever it said on the day
# they were born, and until now nothing reported the difference. Four files
# (`auth-gate.tsx`, `cognito-hygiene.ts`, `identity.ts`, `branding.ts`) sat in
# the newest sibling and in none of the four older ones, and nobody had decided
# that; they were simply created earlier.
#
# ## Why PARTIAL adoption specifically, and not "absent everywhere"
#
# Reporting every skeleton path a repo lacks would be noise -- a skeleton is
# full of scaffolding that satellites rename, consume or delete at birth, and a
# report nobody can read is one nobody reads (the argument protection-audit.sh
# makes at length). Partial adoption is the crisp signal: **somebody got this
# file and somebody did not**, which is an inconsistency by construction rather
# than a judgement about what a repo ought to want. A path every applicable repo
# holds is fine; one no applicable repo holds is probably scaffolding. Between
# them is the gap this issue is about.
#
# Paths already in any of the four manifest lists are skipped -- they have a
# channel, and `--check` is the thing that reports on them.
#
# Reads `origin/<base>` via ls-tree, never a working tree, for the reason
# recorded against --check: a guard that fails on somebody's stale checkout is a
# fail-closed nuisance people learn to ignore.
#
# Exits 0 unconditionally. Backfilling is a decision -- `files` CREATES what is
# absent (`mkdir -p` + `cp` in stage_repo), so adding a path to the shared set is
# all it takes mechanically, but whether a given repo SHOULD receive a given
# file is a human call. `auth-gate.tsx` is the standing example: it interacts
# with each sibling's existing auth flow and must not be dropped in blind.
if [ -n "$BACKFILL" ]; then
  repos=$(applicable_repo_list)
  if [ -z "$repos" ]; then
    printf '\nno applicable repos found under %s\n\n' "$ESTATE"
    exit 0
  fi

  rows=$(mktemp)
  trap 'rm -f "$rows"; wt_log_run_end' EXIT
  # `<skeleton><TAB><repo><TAB><path>` for every path every applicable repo
  # holds, tagged with the skeleton that repo would be scaffolded from now.
  printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
    [ -n "$d" ] || continue
    # Only repos carrying an actual marker. `skeleton_for` falls back to
    # $SKELETON_DEFAULT for marker-less repos, and using that here would be
    # wrong rather than merely noisy: the fallback exists so `filesFromSkeleton`
    # can deliver AGENTS.md/CLAUDE.md to the runner fleets and tabsii-map
    # -- it is not a claim that those repos were
    # scaffolded from the sibling skeleton. Comparing them against its full tree
    # reported `services/api/*` as "7 have / 5 lack" across five repos that will
    # never hold a FastAPI service, drowning the 20 real gaps in 39 fictional
    # ones. A detector nobody can read is one nobody reads.
    _skel=""
    for _pair in $SKELETON_FOR; do
      _marker=${_pair%%=*}
      if git -C "$d" cat-file -e "origin/$base:${_marker}" 2>/dev/null; then
        _skel=${_pair#*=}
        break
      fi
    done
    [ -n "$_skel" ] || continue
    git -C "$d" ls-tree -r --name-only "origin/$base" 2>/dev/null |
      sed "s|^|${_skel}${TAB}${label}${TAB}|"
  done > "$rows"

  # The skeletons' own file lists, same shape: `<skeleton><TAB><path>`.
  skelrows=$(mktemp)
  trap 'rm -f "$rows" "$skelrows"; wt_log_run_end' EXIT
  # $TEMPLATE_ROOT, not $TEMPLATE_REPO: the latter is repo_dir()'s output, i.e.
  # the .git COMMON DIR, and `<...>/.git/_skeletons/*/` matches nothing. The
  # first cut of this used it and reported a confident `0 backfill gap(s)` --
  # a zero that meant "could not see the input", which is the exact defect this
  # estate keeps finding. Hence the fail-closed check below.
  for _dir in "$TEMPLATE_ROOT"/_skeletons/*/; do
    [ -d "$_dir" ] || continue
    _name=$(basename "$_dir")
    # `git ls-tree`, NOT `find`. `find` walks the WORKING TREE, so it reports
    # every gitignored artefact a skeleton happens to be carrying on this
    # machine -- a `.venv/` left behind by one diagnostic run turned this
    # report from 29 rows into **10,994**, burying every real finding under
    # site-packages. Those files are not shipped to anybody: the satellites
    # are measured with `ls-tree` against `origin/<base>` (see the comment
    # above `applicable_repo_list`), so enumerating the skeleton from a
    # checkout compared paths that can never match by construction.
    #
    # Third instance of this class in one day: `auth.ts` measured 6 variants
    # from working trees where `origin/dev` had 2, and a branch was judged
    # unpushed from a stale local ref. Read refs, not checkouts.
    git -C "$TEMPLATE_ROOT" ls-tree -r --name-only HEAD -- "_skeletons/${_name}/" |
      sed "s|^_skeletons/${_name}/||" |
      sed "s|^|${_name}${TAB}|" >> "$skelrows"
  done

  # An empty skeleton list can only mean the walk above is broken -- this repo
  # always has skeletons. Reporting "no gaps" from it would be a pass earned by
  # reading nothing.
  if [ ! -s "$skelrows" ]; then
    echo "no skeleton files found under $TEMPLATE_ROOT/_skeletons -- refusing to report zero gaps" >&2
    exit 2
  fi

  node -e '
    const fs = require("fs")
    const [manifestPath, rowsPath, skelPath] = process.argv.slice(1)
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"))
    // Already governed by a list => already triaged, one way or the other.
    const known = new Set([
      ...(manifest.files || []),
      ...Object.keys(manifest.filesIfPresent || {}),
      ...Object.keys(manifest.filesFromSkeleton || {}),
      ...Object.keys(manifest.mustBeUniform || {}),
    ])

    const split = (line) => {
      const parts = line.split("\t")
      return parts.length < 2 ? null : parts
    }

    // skeleton -> Set(path)
    const skelFiles = new Map()
    for (const line of fs.readFileSync(skelPath, "utf8").split("\n")) {
      const p = line && split(line)
      if (!p) continue
      const [skel, ...rest] = p
      const path = rest.join("\t")
      if (!path) continue
      if (!skelFiles.has(skel)) skelFiles.set(skel, new Set())
      skelFiles.get(skel).add(path)
    }

    // skeleton -> repo -> Set(path)
    const held = new Map()
    for (const line of fs.readFileSync(rowsPath, "utf8").split("\n")) {
      const p = line && split(line)
      if (!p) continue
      const [skel, repo, ...rest] = p
      const path = rest.join("\t")
      if (!path) continue
      if (!held.has(skel)) held.set(skel, new Map())
      const byRepo = held.get(skel)
      if (!byRepo.has(repo)) byRepo.set(repo, new Set())
      byRepo.get(repo).add(path)
    }

    console.log("\nskeleton backfill gaps -- paths some of a skeleton'"'"'s repos have and others lack (advisory only, #1109)")
    let total = 0
    for (const [skel, byRepo] of [...held].sort()) {
      const paths = skelFiles.get(skel)
      const repos = [...byRepo.keys()].sort()
      if (!paths || repos.length < 2) continue
      const rows = []
      for (const path of paths) {
        if (known.has(path)) continue
        const lack = repos.filter((r) => !byRepo.get(r).has(path))
        const have = repos.length - lack.length
        // Partial adoption only: everybody-has is fine, nobody-has is
        // scaffolding the repos were meant to consume or rename.
        if (have === 0 || lack.length === 0) continue
        rows.push({ path, have, lack })
      }
      rows.sort((a, b) => b.have - a.have || a.path.localeCompare(b.path))
      total += rows.length
      console.log(`\n${skel} -- ${repos.length} repos, ${paths.size} skeleton files, ${rows.length} gap(s)\n`)
      for (const r of rows) {
        console.log(`  ${r.path.padEnd(48)} ${r.have} have / ${r.lack.length} lack   ${r.lack.join(", ")}`)
      }
    }
    console.log(`\n${total} backfill gap(s) total.`)
    console.log("Nothing here fails the build. `files` creates what is absent, so backfilling is")
    console.log("\"add the path to shared-files.json\" -- but whether a repo SHOULD receive a given")
    console.log("file is a human call. See AGENTS.md section 9, \"Reconcile before you distribute\".")
  ' "$MANIFEST" "$rows" "$skelrows"
  printf '\n'
  exit 0
fi

# --skeleton-adoption: the class fix for #1271 -- see the block comment near
# the top of this file for why `--candidates` cannot see this shape.
#
# Walks the same two inputs `--backfill` does (what applicable repos hold, and
# what the skeletons own) but asks a stricter question with no threshold at
# all: for every path a repo skeleton owns, is it held by EVERY repo that
# skeleton applies to? `--backfill` deliberately drops the "0 repos have it"
# case as scaffolding noise; this mode deliberately keeps it, because for
# adoption tracking specifically, a skeleton path nobody has adopted yet is
# the loudest signal there is, not noise to filter.
#
# Advisory only, like `--candidates` and `--backfill` -- always exits 0. Some
# gaps this reports are deliberate (a per-app file that must NOT converge, or
# scaffolding meant to be deleted at birth) and that is a human decision to
# record, not something this report should guess by pattern-matching paths.
if [ -n "$ADOPTION" ]; then
  repos=$(applicable_repo_list)
  if [ -z "$repos" ]; then
    printf '\nno applicable repos found under %s\n\n' "$ESTATE"
    exit 0
  fi

  # `<skeleton><TAB><repo><TAB><path>` for every path every applicable repo
  # holds, tagged with the skeleton that repo would be scaffolded from now --
  # identical shape and reasoning to `--backfill`'s $rows above.
  rows=$(mktemp)
  trap 'rm -f "$rows"; wt_log_run_end' EXIT
  printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
    [ -n "$d" ] || continue
    _skel=""
    for _pair in $SKELETON_FOR; do
      _marker=${_pair%%=*}
      if git -C "$d" cat-file -e "origin/$base:${_marker}" 2>/dev/null; then
        _skel=${_pair#*=}
        break
      fi
    done
    # Marker-less repos are skipped, same as --backfill and for the same
    # reason: $SKELETON_DEFAULT exists so `filesFromSkeleton` can deliver
    # AGENTS.md/CLAUDE.md to the runner fleets and tabsii-map, not as a
    # claim that those repos were
    # scaffolded from a repo skeleton. Comparing them against a full skeleton
    # tree would invent gaps in repos that will never hold the paths in
    # question.
    [ -n "$_skel" ] || continue
    git -C "$d" ls-tree -r --name-only "origin/$base" 2>/dev/null |
      sed "s|^|${_skel}${TAB}${label}${TAB}|"
  done > "$rows"

  # Which `_skeletons/*/` directories are actual REPO skeletons, discovered
  # rather than named. The discriminator is "ships a CI workflow" -- the same
  # test `cli/src/lib/skeleton-governance-workflows.test.ts` uses (merged in
  # #1274) -- not a hardcoded name list. `_skeletons/registry/` is
  # plugin-registry *content* (`plugins.json` and its schema, consumed by the
  # plugin store), never scaffolded into a repo, and ships no
  # `.github/workflows/ci.yml` -- so it is excluded by what it IS rather than
  # by an exception someone has to remember to add when a new content-only
  # directory shows up under `_skeletons/`.
  skelrows=$(mktemp)
  skeltokens=$(mktemp)
  trap 'rm -f "$rows" "$skelrows" "$skeltokens"; wt_log_run_end' EXIT
  for _dir in "$TEMPLATE_ROOT"/_skeletons/*/; do
    [ -d "$_dir" ] || continue
    [ -f "$_dir/.github/workflows/ci.yml" ] || continue
    _name=$(basename "$_dir")
    # `git ls-tree`, NOT `find`. `find` walks the WORKING TREE, so it reports
    # every gitignored artefact a skeleton happens to be carrying on this
    # machine -- a `.venv/` left behind by one diagnostic run turned this
    # report from 29 rows into **10,994**, burying every real finding under
    # site-packages. Those files are not shipped to anybody: the satellites
    # are measured with `ls-tree` against `origin/<base>` (see the comment
    # above `applicable_repo_list`), so enumerating the skeleton from a
    # checkout compared paths that can never match by construction.
    #
    # Third instance of this class in one day: `auth.ts` measured 6 variants
    # from working trees where `origin/dev` had 2, and a branch was judged
    # unpushed from a stale local ref. Read refs, not checkouts.
    # `.scaffold-tokens.json` is skeleton METADATA -- it configures this very
    # report rather than shipping to a scaffolded repo, so counting it as an
    # adoption gap asks why no satellite "adopted" the config file describing
    # what gets renamed. Found by the ratchet flagging its own arrival one merge
    # after it was added: the check that verified this feature ran while the
    # file was still untracked, so `ls-tree` could not yet see it.
    git -C "$TEMPLATE_ROOT" ls-tree -r --name-only HEAD -- "_skeletons/${_name}/" |
      sed "s|^_skeletons/${_name}/||" |
      grep -v '^\.scaffold-tokens\.json$' |
      sed "s|^|${_name}${TAB}|" >> "$skelrows"
    # Tokens `biffo plugin create` rewrites when it scaffolds this skeleton.
    # A path containing one is TEMPLATE PAYLOAD: `src/example_plugin/main.py`
    # becomes `src/idea_scout/main.py` in a real plugin, so no scaffolded repo
    # can ever hold the skeleton's spelling of it. Reporting that as a 0/N
    # adoption gap is a false positive -- it is a file that did its job.
    # Declared by the skeleton, never guessed from the path, and kept honest by
    # cli/src/lib/scaffold-tokens-parity.test.ts.
    if [ -f "$_dir/.scaffold-tokens.json" ]; then
      node -e "
        const t = JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).tokens || []
        for (const tok of t) console.log(process.argv[2] + '\t' + tok)
      " "$_dir/.scaffold-tokens.json" "$_name" >> "$skeltokens"
    fi
  done

  # An empty result can only mean the discriminator or the walk above is
  # broken -- this repo always has at least the sibling and plugin skeletons,
  # and both always ship ci.yml. Reporting "nothing to report" from it would
  # be a pass earned by reading nothing, the exact shape #1218 and #1270
  # record for other fail-opens in this estate.
  if [ ! -s "$skelrows" ]; then
    echo "no repo skeletons found under $TEMPLATE_ROOT/_skeletons (ships .github/workflows/ci.yml) -- refusing to report zero gaps" >&2
    exit 2
  fi

  node -e '
    const fs = require("fs")
    const [rowsPath, skelPath, tokensPath, manifestPath] = process.argv.slice(1)

    // skeleton -> [token]; empty when a skeleton declares none.
    const tokens = new Map()
    for (const line of fs.readFileSync(tokensPath, "utf8").split("\n")) {
      const p = line && line.split("\t")
      if (!p || p.length < 2) continue
      if (!tokens.has(p[0])) tokens.set(p[0], [])
      tokens.get(p[0]).push(p[1])
    }
    const isPayload = (skel, path) => (tokens.get(skel) || []).some((t) => path.includes(t))

    // path -> baseline holder count. Pre-existing residue never blocks; only a
    // REGRESSION does. Same posture as `mustBeUniform` and the core-upgrade
    // orphan ratchet -- a guard that is red on the pre-existing set every
    // morning is one people learn to scroll past.
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"))
    const baselines = manifest.skeletonAdoption || {}

    const split = (line) => {
      const parts = line.split("\t")
      return parts.length < 2 ? null : parts
    }

    // skeleton -> Set(path)
    const skelFiles = new Map()
    for (const line of fs.readFileSync(skelPath, "utf8").split("\n")) {
      const p = line && split(line)
      if (!p) continue
      const [skel, ...rest] = p
      const path = rest.join("\t")
      if (!path) continue
      if (!skelFiles.has(skel)) skelFiles.set(skel, new Set())
      skelFiles.get(skel).add(path)
    }

    // skeleton -> repo -> Set(path)
    const held = new Map()
    for (const line of fs.readFileSync(rowsPath, "utf8").split("\n")) {
      const p = line && split(line)
      if (!p) continue
      const [skel, repo, ...rest] = p
      const path = rest.join("\t")
      if (!path) continue
      if (!held.has(skel)) held.set(skel, new Map())
      const byRepo = held.get(skel)
      if (!byRepo.has(repo)) byRepo.set(repo, new Set())
      byRepo.get(repo).add(path)
    }

    const payload = []
    const regressions = []
    const unbaselined = []
    const improvements = []
    console.log("\nskeleton adoption -- every path a skeleton owns, and whether every applicable repo holds it (advisory only, enumerated not thresholded, #1271)")
    let total = 0
    for (const [skel, byRepo] of [...held].sort()) {
      const paths = skelFiles.get(skel)
      const repos = [...byRepo.keys()].sort()
      if (!paths || repos.length === 0) continue
      const rows = []
      for (const path of paths) {
        const lack = repos.filter((r) => !byRepo.get(r).has(path))
        const have = repos.length - lack.length
        // No threshold anywhere, and -- unlike --backfill -- the 0-holders
        // case is NOT skipped. --backfill treats "nobody has it" as
        // scaffolding a repo consumes or deletes at birth; here it is the
        // clearest possible instance of "not held by all", which is the
        // whole question this mode answers.
        if (lack.length === 0) continue
        if (isPayload(skel, path)) { payload.push({ skel, path }); continue }
        rows.push({ path, have, lack })
      }
      rows.sort((a, b) => a.have - b.have || a.path.localeCompare(b.path))
      total += rows.length
      console.log(`\n${skel} -- ${repos.length} applicable repo(s), ${paths.size} skeleton path(s), ${rows.length} not held by all\n`)
      for (const r of rows) {
        const base = baselines[`${skel}:${r.path}`]
        let flag = ""
        if (base === undefined) {
          flag = "   [NEW -- no baseline]"
          unbaselined.push(`${skel}:${r.path}`)
        } else if (r.have < base) {
          flag = `   [REGRESSED from ${base}]`
          regressions.push(`${skel}:${r.path} -- ${r.have}/${repos.length}, baseline ${base}`)
        } else if (r.have > base) {
          flag = `   [IMPROVED from ${base} -- tighten the baseline]`
          improvements.push(`${skel}:${r.path} -- ${r.have}, baseline ${base}`)
        }
        console.log(`  ${r.path.padEnd(48)} ${r.have}/${repos.length} hold it   lacking: ${r.lack.join(", ")}${flag}`)
      }
    }

    if (payload.length) {
      console.log(`\ntemplate payload -- renamed by \`biffo plugin create\`, so 0 adoption is CORRECT (${payload.length} path(s))\n`)
      for (const p of payload.sort((a, b) => a.path.localeCompare(b.path))) {
        console.log(`  ${p.path.padEnd(48)} (${p.skel} rewrites this at scaffold time)`)
      }
      console.log("\n  Declared by the skeleton in .scaffold-tokens.json, never guessed from the path.")
      console.log("  Deleting these would break `biffo plugin create` -- there would be nothing to rename.")
    }

    console.log(`\n${total} skeleton-owned path(s) not held by every applicable repo.`)

    // The ratchet. Pre-existing residue never blocks; a regression does, and so
    // does a NEW unadopted path with no recorded baseline -- otherwise a
    // skeleton could gain a file nobody adopts and the gate would never notice,
    // which is the #1271 blind spot reappearing one level up.
    if (regressions.length) {
      console.log("\nADOPTION REGRESSED -- a repo that held these no longer does:")
      for (const r of regressions) console.log(`  ${r}`)
    }
    if (unbaselined.length) {
      console.log("\nNEW unadopted skeleton path(s) with no baseline in shared-files.json:")
      for (const u of unbaselined) console.log(`  ${u}`)
      console.log("  Record a baseline (or adopt it everywhere). A skeleton file nobody takes is")
      console.log("  exactly what --candidates could never see.")
    }
    if (improvements.length) {
      console.log("\nImproved -- lower these baselines, or the ratchet stops meaning anything:")
      for (const i of improvements) console.log(`  ${i}`)
    }
    if (regressions.length || unbaselined.length) process.exit(1)
  ' "$rows" "$skelrows" "$skeltokens" "$MANIFEST"
  _adoption_status=$?
  printf '\n'
  exit "$_adoption_status"
fi

# --candidates: advisory discovery, never the guard (#1108). Walks every
# applicable repo's FULL tree at its base branch -- not just the paths already
# in shared-files.json -- and reports paths held in >=5 repos that are not
# listed anywhere in the manifest, bucketed by how far apart the copies are.
# Exits 0 unconditionally: this is a question for a human to triage into
# `mustBeUniform` (diverging) or `files`/`filesIfPresent` (already uniform),
# never a build failure.
if [ -n "$CANDIDATES" ]; then
  repos=$(applicable_repo_list)
  if [ -z "$repos" ]; then
    printf '\nno applicable repos found under %s\n\n' "$ESTATE"
    exit 0
  fi

  rows=$(mktemp)
  trap 'rm -f "$rows"; wt_log_run_end' EXIT
  printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
    [ -n "$d" ] || continue
    # `ls-tree -r` lines are `<mode> <type> <sha><TAB><path>`. The sed rewrites
    # that to `<sha><TAB><path>` -- BRE, no `-E`, for the same portability
    # reason the rest of this file avoids GNU-only sed flags -- then a second
    # pass prepends the repo label. The blob SHA is the content identity: two
    # repos holding byte-identical bytes at a path always share it, so
    # counting DISTINCT shas per path is exactly counting variants, without
    # ever reading a file's bytes into this shell.
    git -C "$d" ls-tree -r "origin/$base" 2>/dev/null |
      sed "s/^[0-9]* [a-z]* \([0-9a-f]*\)${TAB}/\1${TAB}/" |
      sed "s/^/${label}${TAB}/"
  done > "$rows"

  node -e '
    const fs = require("fs")
    const [manifestPath, rowsPath, thresholdArg] = process.argv.slice(1)
    const threshold = Number(thresholdArg)
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8"))
    // Anything already governed by one of the other three lists is not a
    // candidate -- it has already been triaged, one way or the other.
    const known = new Set([
      ...(manifest.files || []),
      ...Object.keys(manifest.filesIfPresent || {}),
      ...Object.keys(manifest.filesFromSkeleton || {}),
      ...Object.keys(manifest.mustBeUniform || {}),
    ])

    const byPath = new Map() // path -> Map(repoLabel -> blobSha)
    for (const line of fs.readFileSync(rowsPath, "utf8").split("\n")) {
      if (!line) continue
      const t1 = line.indexOf("\t")
      const t2 = line.indexOf("\t", t1 + 1)
      if (t1 < 0 || t2 < 0) continue
      const repo = line.slice(0, t1)
      const sha = line.slice(t1 + 1, t2)
      const path = line.slice(t2 + 1)
      if (!path) continue
      if (!byPath.has(path)) byPath.set(path, new Map())
      byPath.get(path).set(repo, sha)
    }

    const uniform = []
    const low = []
    const high = []
    for (const [path, repoMap] of byPath) {
      if (known.has(path)) continue
      const holders = repoMap.size
      if (holders < threshold) continue
      const variants = new Set(repoMap.values()).size
      const entry = { path, holders, variants }
      if (variants === 1) uniform.push(entry)
      else if (variants <= 3) low.push(entry)
      else high.push(entry)
    }
    const bySize = (a, b) => b.holders - a.holders || a.path.localeCompare(b.path)
    for (const list of [uniform, low, high]) list.sort(bySize)

    const total = uniform.length + low.length + high.length
    console.log(`\nshared-set candidates -- unlisted paths in >=${threshold} repos (advisory only, #1108)\n`)
    const section = (label, list) => {
      console.log(`${label} (${list.length})`)
      for (const e of list) {
        console.log(`  ${e.path.padEnd(60)} ${e.variants} variant(s) across ${e.holders} repos`)
      }
      console.log("")
    }
    section("uniform but unlisted -- candidates for `files`/`filesIfPresent`", uniform)
    section("2-3 variants -- reconcile before listing, then a `mustBeUniform` candidate", low)
    section("4+ variants -- likely per-repo by design; read each before assuming otherwise", high)
    console.log(`${total} unlisted candidate path(s) total.`)
    console.log("Nothing here fails the build -- triage by hand into shared-files.json, see AGENTS.md section 9.")
  ' "$MANIFEST" "$rows" 5
  printf '\n'
  exit 0
fi

# --deliver-overrides: a STANDALONE PREVIEW of the writer half of #1352.
#
# `keyMustBeUniform` stays measure-only; `overridesFloor` writes narrow edits -- see
# `apply_overrides_floor()` above for the full argument. Real delivery is no
# longer confined to this mode: `stage_repo`/`ship_repo` below now call
# `apply_overrides_floor()` too, so an ordinary `sh scripts/shared-sync.sh
# --estate ~/code` round delivers a missing override key in the SAME commit
# and PR as any other drifted shared file, and `diff_files` counts a missing
# key as drift on its own, so a repo current on everything else still ships
# when the floor alone is unmet. That is the actual distribution half of
# #1352: one channel, not two racing PRs into the same repo.
#
# This mode still exists because it answers a narrower, still-useful
# question without touching anything: "what would the next ordinary round
# deliver, right now, for overridesFloor alone?" It stages each applicable
# holder that is missing a canonical key, splices the missing key(s) in
# exactly as the real path would, reports, then discards the worktree --
# it NEVER pushes and NEVER opens a PR, in any version. Useful for a human
# sanity-checking the floor between rounds; not required before running the
# real thing, which proves itself the same way every other shared file
# already does (`shared-sync-rehearsal.test.ts` drives the full script
# through a fake `gh`, including this mechanism -- see the "overridesFloor
# delivery, wired into the ship path" describe block there).
if [ -n "$DELIVER" ]; then
  if [ -z "$OVERRIDES_FLOOR" ]; then
    printf '\nno overridesFloor entries declared in shared-files.json -- nothing to deliver\n\n'
    exit 0
  fi
  repos=$(applicable_repo_list)
  if [ -z "$repos" ]; then
    printf '\nno applicable repos found under %s\n\n' "$ESTATE"
    exit 0
  fi
  trap 'wt_log_run_end' EXIT

  printf '\ndeliver-overrides -- dry run, nothing pushed (shared-files.json overridesFloor)\n'
  # `would_deliver`/`deliver_failed` are read back OUTSIDE the piped `while`
  # loops below, for the same reason `uniform_worsened` and `key_worsened`
  # are above: a pipe's right-hand side runs in a SUBSHELL in dash, so a
  # counter incremented inside one is invisible to this scope the moment the
  # loop ends. Two temp files carry the verdicts across that boundary instead.
  dverdicts=$(mktemp)
  dfailed=$(mktemp)
  printf '%s\n' "$OVERRIDES_FLOOR" | while IFS="$TAB" read -r target canonical; do
    [ -n "$target" ] || continue
    printf '\n  %s\n  <- %s\n\n' "$target" "$canonical"
    printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
      [ -n "$d" ] || continue
      have=$(git -C "$d" show "origin/$base:$target" 2>/dev/null) || {
        printf '    %-24s no %s -- skipped\n' "$label" "$target"
        continue
      }
      # Cheap pre-check with the SAME key-diff overridesFloor already runs,
      # so a repo already at the floor never pays for a worktree it does not
      # need. `apply_overrides_floor` re-derives this itself once staged --
      # this is purely to avoid staging work for the common case, which is
      # every live sibling as of 2026-08-09 (`--check` reports `uniform
      # across 6 repos`).
      _drift=$(printf '%s' "$have" | overrides_drift "$canonical" 2>/dev/null) || {
        printf '    \033[31m%-24s\033[0m package.json did not parse\n' "$label"
        printf 'failed\n' >> "$dfailed"
        continue
      }
      missing=$(printf '%s\n' "$_drift" | sed -n -e 's/^missing //p' -e 's/^superseded //p' -e 's/^wider //p' | join_keys ', ')
      if [ -z "$missing" ]; then
        printf '    %-24s floor already met -- nothing to deliver\n' "$label"
        continue
      fi

      wt="$d/.worktrees/deliver-overrides"
      wt_log remove-pre-deliver "$label" "$wt"
      git -C "$d" worktree remove --force "$wt" 2>/dev/null
      git -C "$d" branch -D chore/deliver-overrides >/dev/null 2>&1
      if ! git -C "$d" worktree add -q "$wt" -b chore/deliver-overrides "origin/$base" 2>/dev/null; then
        printf '    \033[31m%-24s\033[0m could not stage a worktree\n' "$label"
        printf 'failed\n' >> "$dfailed"
        continue
      fi
      wt_log add-deliver "$label" "$wt"

      applied=$(apply_overrides_floor "$wt/$target" "$canonical" 2>&1)
      apply_rc=$?
      if [ "$apply_rc" -ne 0 ]; then
        printf '    \033[31m%-24s\033[0m merge refused -- %s\n' "$label" "$applied"
        printf 'failed\n' >> "$dfailed"
        wt_log remove-deliver-refused "$label" "$wt"
        git -C "$d" worktree remove --force "$wt" 2>/dev/null
        continue
      fi
      if [ -z "$applied" ]; then
        # The cheap pre-check above said something was missing but the
        # worktree copy (freshly fetched from the same origin/$base) did
        # not agree -- report it rather than assume either answer.
        printf '    \033[33m%-24s\033[0m pre-check found %s missing, staged copy found nothing -- investigate\n' \
          "$label" "$missing"
        printf 'failed\n' >> "$dfailed"
      else
        printf '    \033[33mWOULD DELIVER\033[0m         %-24s %s\n' "$label" "$(printf '%s' "$applied" | join_keys ', ')"
        printf 'would-deliver\n' >> "$dverdicts"
      fi
      wt_log remove-deliver-dryrun "$label" "$wt"
      git -C "$d" worktree remove --force "$wt" 2>/dev/null
      git -C "$d" branch -D chore/deliver-overrides >/dev/null 2>&1
    done
  done
  # `grep -c` prints a count -- 0 included -- whether or not it matched, and
  # only its EXIT status reflects the miss. A `|| echo 0` fallback here would
  # print a second "0" behind the first on the no-match path, which is
  # exactly what shipped in the first version of this block and produced
  # `[: Illegal number: 0` two lines later.
  would_deliver=$(grep -c '^would-deliver$' "$dverdicts" 2>/dev/null)
  deliver_failed=$(grep -c '^failed$' "$dfailed" 2>/dev/null)
  would_deliver=${would_deliver:-0}
  deliver_failed=${deliver_failed:-0}
  rm -f "$dverdicts" "$dfailed"
  printf '\n%s repo(s) would receive a delivery, %s failure(s). Nothing pushed, no PR opened --\n' \
    "$would_deliver" "$deliver_failed"
  printf 'this mode is dry-run only; see the comment above the DELIVER block for why.\n\n'
  [ "$deliver_failed" -gt 0 ] && exit 1
  exit 0
fi

# Phase 1: put the candidate files in place and make the repo ready to run its
# own gate against them. Deliberately stops short of committing anything -- a
# staged worktree is a question ("would this land?"), and until phase 2 it has no
# commit, no push and no PR.
#
# ---- per-repo staging lock (#1160) -------------------------------------------
#
# Protects `$d/.worktrees/shared-sync` from a second round's `stage_repo` for
# the whole window it is genuinely at risk in: from the moment THIS round
# stages it through whichever of phase 1 (rehearsal failure, left for a human)
# or phase 2 (shipped and reaped) releases it. A lock scoped to `stage_repo`'s
# own few git calls would not cover that -- the worktree sits unused for the
# rest of phase 1's other repos plus all of phase 2's earlier ones, which is
# the actual window #1160 was filed against.
#
# Why a lock rather than a unique path (this repo's own established fix for
# this SHAPE of bug -- pg-test-db.sh derives its port/db/container from the
# checkout path specifically so two runs never contend on one value at all).
# That does not transfer here: `chore/sync-shared` is deliberately the SAME
# branch across every ordinary (non-colliding) round, so a second day's push
# updates the still-open PR from the first rather than opening a new one --
# see the comment above the push in `ship_repo`. Renaming the branch or the
# worktree path per run would silently break that reuse in the overwhelmingly
# common case (no collision at all) to guard against the rare one. A lock
# leaves the single-round path, branch name and every existing message
# unchanged, and only a genuinely colliding second round ever sees it.
#
# `mkdir` is the primitive because it is atomic on every POSIX filesystem with
# no external binary -- `flock` is not guaranteed present the way `mkdir` is,
# and this file already runs under plain `sh`.
#
# Staleness is resolved by PID liveness, not by the lock's age: a round that
# left a repo staged after a FAILED rehearsal holds the lock deliberately (the
# tree is left for a human to inspect, per the phase-1-failure branch below),
# and that must keep protecting it from a concurrent round even though this
# process is about to exit. The lock only becomes reclaimable once the
# process that holds it is actually gone (`kill -0` fails), which is exactly
# when a human re-running against the same repo needs it to be.
SYNC_LOCK_WAIT="${SHARED_SYNC_LOCK_WAIT:-60}"

acquire_stage_lock() {
  _lk_d="$1"
  _lk_label="$2"
  _lk_dir="$_lk_d/.worktrees/.shared-sync.lock"
  # `mkdir` (no -p) below is what makes acquisition atomic, but that means it
  # needs an existing parent -- a repo's very first sync has no `.worktrees/`
  # yet. `-p` here is safe even if two processes race it: both either succeed
  # or see the directory already there, neither can observe a partial state.
  mkdir -p "$_lk_d/.worktrees" 2>/dev/null
  _lk_waited=0
  while ! mkdir "$_lk_dir" 2>/dev/null; do
    _lk_holder=$(cat "$_lk_dir/pid" 2>/dev/null || echo '')
    if [ -n "$_lk_holder" ] && ! kill -0 "$_lk_holder" 2>/dev/null; then
      # The holder is gone -- reclaim rather than wait out a lock nobody will
      # ever release. `rm -rf` racing another reclaimer is harmless: at most
      # one of them wins the next `mkdir`, and the loser just loops again.
      wt_log lock-stale-reclaim "$_lk_label" "$_lk_dir"
      rm -rf "$_lk_dir" 2>/dev/null
      continue
    fi
    if [ "$_lk_waited" -ge "$SYNC_LOCK_WAIT" ]; then
      wt_log lock-TIMEOUT "$_lk_label" "$_lk_dir"
      printf '%-26s \033[31mCANNOT STAGE\033[0m - locked by pid %s (another shared-sync round is staging this repo)\n' \
        "$_lk_label" "${_lk_holder:-unknown}" >&2
      return 1
    fi
    sleep 1
    _lk_waited=$((_lk_waited + 1))
  done
  printf '%s\n' "$$" > "$_lk_dir/pid"
  wt_log lock-acquired "$_lk_label" "$_lk_dir"
  return 0
}

release_stage_lock() {
  _rl_d="$1"
  _rl_label="$2"
  _rl_dir="$_rl_d/.worktrees/.shared-sync.lock"
  rm -rf "$_rl_dir" 2>/dev/null
  wt_log lock-released "$_rl_label" "$_rl_dir"
}

# Force-reclaims `chore/sync-shared` wherever it is CURRENTLY checked out, not
# only at the path this round expects to find it. `chore/sync-shared` is
# deliberately the same branch name across every round (see the comment above
# the staging lock for why), so exactly one worktree can ever hold it at a
# time -- git refuses to check the same branch out twice. That means finding
# it by BRANCH rather than by the expected path also finds a FOREIGN one: an
# `Enter Worktree` investigation left open, a killed process's leftover
# checkout, or -- the real case behind biffo-template#1785 -- an entirely
# unrelated worktree (`.worktrees/pr379-gh-fix` in tabsii-crm, debris from one
# of PR#379's rejected remediation attempts) that happened to be sitting on
# this branch name. See `reset_sync_worktree` below for what this fixes.
reclaim_sync_branch() {
  _rc_d="$1"
  _rc_expected="$2"
  _rc_label="$3"
  _rc_base="$4"
  _rc_holder=$(git -C "$_rc_d" worktree list --porcelain | awk '
    /^worktree / { path = $0; sub(/^worktree /, "", path) }
    /^branch refs\/heads\/chore\/sync-shared$/ { print path }
  ')
  [ -n "$_rc_holder" ] || return 0
  [ "$_rc_holder" != "$_rc_expected" ] || return 0

  # biffo-template#1829: a foreign worktree holding this branch can be doing
  # real, unfinished work -- an abandoned `Enter Worktree` investigation left
  # open is exactly this shape, and the PR that introduced force-reclaiming
  # named that case without guarding it. Force-removing unconditionally
  # destroys uncommitted changes, untracked files, and any commit unreachable
  # from origin/$_rc_base, with no confirmation. Check what the human reporter
  # checked by hand before deleting anything -- `git status --porcelain`
  # empty, and the branch tip merged into origin/$_rc_base -- and refuse
  # loudly (return 1, the same CANNOT STAGE path a staging failure already
  # takes) rather than silently destroying content or silently no-op-ing back
  # into the original #1785 bug.
  _rc_dirty=$(git -C "$_rc_holder" status --porcelain --untracked-files=all 2>/dev/null)
  _rc_tip=$(git -C "$_rc_d" rev-parse --verify refs/heads/chore/sync-shared 2>/dev/null)
  _rc_merged=1
  if [ -n "$_rc_tip" ] && [ -n "$_rc_base" ]; then
    git -C "$_rc_d" merge-base --is-ancestor "$_rc_tip" "origin/$_rc_base" 2>/dev/null && _rc_merged=0
  fi
  if [ -n "$_rc_dirty" ] || [ "$_rc_merged" != 0 ]; then
    _rc_why="commits not merged into origin/$_rc_base"
    [ -n "$_rc_dirty" ] && _rc_why="uncommitted or untracked changes"
    wt_log reclaim-refused-unsafe "$_rc_label" "$_rc_holder"
    printf '%-26s \033[31mCANNOT STAGE\033[0m - chore/sync-shared is held by a foreign worktree at %s with %s -- refusing to force-remove it; investigate and clear it by hand\n' \
      "$_rc_label" "$_rc_holder" "$_rc_why" >&2
    return 1
  fi

  wt_log remove-foreign-worktree "$_rc_label" "$_rc_holder"
  printf '%-26s \033[33mreclaiming\033[0m chore/sync-shared, held by a foreign worktree at %s\n' \
    "$_rc_label" "$_rc_holder" >&2
  git -C "$_rc_d" worktree remove --force "$_rc_holder" 2>/dev/null
  # The directory can be gone without the worktree being properly removed (a
  # manual `rm -rf` rather than `git worktree remove`) -- `remove --force` can
  # fail against that too, so prune unconditionally as a second attempt rather
  # than assuming the first one worked.
  git -C "$_rc_d" worktree prune 2>/dev/null
}

# Re-stage `$wt` on a fresh `chore/sync-shared` tip. Split out from
# `stage_repo` so this sequence -- and `reclaim_sync_branch`'s effect on it --
# can be tested in isolation the same way `acquire_stage_lock` is
# (shared-sync-stage-lock.test.ts): see shared-sync-foreign-worktree-
# reclaim.test.ts.
#
# biffo-template#1785: before `reclaim_sync_branch` existed, this block
# unconditionally removed only `$wt` (a no-op when `chore/sync-shared` was
# checked out somewhere ELSE) and then ran `branch -D chore/sync-shared`.
# `branch -D` against a branch checked out in another worktree DOES print
# `error: cannot delete branch ... checked out at ...` and exit non-zero, but
# this call redirects both away and never inspects the exit code (see the
# comment on the line below), so the failure was invisible right up until the
# following `worktree add -b chore/sync-shared` died with `fatal: a branch
# named 'chore/sync-shared' already exists` -- which aborted staging for the
# WHOLE repo, which aborts the ENTIRE estate-wide round by design (nothing is
# pushed on a partial rehearsal). That happened for real and stayed silent for
# 5 consecutive days, because nothing polls `$SYNC_WT_LOG`.
reset_sync_worktree() {
  _rsw_d="$1"
  _rsw_wt="$2"
  _rsw_label="$3"
  _rsw_base="$4"
  git -C "$_rsw_d" worktree remove --force "$_rsw_wt" 2>/dev/null
  # biffo-template#1829: reclaim_sync_branch now refuses (non-zero) rather
  # than reclaiming a foreign worktree it cannot prove is safe to destroy --
  # propagate that refusal instead of falling through to `branch -D`, which
  # would otherwise still no-op harmlessly (a checked-out branch can't be
  # deleted) but mask the real reason staging failed.
  reclaim_sync_branch "$_rsw_d" "$_rsw_wt" "$_rsw_label" "$_rsw_base" || return 1
  # `branch -D` reports on STDOUT, so a quiet run printed "Deleted branch
  # chore/sync-shared" in the middle of the rehearsal table.
  git -C "$_rsw_d" branch -D chore/sync-shared >/dev/null 2>&1
  git -C "$_rsw_d" worktree add -q "$_rsw_wt" -b chore/sync-shared "origin/$_rsw_base"
}

stage_repo() {
  d="$1"
  label="$2"
  base="$3"

  # --prune for the same reason as the drift check above (#943).
  git -C "$d" fetch origin --prune --quiet || return 1

  # Computed once for the whole stage, same rule diff_files applies (#1958,
  # requiresPython): a Python-only guard script is never staged into a repo
  # with no Python anywhere in its tree, so every loop below that walks $FILES
  # must skip it identically, or the reduction guard, the copy and the PR body
  # would each disagree about what this repo received.
  repo_has_python=1
  has_python "$d" "$base" && repo_has_python=0

  # #1160: acquire before the pre-remove below, not after. The pre-remove is
  # exactly what was unsafe -- it must never run while another round still
  # holds this repo's staged tree.
  acquire_stage_lock "$d" "$label" || return 1

  wt="$d/.worktrees/shared-sync"
  wt_log remove-pre-stage "$label" "$wt"
  reset_sync_worktree "$d" "$wt" "$label" "$base" || {
    wt_log add-FAILED "$label" "$wt"
    release_stage_lock "$d" "$label"
    return 1
  }
  wt_log add "$label" "$wt"

  # #1577: refuse to overwrite a satellite file with a canonical copy that is
  # NOT a superset of it -- BEFORE a single byte is written.
  #
  # Every write list below is a one-way `cp`. Nothing has ever compared the two
  # copies, so registering a file for distribution can silently DELETE content
  # only the satellite had. That is not hypothetical: #1546 added the
  # `filesIfPresent` mapping for `web/src/lib/auth.test.ts` in the same commit
  # that created the canonical file, without diffing the one repo already
  # holding the path. The two were disjoint -- 5 upstream tests for
  # `getCurrentSession`, 4 in ideation for `getFreshIdToken` including the
  # regression guard for a stale-JWT bug -- so this loop would have stripped
  # four assertions from the estate's weakest-covered repo. A human reading the
  # diff is what stopped it; it was then fixed by folding upstream (#1575).
  #
  # Three properties made it silent, and all three are still true:
  #   1. the copy overwrites, never merges, and never warns on content loss;
  #   2. the dangerous moment is REGISTRATION, and by the time a sync runs the
  #      mapping is old and nobody re-reads it;
  #   3. a sync PR's diff is generated, so deletions inside one read as tidying.
  #
  # This is the one place in the estate where BOTH copies exist at once: the
  # satellite has just been checked out at `origin/$base`, and the canonical
  # copy is here. The pairs handed to the guard are built from the same lists,
  # and point at the same paths, that the `cp`s below use -- deliberately not a
  # second, independently resolved read, or the guard could certify a file the
  # copy never touched.
  #
  # Scoped honestly: the guard compares TEST TITLES in TS/JS test files and
  # reports every other mapping as `not analysable`. See
  # cli/src/lib/shared-file-reduction-guard.ts for why that is the level built
  # and the full list of what it does not catch.
  #
  # Refusal aborts the WHOLE repo's stage, not just the offending file. A
  # partial stage would open a PR whose diff no longer matches what was
  # checked, and the fix (fold upstream, then re-run) is the same either way.
  #
  # The pair list lives OUTSIDE the staged worktree: anything written inside it
  # is picked up by the `git add -A` below and would ship in the sync PR.
  _red_pairs=$(mktemp)
  for f in $FILES; do
    if is_python_only "$f" && [ "$repo_has_python" -ne 0 ]; then
      continue
    fi
    [ -f "$wt/$f" ] || continue
    printf '%s\t%s\t%s\n' "$f" "$wt/$f" "$TEMPLATE_ROOT/$f" >> "$_red_pairs"
  done
  if [ -n "$CONDITIONAL" ]; then
    printf '%s\n' "$CONDITIONAL" | while IFS="$TAB" read -r _rt _rs; do
      [ -n "$_rt" ] || continue
      [ -f "$wt/$_rt" ] || continue
      printf '%s\t%s\t%s\n' "$_rt" "$wt/$_rt" "$TEMPLATE_ROOT/$_rs" >> "$_red_pairs"
    done
  fi
  if [ -n "$FROM_SKELETON" ]; then
    _red_skel=$(skeleton_for "$wt")
    for _entry in $FROM_SKELETON; do
      _rt=${_entry%%=*}
      _rrest=${_entry#*=}
      # `seed` never overwrites an existing copy, so it cannot delete anything.
      [ "${_rrest%%=*}" = sync ] || continue
      _rrest=${_rrest#*=}
      _rmarkers=${_rrest%%=*}
      _rexceptions=${_rrest#*=}
      in_marker_scope "$wt" "$_rmarkers" || continue
      # A declared exception (#2051) is never overwritten, so like `seed` it
      # cannot delete anything either -- skip it here for the same reason.
      # Matched on the real repo dir ("$d"), not "$wt" -- $wt is always the
      # fixed staging worktree path (.worktrees/shared-sync), whose basename
      # never varies, so matching on it can never hit a per-repo exception
      # (#2066). diff_files's read half above matches on "$d" for the same
      # reason.
      in_skeleton_exceptions "$d" "$_rexceptions" && continue
      [ -f "$wt/$_rt" ] || continue
      printf '%s\t%s\t%s\n' "$_rt" "$wt/$_rt" \
        "$TEMPLATE_ROOT/_skeletons/$_red_skel/$_rt" >> "$_red_pairs"
    done
  fi
  # Exit 1 is a reduction, exit 2 is "cannot tell" -- and 2 is never a pass,
  # because the operation being gated is irreversible content deletion. Both
  # refuse, so one branch is enough.
  # 126/127 (or a missing tsx) is neither: the check never RAN. It still
  # refuses (return 4), but under its own label naming the missing toolchain,
  # so it is never reported as WOULD DELETE CONTENT.
  _red_rc=0
  _red_tsx="$TEMPLATE_ROOT/cli/node_modules/.bin/tsx"
  if [ -d "$TEMPLATE_ROOT/cli" ] && [ ! -x "$_red_tsx" ]; then
    _red_rc=127
    echo "shared-sync: cannot run the reduction check: $_red_tsx is missing (run pnpm install --frozen-lockfile in the template)" >&2
  else
    (cd "$TEMPLATE_ROOT" && sh scripts/biffo.sh check shared-file-reduction \
      --pairs "$_red_pairs" --manifest "$MANIFEST")
    _red_rc=$?
  fi
  if [ "$_red_rc" -ne 0 ]; then
    rm -f "$_red_pairs"
    git -C "$d" worktree remove --force "$wt" 2>/dev/null
    git -C "$d" branch -D chore/sync-shared >/dev/null 2>&1
    release_stage_lock "$d" "$label"
    if [ "$_red_rc" -eq 126 ] || [ "$_red_rc" -eq 127 ]; then
      wt_log reduction-check-could-not-run "$label" "$wt"
      return 4
    fi
    wt_log remove-would-delete-content "$label" "$wt"
    return 3
  fi
  rm -f "$_red_pairs"

  for f in $FILES; do
    if is_python_only "$f" && [ "$repo_has_python" -ne 0 ]; then
      continue
    fi
    mkdir -p "$wt/$(dirname "$f")"
    cp "$TEMPLATE_ROOT/$f" "$wt/$f"
    chmod +x "$wt/$f" 2>/dev/null
  done

  # Delete what a repo with no Python still holds; `git add -A` below stages it.
  python_leftovers "$d" "$base" | while IFS="$TAB" read -r _verb _path _why; do
    [ "$_verb" != remove ] || git -C "$wt" rm -q -- "$_path"
  done

  # Conditional files: overwrite where the repo already has one, never create.
  # No `mkdir -p` and no `chmod +x` -- the directory existing IS the condition,
  # and marking a TypeScript module executable would put a spurious mode change
  # in every sync PR.
  if [ -n "$CONDITIONAL" ]; then
    printf '%s\n' "$CONDITIONAL" | while IFS="$TAB" read -r target source; do
      [ -n "$target" ] || continue
      [ -f "$wt/$target" ] || continue
      cp "$TEMPLATE_ROOT/$source" "$wt/$target"
    done
  fi

  # Skeleton-sourced files, from the skeleton matching THIS repo's flavour.
  # `sync` overwrites unconditionally; `seed` writes only where the file is
  # absent, so a repo that has made its copy its own keeps it forever.
  if [ -n "$FROM_SKELETON" ]; then
    _skel=$(skeleton_for "$wt")
    for _entry in $FROM_SKELETON; do
      _target=${_entry%%=*}
      _rest=${_entry#*=}
      _mode=${_rest%%=*}
      _rest=${_rest#*=}
      _markers=${_rest%%=*}
      _exceptions=${_rest#*=}
      # The write half of the same rule. Without this the survey could correctly
      # decline to report a repo, and the ship path would still create the file
      # in it -- the two halves disagreeing is worse than either being wrong.
      in_marker_scope "$wt" "$_markers" || continue
      # The write half of the exceptions rule (#2051): a named repo's copy is
      # never overwritten and never created, matching diff_files's read half
      # above for the same "disagreeing is worse than wrong" reason. Matched
      # on "$d" (the real repo dir), not "$wt" -- $wt's basename is always
      # the fixed staging worktree name (.worktrees/shared-sync) and so can
      # never match a per-repo exception (#2066).
      in_skeleton_exceptions "$d" "$_exceptions" && continue
      if [ "$_mode" = seed ] && [ -f "$wt/$_target" ]; then continue; fi
      mkdir -p "$wt/$(dirname "$_target")"
      cp "$TEMPLATE_ROOT/_skeletons/$_skel/$_target" "$wt/$_target"
    done
  fi

  # `overridesFloor` delivery -- the distribution half of #1352, now
  # wired into the ordinary ship path rather than living only in the
  # `--deliver-overrides` dry run. Splices in any `pnpm.overrides` key the
  # canonical copy declares that this repo is missing OUTRIGHT, removes a
  # superseded key and tightens a strictly wider plain range (#2642); no other
  # present value is touched -- see `apply_overrides_floor`'s own comment for
  # the full safety argument. Only applies where the target file exists at all: a
  # plugin repo with no `apps/frontend/package.json` has nothing to splice
  # into, same absence rule `CONDITIONAL` above already follows.
  #
  # A failure here (unparsable JSON, no `"overrides": {` line to anchor on)
  # is reported and skipped rather than aborting the whole stage -- the other
  # candidate files for this repo (prettier config, hooks, whatever else is
  # drifted) are unrelated and should still ship.
  if [ -n "$OVERRIDES_FLOOR" ]; then
    # No pipe into `while`: a subshell could not fail the round (#2342).
    _ov_list=$(mktemp)
    printf '%s\n' "$OVERRIDES_FLOOR" > "$_ov_list"
    _ov_fail=""
    while IFS="$TAB" read -r _ov_target _ov_canonical; do
      [ -n "$_ov_target" ] || continue
      [ -f "$wt/$_ov_target" ] || continue
      _ov_err=$(apply_overrides_floor "$wt/$_ov_target" "$TEMPLATE_ROOT/$_ov_canonical" 2>&1 >/dev/null)
      [ -n "$_ov_err" ] && printf '    warning: overridesFloor skipped for %s -- %s\n' "$_ov_target" "$_ov_err" >&2
      # `apply_overrides_floor` printed nothing on stdout when it changed nothing.
      _ov_applied=$(git -C "$wt" diff --name-only -- "$_ov_target")
      if [ -n "$_ov_applied" ]; then
        # package.json overrides changed: the lockfile must follow or every
        # frozen install (rehearsal, the sync PR's own CI) fails with
        # ERR_PNPM_LOCKFILE_CONFIG_MISMATCH. A failure fails the whole round.
        if ! _ov_lockerr=$(regen_pnpm_lock "$wt" "$_ov_target" 2>&1); then
          _ov_fail="$_ov_target: $_ov_lockerr"
          break
        fi
      fi
    done < "$_ov_list"
    rm -f "$_ov_list"
    if [ -n "$_ov_fail" ]; then
      printf '    error: lockfile regeneration failed after delivering pnpm.overrides -- %s\n' "$_ov_fail" >&2
      wt_log remove-lockfile-regen-failed "$label" "$wt"
      git -C "$d" worktree remove --force "$wt" 2>/dev/null
      release_stage_lock "$d" "$label"
      return 1
    fi
  fi

  # Stamp the version these files CAME FROM, so a repo can say which template
  # its gate is, without a template clone or a network call (#869, H5 gap 1).
  #
  # Read from $TEMPLATE_ROOT, never from $wt. H5 pre-registered this as the most
  # likely way to make the whole thing meaningless: a stamp generated from the
  # RECEIVING repo always matches itself and reports perfect health forever --
  # the shape of every instrument defect found on 2026-07-29. The test asserts
  # the two differ.
  _tv=$(git -C "$TEMPLATE_ROOT" describe --tags --match 'core-v*' --abbrev=0 2>/dev/null || echo unknown)
  printf '%s\n' "$_tv" > "$wt/.biffo-shared-version"

  # Install the JS/Python deps the gate will now check, or its own pre-push
  # correctly refuses this push -- and reaching for BIFFO_SKIP_VERIFY to ship a
  # gate would be the counter-metric H4 pre-registered as refuting itself.
  # The ROOT package too, not only the nested ones. The first version matched
  # `--dir` paths only, so a repo whose package.json is at the root -- tabsii-map
  # -- got no install and the gate refused the push with `tsc: not found`. It
  # then reported GATE REFUSED, which was true and useless: the gate was right,
  # the installer had skipped the one layout it could not see.
  [ -f "$wt/package.json" ] && (cd "$wt" && pnpm install --frozen-lockfile >/dev/null 2>&1 || true)
  [ -f "$wt/pyproject.toml" ] && (cd "$wt" && uv sync --all-groups >/dev/null 2>&1 || true)
  for p in $( (cd "$wt" && sh scripts/biffo.sh verify --list 2>/dev/null) | grep -oE '\-\-dir(ectory)? \./[A-Za-z0-9_./-]+' | awk '{print $2}' | sort -u); do
    if [ -f "$wt/$p/package.json" ]; then
      (cd "$wt/$p" && { pnpm install --frozen-lockfile >/dev/null 2>&1 ||
        pnpm install --frozen-lockfile --ignore-workspace >/dev/null 2>&1; }) || true
    elif [ -f "$wt/$p/pyproject.toml" ]; then
      (cd "$wt/$p" && uv sync --all-groups >/dev/null 2>&1) || true
    fi
  done

  # THEN every other nested package, discovered from the tree rather than from
  # what the gate happens to announce.
  #
  # The loop above can only see directories `verify --list` names with its own
  # `--directory` flag. A repo whose gate reaches a nested package through its
  # OWN package.json scripts is invisible to it -- `tabsii-crm` runs
  # `pnpm --dir apps/frontend run lint|typecheck|test` from the root manifest,
  # so `verify --list` emits only `--directory ./services/api` and
  # `apps/frontend` never got installed. Its frontend is not a pnpm workspace
  # member either, so the root install above does not reach it.
  #
  # The gate then failed with `vitest: not found` and the round reported
  # `verify failed: lint typecheck test` -- which reads as drift in the
  # candidate files and is nothing of the kind. On 2026-08-06 that FALSE
  # FAILURE blocked a whole estate round for thirteen healthy repos, and the
  # staged tree it left behind passed every check the moment deps were
  # installed by hand (632 tests).
  #
  # This is the third layout the installer could not see -- `tabsii-map`'s
  # root-level package is recorded above, and this is the same shape one level
  # in. Enumerating the tree ends the class rather than adding a third special
  # case: anything with a package.json gets an install attempt, so a layout
  # nobody has thought of yet is covered too.
  #
  # Bounded deliberately: -maxdepth 3 covers `apps/<name>` and `services/<name>`
  # without walking a deep tree, `node_modules` is pruned (or the walk finds
  # thousands of vendored manifests), and the root is skipped because it is
  # already installed above. Failure stays non-fatal -- a package that cannot
  # install is the GATE's problem to report, not the installer's to hide.
  for p in $(cd "$wt" && find . -maxdepth 3 -name node_modules -prune -o -name package.json -print 2>/dev/null |
    sed 's|/package.json$||' | grep -v '^\.$' | sort -u); do
    [ -d "$wt/$p/node_modules" ] && continue
    (cd "$wt/$p" 2>/dev/null && { pnpm install --frozen-lockfile >/dev/null 2>&1 ||
      pnpm install --frozen-lockfile --ignore-workspace >/dev/null 2>&1; }) || true
  done

  git -C "$wt" add -A
  if git -C "$wt" diff --cached --quiet; then
    wt_log remove-nothing-to-sync "$label" "$wt"
    git -C "$d" worktree remove --force "$wt" 2>/dev/null
    release_stage_lock "$d" "$label"
    return 2
  fi
  return 0
}

# Regenerate the pnpm-lock.yaml that owns package.json `$2` (relative to
# worktree `$1`) after `apply_overrides_floor` changed it. Walks up from the
# package's dir to the nearest pnpm-lock.yaml; runs `pnpm install
# --lockfile-only` there, with --ignore-workspace unless that dir is a
# workspace root. Prints pnpm's own output on failure and returns non-zero.
# No lockfile anywhere up the tree: nothing to regenerate, returns 0.
regen_pnpm_lock() {
  _rw="$1"; _rd=$(dirname "$2")
  while :; do
    [ -f "$_rw/$_rd/pnpm-lock.yaml" ] && break
    [ "$_rd" = . ] && return 0
    _rd=$(dirname "$_rd")
  done
  _rflag=--ignore-workspace
  [ -f "$_rw/$_rd/pnpm-workspace.yaml" ] && _rflag=
  # shellcheck disable=SC2086
  _rout=$(cd "$_rw/$_rd" && pnpm install --lockfile-only $_rflag 2>&1) || {
    printf '%s\n' "$_rout"
    return 1
  }
  return 0
}

# Install what a satellite's gate needs inside a staged worktree, so the
# rehearsal can reach a PASS/FAIL verdict instead of INCONCLUSIVE ("dependencies
# not installed"). Every package.json dir (depth <= 3, node_modules pruned) gets
# a frozen-lockfile pnpm install (retrying with --ignore-workspace); every
# pyproject.toml dir gets `uv sync --frozen`. Skips dirs already installed, so
# it is cheap after stage_repo's own pass. A failed install is not fatal here --
# the gate then reports it -- but it is NAMED on stderr rather than swallowed.
install_gate_deps() {
  _iw="$1"
  for _ip in $(cd "$_iw" && find . -maxdepth 3 -name node_modules -prune -o \( -name package.json -o -name pyproject.toml \) -print 2>/dev/null |
    sed 's|^\./||' | sort -u); do
    _idir=$(dirname "$_ip"); _ibase=$(basename "$_ip")
    if [ "$_ibase" = package.json ]; then
      [ -d "$_iw/$_idir/node_modules" ] && continue
      _ierr=$(cd "$_iw/$_idir" && { pnpm install --frozen-lockfile 2>&1 ||
        pnpm install --frozen-lockfile --ignore-workspace 2>&1; }) ||
        printf '    warning: pnpm install --frozen-lockfile failed in %s: %s\n' "$_idir" \
          "$(_install_err_line "$_ierr")" >&2
    else
      [ -d "$_iw/$_idir/.venv" ] && continue
      _ierr=$(cd "$_iw/$_idir" && { uv sync --frozen --all-groups 2>&1 ||
        uv sync --frozen 2>&1; }) ||
        printf '    warning: uv sync --frozen failed in %s: %s\n' "$_idir" \
          "$(_install_err_line "$_ierr")" >&2
    fi
  done
}

# The line of installer output that names the failure: an ERR_PNPM_* code, else
# an `error:`/`ERR` line, else the last line.
_install_err_line() {
  _el=$(printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'ERR_PNPM_|^ *(ERR|error)' | tail -1)
  [ -n "$_el" ] || _el=$(printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g' | grep -v '^ *$' | tail -1)
  printf '%s' "$_el"
}

# Phase 1's actual question: with the candidate files in place, does this repo's
# gate still work HERE?
#
# This is the check the estate did not have. `--check` compares bytes, and
# `gate-coverage.sh --estate` measures repos as they ARE -- neither can say
# anything about a file that has not been distributed yet. Six of the seven
# rounds on 2026-07-29 were fixing defects that only exist in a repo that is not
# this one: a check list tuned to the template's layout, a pytest-cov flag a
# plugin repo rejects, a package.json that is not at the root.
rehearse_repo() {
  wt="$1"

  # `sh`, not `bash`: this is exactly how `.githooks/pre-push` invokes it
  # (`exec sh scripts/biffo.sh verify`), and /bin/sh is dash on every machine in
  # this estate. A gate proven under one shell and run under another is not the
  # same gate -- `js-dependency-audit.sh` reported INCONCLUSIVE on every
  # invocation while exiting 0 for exactly that reason, because dash's `echo`
  # interprets backslash escapes and bash's does not (#883).
  #
  # Through the BRIDGE, not `scripts/verify.sh` directly. #1241 moved the gate
  # into the versioned CLI package and swept the satellites' copies, so from
  # 2026-08-03 19:25 this line ran `sh: 0: cannot open scripts/verify.sh` in
  # every repo -- and because the rehearsal refuses the whole round when any
  # target fails, shared-file distribution was DOWN estate-wide from that
  # moment. Nothing reported it, because nothing runs a round on a schedule; it
  # surfaced on the first round attempted afterwards, by which time all 14 repos
  # were drifted. Keeping this identical to what pre-push runs is the invariant
  # the comment above already asserts -- it just stopped being true when the
  # gate moved and its callers did not.
  install_gate_deps "$wt"
  # Capture the status without letting a failing verify trip `set -e` in the
  # caller (dash exits the function on a bare failing `_out=$(...)`).
  _rc=0
  _out=$( (cd "$wt" && sh scripts/biffo.sh verify 2>&1) ) || _rc=$?
  _checks=$(printf '%s' "$_out" | sed -n 's/.*verify passed[^-]*- *//p' | head -1)

  # `gate-coverage.sh` reads `--list` rather than running anything, so it is
  # cheap, and it answers the question `verify.sh` cannot: the gate ran without
  # error, but how much of THIS repo's CI did it mirror? A gate can exit 0
  # having covered 1 kind in 8 -- that IS #855, and it is invisible in an exit
  # code. Reported, not enforced: what coverage number should block a
  # distribution is H5's call to make with numbers, not this script's to assume.
  #
  # Match its three verdicts, not just the fraction. Reading only `N/M` reported
  # a bare `?` for tabsii-map, which has no ci.yml at all -- so the one repo
  # where the coverage question does not apply looked like the one repo where the
  # measurement had failed. "Not applicable" and "could not tell" are different
  # answers, and this file exists because conflating them is expensive.
  # The TEMPLATE's own canonical copy, run against the staged worktree. Not the
  # satellite's copy (it no longer has one, #1109) and not through its bridge
  # either: that would make every rehearsal resolve `npx @biffo/cli@<pin>` once
  # per repo, turning a local measurement into 14 network round trips -- and
  # tying the rehearsal's ability to measure to the registry being reachable.
  #
  # Invoked as a bare executable path, not `sh "$TEMPLATE_ROOT/scripts/
  # gate-coverage.sh"` -- gate-coverage.sh declares `#!/usr/bin/env bash`
  # and an explicit `sh` prefix throws that shebang away (#1681; same class
  # as #1709's branch-health.sh fix). The quoted variable path also made
  # this invisible to interpreter-audit.sh before it read scripts/*.sh at
  # all: not a bare token, so it fell into "could not examine" once the scan
  # widened, which is why the fix landed alongside the audit that found it.
  _cov=$( (cd "$wt" && "$TEMPLATE_ROOT/scripts/gate-coverage.sh" 2>&1) |
    sed 's/\x1b\[[0-9;]*m//g' |
    grep -oE '([0-9]+/[0-9]+|no CI to mirror|NO GATE)' | head -1)
  [ -n "$_cov" ] || _cov='coverage unknown'
  case "$_cov" in
    */*) _cov="covers $_cov" ;;
  esac

  if [ "$_rc" -eq 0 ]; then
    case "$_out" in
      *"verify ran NOTHING"*)
        # verify.sh has already established this is not the #855 bug: no
        # `.github/workflows/ci.yml`, so this repo has no CI for the gate to
        # mirror and no shift-left obligation. Reporting it as a pass would be
        # the exact conflation the gate itself refuses to make, so it gets its
        # own verdict.
        printf '%s\t%s\n' NO-CI 'gate ran nothing; repo has no ci.yml' ;;
      *)
        printf '%s\t%s\n' PASS "$(printf '%s (%s)' "$_checks" "$_cov")" ;;
    esac
    return 0
  fi
  # INCONCLUSIVE is its own verdict, not a FAIL: the gate could not run some
  # lane (e.g. dependencies missing), so nothing is proven either way. It still
  # blocks this repo's PR exactly as FAIL does (handled by the callers).
  _inc=$(printf '%s' "$_out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'verify inconclusive' | head -1)
  if [ -n "$_inc" ]; then
    printf '%s\t%s\n' INCONCLUSIVE "$(printf '%s' "$_inc" | sed 's/^.*verify inconclusive:* *//')"
    return 1
  fi
  _why=$(printf '%s' "$_out" | grep -E 'verify failed|verify ran NOTHING' | head -1)
  # An npm failure's last line is boilerplate ("A complete log of this run...");
  # its `npm error code ...` line is the actual cause.
  [ -n "$_why" ] || _why=$(printf '%s' "$_out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E '^npm error code ' | head -1)
  [ -n "$_why" ] || _why=$(printf '%s' "$_out" | tail -1)
  printf '%s\t%s\n' FAIL "$(printf '%s' "$_why" | sed 's/\x1b\[[0-9;]*m//g')"
  return 1
}

# Phase 2: commit the already-staged worktree, push it, open the PR. Reached only
# when phase 1 came back clean for EVERY repo in this run.
# Phase 1 staged a worktree for this repo; refuse to run phase 2 without it.
#
# On 2026-08-02 two repos in a 13-repo round reached phase 2 with the staged
# worktree gone. Every `git -C "$wt" ...` below then failed with
# `fatal: cannot change to '<path>': No such file or directory`, twice, and the
# run attributed those to the PUSH -- the last step it tried -- rather than to
# the first thing that was wrong. The wording sent a whole session after
# push and permissions problems before the real condition was noticed.
#
# The concurrency mechanism this was originally filed against is now
# established and fixed (#1160: acquire_stage_lock/release_stage_lock above
# stage_repo). This guard stays regardless -- it is a blunt, self-naming
# diagnosis for ANY way the tree could be gone by phase 2, not only that one,
# and a blunt diagnosis costs less than a confident wrong one either way.
require_staged_worktree() {
  _wt="$1"
  _label="$2"
  [ -d "$_wt" ] && return 0
  # The event this whole log exists for (#1160): read the lines above it for a
  # `remove-*` on this path from another pid, and the mystery is over.
  wt_log MISSING-AT-SHIP "$_label" "$_wt"
  printf '%-26s \033[31mstaged worktree missing\033[0m at %s\n' "$_label" "$_wt" >&2
  printf '%-26s   phase 1 staged it and it was gone by phase 2. Nothing was\n' '' >&2
  printf '%-26s   pushed for this repo, and no PR was opened. The concurrency\n' '' >&2
  printf '%-26s   cause is fixed (#1160) via a per-repo lock -- if this fires\n' '' >&2
  printf '%-26s   again the cause is something else. Do not assume a repeat.\n' '' >&2
  return 1
}

ship_repo() {
  d="$1"
  label="$2"
  slug="$3"
  base="$4"
  wt="$d/.worktrees/shared-sync"

  # Nothing left at $wt to protect either way -- release rather than leave a
  # lock nobody will ever come back to clear explicitly (staleness recovery
  # in acquire_stage_lock would eventually reclaim it anyway, but there is no
  # reason to make the next round wait on that).
  require_staged_worktree "$wt" "$label" || { release_stage_lock "$d" "$label"; return 1; }

  # Explicit identity env vars: this may be the first git-writing operation in a fresh CI
  # checkout, where no global user.name/user.email is configured. Without
  # them `git commit` fails with "Author identity unknown" -- and until now
  # the exit status was discarded (`>/dev/null 2>&1`, no `$?` check), so the
  # failure was invisible: HEAD stayed at whatever `require_staged_worktree`
  # left it on, `--force-with-lease` push below still succeeds (a branch
  # legitimately pointing at the same commit as origin/$base is not a push
  # error), and `gh pr create` opens a PR with a diff of nothing. The PR
  # looked shipped in every log line printed; only the actual pushed content
  # revealed the round had committed nothing. #1962's own CI run reproduced
  # this deterministically -- every developer machine that ran this script
  # locally had a global git identity already configured, so nothing here
  # ever needed one before.
  commit_out=$(
    GIT_AUTHOR_NAME="biffo-shared-sync" GIT_AUTHOR_EMAIL="biffo-shared-sync@invalid" \
    GIT_COMMITTER_NAME="biffo-shared-sync" GIT_COMMITTER_EMAIL="biffo-shared-sync@invalid" \
    git -C "$wt" -c commit.gpgsign=false commit -q --no-verify -m "chore(shared): sync template-shared files

Distributed by biffo-template's scripts/shared-sync.sh. These files are held
verbatim from the template; see shared-files.json there for the list and why
this mechanism exists.

Co-Authored-By: Claude Opus 5 <noreply@anthropic.com>" 2>&1
  )
  commit_rc=$?
  if [ "$commit_rc" -ne 0 ]; then
    printf '%-26s \033[31mcommit failed\033[0m: %s\n' "$label" "$(printf '%s' "$commit_out" | tail -1)"
    release_stage_lock "$d" "$label"
    return 1
  fi

  # Recomputed HERE, not read from whatever stage_repo last left behind
  # (#1958 follow-up). `repo_has_python` is a plain shell global with no
  # `local`, and stage_repo is invoked directly (no subshell) once per repo
  # in phase 1's loop -- so by the time phase 2 calls ship_repo, the variable
  # holds whatever the LAST repo processed in phase 1 computed, not
  # necessarily THIS repo's answer. The actual copy is unaffected (stage_repo
  # already wrote and `git add -A`'d the right files against its own correct
  # value before this function ever runs), but body_files below read the
  # stale global directly and so named the wrong files in the PR description
  # for every repo except the alphabetically-last one staged -- exactly the
  # disagreement the comment on stage_repo's own computation warns about
  # ("the reduction guard, the copy and the PR body would each disagree").
  repo_has_python=1
  has_python "$d" "$base" && repo_has_python=0

  # The PR's file list, built here rather than inline in the --body heredoc:
  # a conditional entry only appears for a repo that actually holds it, and
  # nesting that loop inside an already-interpolated double-quoted string is
  # three levels of escaping nobody should have to read.
  body_files=$(for f in $FILES; do
    if is_python_only "$f" && [ "$repo_has_python" -ne 0 ]; then continue; fi
    printf -- '- `%s`\n' "$f"
  done)
  if [ -n "$CONDITIONAL" ]; then
    body_files="$body_files
$(printf '%s\n' "$CONDITIONAL" | while IFS="$TAB" read -r t s; do
      [ -n "$t" ] || continue
      [ -f "$wt/$t" ] || continue
      printf -- '- `%s` (kept in step only where it already exists; canonical copy is `%s`)\n' "$t" "$s"
    done)"
  fi
  if [ -n "$FROM_SKELETON" ]; then
    _skel=$(skeleton_for "$wt")
    body_files="$body_files
$(for _entry in $FROM_SKELETON; do
      _t=${_entry%%=*}
      _m=${_entry#*=}
      _m=${_m%%=*}
      # Only what this PR actually carries: a `seed` entry the repo already held
      # was not written, and listing it would claim a change that is not in the
      # diff.
      # Against origin/<base>, not `--cached`: the commit has already been made
      # by the time this runs, so the index is clean.
      git -C "$wt" diff --name-only "origin/$base" HEAD -- "$_t" | grep -q . || continue
      case "$_m" in
        sync) printf -- '- `%s` (kept in step; canonical copy is `_skeletons/%s/%s`)\n' "$_t" "$_skel" "$_t" ;;
        *) printf -- '- `%s` (seeded from `_skeletons/%s/%s`; yours from now on, never overwritten again)\n' "$_t" "$_skel" "$_t" ;;
      esac
    done)"
  fi
  if [ -n "$OVERRIDES_FLOOR" ]; then
    body_files="$body_files
$(printf '%s\n' "$OVERRIDES_FLOOR" | while IFS="$TAB" read -r _ov_t _ov_c; do
      [ -n "$_ov_t" ] || continue
      # Only what this PR actually carries -- same "against origin/<base>, not
      # --cached" reasoning as the FROM_SKELETON block above.
      git -C "$wt" diff --name-only "origin/$base" HEAD -- "$_ov_t" | grep -q . || continue
      printf -- '- `%s` (pnpm.overrides floor, from `%s`: adds missing keys, removes superseded ones, and replaces a `>=A` / `>=A <B` value only where yours is strictly wider than canonical; every other value you hold is left alone)\n' "$_ov_t" "$_ov_c"
    done)"
  fi

  # Deletions this PR carries, read from the commit itself.
  removed_files=$(for f in $REQUIRES_PYTHON; do
    git -C "$wt" diff --no-renames --diff-filter=D --name-only "origin/$base" HEAD -- "$f"
  done | sed 's/.*/- `&`/')
  if [ -n "$removed_files" ]; then
    body_files="$body_files

Removed, because this repo has no \`pyproject.toml\` anywhere (\`requiresPython\`) and nothing here calls them:

$removed_files"
  fi

  # --force-with-lease: this branch is regenerated from origin/<base> on every
  # run, so a previous sync's branch is legitimately replaced -- but the lease
  # still refuses if someone else has pushed to it.
  #
  # The output is CAPTURED and classified rather than discarded. The first
  # version printed "PUSH REFUSED (run the gate there and look)" for every
  # failure, and the first real cause was a plain non-fast-forward against a
  # previous run's branch. The gate was green in that repo. A diagnostic that
  # names the wrong cause sends you to read a passing log, which is the same
  # class of defect as everything else this gate exists to catch.
  push_out=$(git -C "$wt" push --force-with-lease -u origin HEAD 2>&1)
  push_rc=$?
  if [ "$push_rc" -ne 0 ]; then
    # ORDER IS LOAD-BEARING, and the previous order named the wrong cause (#943).
    #
    # git's own rejection reason is a statement about why the push failed; hook
    # output is only evidence about the hook. So the git-level rejections are
    # matched FIRST.
    #
    # "verify ran NOTHING" used to be matched before them — and `verify.sh` prints
    # that line and exits 0 in a repo with no CI, so it appears in the output of
    # every NO-CI push whether it succeeded or not. Any failure in such a repo was
    # therefore reported as "GATE REFUSED THE PUSH". Today that sent two repos'
    # diagnosis to a gate that had exited 0, while the real cause — a stale lease —
    # went unnamed. This is the second time this classifier has named the wrong
    # cause; the comment above it records the first.
    case "$push_out" in
      *"stale info"*)
        printf '%-26s \033[31mstale lease\033[0m - run `git fetch --prune` in that clone\n' "$label" ;;
      *"non-fast-forward"*|*"fetch first"*)
        printf '%-26s \033[31mbranch diverged\033[0m - someone else pushed to chore/sync-shared\n' "$label" ;;
      *"verify failed"*|*"verify ran NOTHING"*)
        printf '%-26s \033[31mGATE REFUSED THE PUSH\033[0m - run `sh scripts/biffo.sh verify` there\n' "$label" ;;
      *)
        printf '%-26s \033[31mpush failed\033[0m: %s\n' "$label" "$(echo "$push_out" | tail -1)" ;;
    esac
    return 1
  fi
  url=$(gh pr create --repo "$slug" --base "$base" --head chore/sync-shared \
    --title "chore(shared): sync template-shared files" \
    --body "Distributed by \`biffo-template\`'s \`scripts/shared-sync.sh\`.

Sibling and plugin repos are separate repositories with no \`core-manifest.json\`, so \`biffo core upgrade\` cannot reach them. The documented channel was \"vendor into the skeleton plus a one-time manual copy-in\", which only ever helped repos created afterwards — and is why this repo was running a local gate two versions old.

Files synced verbatim from the template (see \`shared-files.json\` there):

$body_files

Run \`sh scripts/gate-coverage.sh\` after merging to see this repo's gate measured against its own CI.

🤖 Generated with [Claude Code](https://claude.com/claude-code)" 2>&1 | tail -1)
  printf '%-26s %s\n' "$label" "$url"

  # Reap the staged worktree now that its PR is open. Phase 2 never revisits a
  # repo it has already shipped, so nothing downstream still needs it, and
  # leaving it behind is the exact orphan-worktree accumulation AGENTS.md
  # section 1 exists to prevent -- four repos were found on 2026-08-02 still
  # carrying a `.worktrees/shared-sync` from a round that had shipped cleanly
  # (#1160). This does not explain why a worktree goes missing BETWEEN phases
  # (that is still open, see require_staged_worktree above); it only stops the
  # ones that survive both phases from persisting once they are no longer
  # needed, which the issue named as both a hygiene problem and unnecessary
  # extra surface for the unexplained disappearance.
  wt_log remove-post-ship "$label" "$wt"
  git -C "$d" worktree remove --force "$wt" 2>/dev/null
  git -C "$d" branch -D chore/sync-shared >/dev/null 2>&1
  release_stage_lock "$d" "$label"

  return 0
}

# Refresh an already-open sync PR's branch onto the CURRENT base, even though
# today's candidate content just failed its own rehearsal in this repo
# (biffo-template#2004 defect 2). Called only from phase 2's FAIL handling,
# and only when the survey loop above already found this repo carrying an
# open PR -- opening a brand-new PR still waits for a clean rehearsal exactly
# as before; this is about not abandoning one that is already out.
#
# The worktree at $d/.worktrees/shared-sync is exactly what phase 1's
# stage_repo call for this repo already built: checked out fresh from
# `origin/$base`, candidate files copied over it, `git add -A` already run.
# rehearse_repo only RAN the gate against that tree; it never touched it. So
# committing and force-pushing it here is not a second staging pass, it is
# the same push ship_repo does on a PASS, minus opening a PR that already
# exists.
#
# Level 3, fail closed: the only way to guarantee a sync branch can never
# reach DIRTY is to rebuild it from the base every round that touches it at
# all, regardless of whether today's content happens to pass this repo's own
# gate -- a red check on an already-open PR is a known, visible, actionable
# state; a DIRTY branch is not, it needs hand work just to look at again. The
# rehearsal failure itself is untouched by this: still reported, still
# counted in `failed` by the phase 1 loop above, still left as the thing to
# go and fix in the template. This only stops the SYMPTOM from compounding
# every day nobody has fixed it yet.
refresh_rotting_pr() {
  d="$1"
  label="$2"
  base="$3"
  wt="$d/.worktrees/shared-sync"
  if [ ! -d "$wt" ]; then
    printf '%-26s \033[31mcould not refresh its rotting PR\033[0m - staged tree missing\n' "$label"
    return 1
  fi

  commit_out=$(
    GIT_AUTHOR_NAME="biffo-shared-sync" GIT_AUTHOR_EMAIL="biffo-shared-sync@invalid" \
    GIT_COMMITTER_NAME="biffo-shared-sync" GIT_COMMITTER_EMAIL="biffo-shared-sync@invalid" \
    git -C "$wt" -c commit.gpgsign=false commit -q --no-verify -m "chore(shared): sync template-shared files

Distributed by biffo-template's scripts/shared-sync.sh. These files are held
verbatim from the template; see shared-files.json there for the list and why
this mechanism exists.

Co-Authored-By: Claude Opus 5 <noreply@anthropic.com>" 2>&1
  )
  if [ $? -ne 0 ]; then
    printf '%-26s \033[31mcould not refresh its rotting PR\033[0m - commit failed: %s\n' \
      "$label" "$(printf '%s' "$commit_out" | tail -1)"
    return 1
  fi

  push_out=$(git -C "$wt" push --force-with-lease -u origin HEAD 2>&1)
  if [ $? -ne 0 ]; then
    printf '%-26s \033[31mcould not refresh its rotting PR\033[0m - push failed: %s\n' \
      "$label" "$(printf '%s' "$push_out" | tail -1)"
    return 1
  fi
  printf '%-26s \033[33mopen sync PR refreshed onto %s\033[0m - rehearsal is still failing there (see above); its branch can no longer be BEHIND or DIRTY\n' \
    "$label" "$base"

  wt_log remove-post-rotting-refresh "$label" "$wt"
  git -C "$d" worktree remove --force "$wt" 2>/dev/null
  git -C "$d" branch -D chore/sync-shared >/dev/null 2>&1
  release_stage_lock "$d" "$label"
  return 0
}

# The list of repos this run will touch, one `label<TAB>dir<TAB>slug<TAB>base`
# per line. Written in the survey pass and read twice afterwards, so both phases
# work from the same set: a rehearsal that proved a different list of repos than
# the one that ships is worth nothing.
TARGETS=$(mktemp)
VERDICTS=$(mktemp)
# `label<TAB>number<TAB>mergeStateStatus<TAB>url` for every drifted repo that
# already carries an open `chore/sync-shared` PR, written once per repo in the
# survey loop below. Phase 2 reads it to decide whether a repo whose rehearsal
# just FAILED still gets its branch refreshed onto the base (biffo-template#2004).
ROTTEN=$(mktemp)
trap 'rm -f "$TARGETS" "$VERDICTS" "$ROTTEN"; wt_log_run_end' EXIT

printf '\nshared-file sync - template -> repos core upgrade cannot reach\n\n'

# Declared exclusions, printed BEFORE any count. A shrinking denominator is the
# quietest way for a check to start lying (#1145), so every mode that walks the
# estate says out loud which repos it is not walking, and why.
if [ -n "$EXCLUDES" ]; then
  printf '\033[33mexcluded from the measured set\033[0m -- declared in shared-files.json:\n'
  printf '%s\n' "$EXCLUDES_WHY" | while IFS= read -r line; do
    [ -n "$line" ] && printf '  %s\n' "$line"
  done
  printf '\nEvery count below is over the REMAINING repos, not the whole estate.\n\n'
fi

for d in "$ESTATE"/*/; do
  d="${d%/}"
  label=$(basename "$d")
  [ -e "$d/.git" ] || continue
  # The template is the source, not a target. It matched only because it carries
  # scripts/verify.sh, and comparing it to itself through origin/<base> reported
  # it as missing every file whenever its own dev was ahead of the checkout.
  #
  # Compare REPOSITORIES, not working-tree paths. `[ "$d" = "$TEMPLATE_ROOT" ]`
  # held only when this script was run from the primary checkout -- and AGENTS.md
  # section 1 mandates that all work happens in a worktree, where TEMPLATE_ROOT
  # is `.worktrees/<name>` and the primary checkout beside it looks like just
  # another satellite carrying scripts/verify.sh. It has no biffo.core.json and
  # no sibling/plugin marker, so nothing else excluded it either.
  #
  # It never fired because a primary checkout is normally byte-identical to
  # origin/dev, so `diff_files` reported `current` and skipped it. It fires the
  # moment the candidate files differ from origin/dev -- which is the only
  # situation this script is ever run in while iterating on a shared file. The
  # first `--rehearse` from a worktree would have staged the template as a
  # target of its own distribution and opened a sync PR against its own dev.
  #
  # is_template_dir() also excludes an INDEPENDENT clone of the template's own
  # remote (biffo-template#1841) -- git-common-dir alone only recognises a
  # WORKTREE of this checkout (#1785); a second `git clone` gets its own
  # `.git` and needs the remote-identity match alongside it.
  is_template_dir "$d" && continue
  [ -n "$ONLY" ] && [ "$label" != "$ONLY" ] && continue
  # Every directory that reaches this line is a genuine candidate this run was
  # asked to look at -- present under --estate, not the template, not excluded
  # by --repo. `considered` counts them BEFORE applies() filters, so it is
  # directly comparable to a caller's own "how many did I hand you" number
  # (the CI workflow's `cloned` count, or `ls ~/code | wc -l` by hand).
  considered=$((considered + 1))
  applies "$d" || continue
  delta=$(diff_files "$d")
  case "$delta" in
    "$UNFETCHABLE"*)
      # Not drift. This clone cannot see its own remote, so anything said about
      # its files would be a statement about a frozen ref.
      printf '%-26s \033[31mcannot fetch\033[0m - %s\n' "$label" "${delta#*	}"
      printf '%-26s   this clone cannot reach its base branch; fix the clone at %s\n' '' "$d"
      failed=$((failed + 1))
      continue
      ;;
  esac
  python_leftovers "$d" "$(resolve_base "$d")" | while IFS="$TAB" read -r _verb _path _why; do
    [ "$_verb" = keep ] || continue
    printf '%-26s \033[33mholds %s\033[0m with no Python in the repo -- not removed: %s\n' \
      "$label" "$_path" "$_why"
  done
  if [ -z "$delta" ]; then
    current=$((current + 1))
    printf '%-26s \033[32mcurrent\033[0m\n' "$label"
    continue
  fi
  drifted=$((drifted + 1))
  if [ -n "$CHECK" ]; then
    printf '%-26s \033[31mDRIFTED\033[0m%s\n' "$label" "$delta"
    continue
  fi
  slug=$(repo_slug "$d")
  base=$(gh repo view "$slug" --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)
  if [ -z "$base" ]; then
    printf '%-26s \033[31mcannot resolve default branch\033[0m\n' "$label"
    failed=$((failed + 1))
    continue
  fi
  printf '%s\t%s\t%s\t%s\n' "$label" "$d" "$slug" "$base" >> "$TARGETS"
  printf '%-26s \033[33mdrifted\033[0m%s\n' "$label" "$delta"

  # Does this repo already carry an open sync PR, and if so is it already
  # falling behind or unmergeable? Recorded regardless of state (phase 2 needs
  # to know a PR exists at all, to decide whether to refresh a repo whose
  # rehearsal fails) but only REPORTED here as its own condition when the
  # state is one a human would have to notice -- an ordinary CLEAN open PR is
  # not news, it is the expected state of "drifted, PR already out".
  #
  # `2>/dev/null` folds "no PR exists yet" and "gh could not tell" into the
  # same empty read on purpose: this is an ADDITIONAL signal layered on top of
  # the drift detection above, not a required one, so "cannot tell" here must
  # fail closed to the behaviour this round already had before defect 2 was
  # fixed (leave the repo alone) rather than risk acting on a guess.
  _pr_info=$(gh pr view chore/sync-shared -R "$slug" \
    --json number,mergeStateStatus,url --jq '[.number,.mergeStateStatus,.url] | @tsv' 2>/dev/null)
  if [ -n "$_pr_info" ]; then
    printf '%s%s%s\n' "$label" "$TAB" "$_pr_info" >> "$ROTTEN"
    case "$(printf '%s' "$_pr_info" | cut -f2)" in
      BEHIND | DIRTY)
        rotting=$((rotting + 1))
        printf '%-26s   \033[31mits open sync PR is %s\033[0m - %s (biffo-template#2004: this round refreshes the branch onto %s regardless of today'"'"'s rehearsal, so it cannot stay unmergeable)\n' \
          '' "$(printf '%s' "$_pr_info" | cut -f2)" "$(printf '%s' "$_pr_info" | cut -f3)" "$base"
        ;;
    esac
  fi
done

# `current + drifted + failed` is every repo the loop above actually looked
# at -- a repo it excluded (no `.git`, the template itself, `--repo` naming
# someone else, `applies()` saying no) never touches any of the three. All
# three at zero therefore means the survey read NOTHING, which is
# indistinguishable from "0 drifted" downstream: `--check` would print
# "0 current, 0 drifted" and exit 0, and the default path would fall straight
# through the empty-$TARGETS branch below and exit 0 too -- a clean-looking
# report earned by never having looked at a single repo. That is the exact
# shape #1291 named for the dependency audits ("this audit checked nothing.
# That is a configuration error, not a pass.") and #1295's own symptom: a
# rehearsal logging `run-start` then `run-end` with no repos staged in
# between, because it never got past this point. A genuinely quiet estate
# (every repo present, applicable, and current) still has `current` > 0, so
# this cannot fire on a real clean day -- only on an empty or
# nothing-applies `--estate`.
applicable=$((current + drifted + failed))

if [ "$applicable" -eq 0 ]; then
  echo "surveyed zero repos under --estate $ESTATE -- refusing to report a clean run against nothing" >&2
  exit 2
fi

# #1426: a run that clones 17 candidates and judges 2 of them in scope passed
# through this script (and the CI job wrapping it) with no complaint -- the
# survey itself was silently a shadow of what it was handed, and nothing said
# so out loud. `applicable` here is deliberately `current + drifted + failed`,
# i.e. every repo applies() accepted, INCLUDING the ones diff_files could not
# read -- a repo applies() let in and then failed to fetch is still evidence
# the survey reached it, and folding it into "excluded" would hide the exact
# failure #1426 was filed for (12 of 14 applicable repos went UNFETCHABLE
# because a later CI step ran with no git credentials at all).
#
# `considered` is every repo this run was actually handed (present under
# --estate, minus the template and any --repo mismatch) -- directly
# comparable to a caller's own count of what it prepared, such as the CI
# workflow's `cloned N candidate repo(s)` line.
#
# Threshold: applicable must be at least HALF of considered. Excluding
# instances (biffo.core.json) and the handful of repos that are neither a
# sibling, a plugin, nor already bridged (scripts/biffo.sh) is real and
# expected -- measured against this template's own estate on 2026-08-10, 4 of
# 17 candidates (~24%) are legitimately out of scope. Requiring at least half
# to remain applicable leaves that healthy exclusion rate more than double the
# room it currently needs, while still catching a collapse like #1426's
# 17 cloned / 2 judged-in-scope (~12%) by a wide margin. This is a coarse
# tripwire, not a precise budget -- the point is to fail LOUDLY on an
# order-of-magnitude drop, not to police the exact exclusion count.
printf '\n%s of %s repo(s) under %s judged applicable by applies()\n' \
  "$applicable" "$considered" "$ESTATE"
if [ "$considered" -gt 0 ] && [ "$((applicable * 2))" -lt "$considered" ]; then
  printf '\n\033[31mapplicable count is drastically below considered.\033[0m %s of %s (%s%%) is\n' \
    "$applicable" "$considered" "$((applicable * 100 / considered))"
  printf 'below the 50%% floor -- something is shrinking scope, not the estate. Check the\n'
  printf 'clone/checkout this run is reading (branch, depth, sparse checkout, missing\n'
  printf 'marker files) before trusting anything else this run reports.\n'
  exit 2
fi

if [ -n "$CHECK" ]; then
  printf '\n%s current, %s drifted\n' "$current" "$drifted"

  # `mustBeUniform`: the baselined ratchet (#1108). Report EVERY entry every
  # run, passing or not, so the debt stays visible even on a green morning --
  # `scripts/protection-audit.sh` makes the case at length that a guard red
  # every day trains people to stop reading it, and the drift check above feeds
  # exactly that daily dashboard (scripts/practices-daily.sh line ~355).
  #
  # Verdicts are written to a file rather than tracked in a shell variable
  # because the `while read` below is on the right of a pipe and therefore runs
  # in a subshell -- the same reason $VERDICTS exists further down for the
  # rehearsal loop. `uniform_worsened` is read back OUTSIDE that subshell.
  uniform_worsened=0
  if [ -n "$UNIFORM" ]; then
    printf '\nmustBeUniform -- baselined ratchet, asserts without writing (shared-files.json)\n\n'
    repos=$(applicable_repo_list)
    uverdicts=$(mktemp)
    printf '%s\n' "$UNIFORM" | while IFS="$TAB" read -r path baseline; do
      [ -n "$path" ] || continue
      blobs=$(mktemp)
      printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
        [ -n "$d" ] || continue
        # The blob SHA at this path in this repo's base branch IS its content
        # identity -- two repos share a SHA iff their bytes are identical, so
        # counting distinct SHAs across holders is exactly counting variants,
        # with no file ever read into this shell. A repo with no entry here
        # simply never holds the path; that is what `files` is for, not this.
        blob=$(git -C "$d" rev-parse -q --verify "origin/$base:$path" 2>/dev/null)
        [ -n "$blob" ] && echo "$blob"
      done > "$blobs"
      holders=$(wc -l < "$blobs" | tr -d ' ')
      variants=$(sort -u "$blobs" | wc -l | tr -d ' ')
      rm -f "$blobs"

      # A path held by fewer than two repos has nothing to be uniform ACROSS --
      # reporting a verdict on it would be noise, not a measurement.
      if [ "$holders" -lt 2 ]; then
        printf '  %-12s %-42s only %s holder(s) -- need >=2 to be meaningful\n' \
          'skipped' "$path" "$holders"
        printf 'skipped\n' >> "$uverdicts"
        continue
      fi

      if [ "$variants" -gt "$baseline" ]; then
        printf '  \033[31m%-12s\033[0m %-42s %s variants across %s repos (baseline %s)\n' \
          'WORSENED' "$path" "$variants" "$holders" "$baseline"
        printf 'WORSENED\n' >> "$uverdicts"
      elif [ "$variants" -eq 1 ]; then
        # Fully converged. Called out on its own regardless of what the
        # baseline says -- a ratchet that never tightens stops meaning
        # anything, so this is also where a >1 baseline gets told to drop.
        if [ "$baseline" -eq 1 ]; then
          printf '  %-12s %-42s uniform across %s repos\n' 'uniform' "$path" "$holders"
        else
          printf '  %-12s %-42s uniform across %s repos (baseline %s -- lower it to 1)\n' \
            'uniform' "$path" "$holders" "$baseline"
        fi
        printf 'uniform\n' >> "$uverdicts"
      elif [ "$variants" -lt "$baseline" ]; then
        printf '  %-12s %-42s %s variants across %s repos (baseline %s -- lower it)\n' \
          'IMPROVED' "$path" "$variants" "$holders" "$baseline"
        printf 'IMPROVED\n' >> "$uverdicts"
      else
        printf '  %-12s %-42s %s variants across %s repos (baseline %s)\n' \
          'at baseline' "$path" "$variants" "$holders" "$baseline"
        printf 'at-baseline\n' >> "$uverdicts"
      fi
    done
    grep -q '^WORSENED$' "$uverdicts" 2>/dev/null && uniform_worsened=1
    rm -f "$uverdicts"
  fi

  # ── overridesFloor ────────────────────────────────────────────────────────
  #
  # Reports a repo MISSING an override key the canonical copy declares, or
  # holding a value LOOSER than the canonical one (#2640).
  # `--check` itself never writes -- it only measures and reports, same as
  # every other list here -- but the gap it reports is no longer stuck at
  # detection: an ordinary (non-`--check`) round now delivers a missing key
  # (#1352) and tightens a strictly wider value (#2642) through
  # `stage_repo`/`ship_repo`; any other looser value is only reported. This block stays because
  # `--check` is read daily (`scripts/practices-daily.sh`) and a repo between
  # rounds can legitimately be behind for a few hours.
  overrides_missing=0
  overrides_looser=0
  overrides_wider=0
  if [ -n "$OVERRIDES_FLOOR" ]; then
    printf '\noverridesFloor -- pnpm.overrides keys every repo must declare, no looser than canonical (shared-files.json)\n'
    repos=$(applicable_repo_list)
    ofindings=$(mktemp)
    printf '%s\n' "$OVERRIDES_FLOOR" | while IFS="$TAB" read -r target canonical; do
      [ -n "$target" ] || continue
      # The canonical copy is read from THIS repo's working tree: it is the
      # source being distributed, and the run is judged against what is about to
      # ship, not against what shipped last time.
      floor=$(node -e "
        const fs=require('fs');
        try{const o=JSON.parse(fs.readFileSync('$canonical','utf8')).pnpm?.overrides||{};
        console.log(Object.keys(o).join('\\n'))}catch(e){process.exit(3)}" 2>/dev/null) || {
        printf '  \033[31m%-12s\033[0m %s\n' 'unreadable' "$canonical"
        printf 'unreadable\n' >> "$ofindings"
        continue
      }
      printf '\n  %s\n  ← %s\n' "$target" "$canonical"
      [ -n "$floor" ] || { printf '    %-12s canonical declares no overrides — nothing to enforce\n' 'skipped'; continue; }
      printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
        [ -n "$d" ] || continue
        # origin/<base>, never the working tree: a stale clone reads as estate
        # drift, and this check exists to be believed.
        have=$(git -C "$d" show "origin/$base:$target" 2>/dev/null) || continue
        # Keys are compared as whole strings inside `overrides_drift`, never
        # as shell words: a key may contain a space.
        _drift=$(printf '%s' "$have" | overrides_drift "$canonical" 2>/dev/null) &&
          n=$(printf '%s' "$have" | node -e "
            let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{
            try{console.log(Object.keys(JSON.parse(s).pnpm?.overrides||{}).length)}
            catch(e){process.exit(3)}})" 2>/dev/null) || {
          printf '    \033[31m%-12s\033[0m %-24s package.json did not parse\n' 'unreadable' "$label"
          printf 'unreadable\n' >> "$ofindings"
          continue
        }
        missing=$(printf '%s\n' "$_drift" | sed -n 's/^missing //p' | join_keys ', ')
        superseded=$(printf '%s\n' "$_drift" | sed -n 's/^superseded //p' | join_keys ', ')
        looser=$(printf '%s\n' "$_drift" | sed -n 's/^looser //p')
        wider=$(printf '%s\n' "$_drift" | sed -n 's/^wider //p')
        if [ -n "$looser" ]; then
          # One line per key, carrying both values.
          printf '%s\n' "$looser" | while IFS= read -r key; do
            values=$(printf '%s' "$have" | node -e '
              const fs = require("fs")
              const k = process.argv[2]
              const at = (f) => JSON.stringify(JSON.parse(fs.readFileSync(f, "utf8")).pnpm.overrides[k])
              console.log(k + ": " + at(0) + " is looser than canonical " + at(process.argv[1]))
            ' "$canonical" "$key")
            if printf '%s\n' "$wider" | grep -qxF -- "$key"; then
              values="$values (replaceable: a round rewrites it)"
              printf 'wider\n' >> "$ofindings"
            else
              values="$values (not rewritten: needs a manual edit)"
              printf 'looser\n' >> "$ofindings"
            fi
            printf '    \033[31m%-12s\033[0m %-24s %s\n' 'LOOSER' "$label" "$values"
          done
        fi
        if [ -n "$superseded" ]; then
          printf '    \033[31m%-12s\033[0m %-24s superseded (canonical key wins): %s\n' 'SUPERSEDED' "$label" "$superseded"
          printf 'missing\n' >> "$ofindings"
        fi
        if [ -n "$missing" ]; then
          printf '    \033[31m%-12s\033[0m %-24s missing: %s\n' 'MISSING' "$label" "$missing"
          printf 'missing\n' >> "$ofindings"
        elif [ -n "$superseded" ] || [ -n "$looser" ]; then
          :
        else
          printf '    %-12s %-24s %s override(s), floor met\n' 'ok' "$label" "$n"
        fi
      done
    done
    if grep -qE '^(missing|unreadable)$' "$ofindings" 2>/dev/null; then overrides_missing=1; fi
    if grep -qx 'looser' "$ofindings" 2>/dev/null; then overrides_looser=1; fi
    if grep -qx 'wider' "$ofindings" 2>/dev/null; then overrides_wider=1; fi
    rm -f "$ofindings"
  fi

  # `keyMustBeUniform`: the baselined ratchet's sibling (#1352, #1367). Same
  # reporting posture as `mustBeUniform` immediately above -- every entry,
  # every run -- but the unit compared is a canonicalised JSON subtree, not a
  # whole file's blob SHA, so `apps/frontend/package.json` can differ freely
  # in `name`/`version`/`dependencies` while `pnpm.overrides` must not.
  #
  # `key_worsened` is read back OUTSIDE the piped `while` for the same reason
  # `uniform_worsened` is: a pipe's right-hand side is a subshell in dash.
  key_worsened=0
  if [ -n "$KEY_UNIFORM" ]; then
    printf '\nkeyMustBeUniform -- baselined ratchet over a JSON subtree, asserts without writing (shared-files.json)\n\n'
    repos=$(applicable_repo_list)
    kverdicts=$(mktemp)
    printf '%s\n' "$KEY_UNIFORM" | while IFS="$TAB" read -r file keypath baseline; do
      [ -n "$file" ] || continue
      label="$file#$keypath"
      values=$(mktemp)
      printf '%s\n' "$repos" | while IFS="$TAB" read -r rlabel d base; do
        [ -n "$d" ] || continue
        # A holder is a repo that has the FILE -- same rule as mustBeUniform.
        # Whether it has the KEY inside is a VALUE (possibly `<absent>`), not
        # a holder test: that is exactly the #1352 shape, a sibling silently
        # missing an override, and it must count as a variant rather than be
        # skipped the way a repo missing the whole file is.
        blob=$(git -C "$d" rev-parse -q --verify "origin/$base:$file" 2>/dev/null)
        [ -n "$blob" ] || continue
        canon=$(git -C "$d" show "origin/$base:$file" 2>/dev/null | key_canon "$keypath")
        [ -n "$canon" ] || canon='<unreadable>'
        echo "$canon"
      done > "$values"
      holders=$(wc -l < "$values" | tr -d ' ')
      variants=$(sort -u "$values" | wc -l | tr -d ' ')
      rm -f "$values"

      if [ "$holders" -lt 2 ]; then
        printf '  %-12s %-46s only %s holder(s) -- need >=2 to be meaningful\n' \
          'skipped' "$label" "$holders"
        printf 'skipped\n' >> "$kverdicts"
        continue
      fi

      if [ "$variants" -gt "$baseline" ]; then
        printf '  \033[31m%-12s\033[0m %-46s %s variants across %s repos (baseline %s)\n' \
          'WORSENED' "$label" "$variants" "$holders" "$baseline"
        printf 'WORSENED\n' >> "$kverdicts"
      elif [ "$variants" -eq 1 ]; then
        if [ "$baseline" -eq 1 ]; then
          printf '  %-12s %-46s uniform across %s repos\n' 'uniform' "$label" "$holders"
        else
          printf '  %-12s %-46s uniform across %s repos (baseline %s -- lower it to 1)\n' \
            'uniform' "$label" "$holders" "$baseline"
        fi
        printf 'uniform\n' >> "$kverdicts"
      elif [ "$variants" -lt "$baseline" ]; then
        printf '  %-12s %-46s %s variants across %s repos (baseline %s -- lower it)\n' \
          'IMPROVED' "$label" "$variants" "$holders" "$baseline"
        printf 'IMPROVED\n' >> "$kverdicts"
      else
        printf '  %-12s %-46s %s variants across %s repos (baseline %s)\n' \
          'at baseline' "$label" "$variants" "$holders" "$baseline"
        printf 'at-baseline\n' >> "$kverdicts"
      fi
    done
    grep -q '^WORSENED$' "$kverdicts" 2>/dev/null && key_worsened=1
    rm -f "$kverdicts"
  fi

  # `scripts/*.test.sh` self-test wiring (#1909) -- measure-only, like the
  # three checks above it. Unlike them it has no corresponding entry in
  # `shared-files.json`: it is not a declared list of paths this repo owns,
  # it is a rule derived purely from each repo's own tree (glob its guards,
  # glob its workflows, ask whether the first calls the second).
  #
  # `guard-self-test-wiring.sh` (#1705) answers "does every guard this repo
  # holds actually get executed by this repo's own CI?" for the repo it runs
  # in. It is not itself in `files`/`filesFromSkeleton`, so it only ever
  # answered that question about biffo-template. #1710 closed the equivalent
  # gap for repos scaffolded from the sibling skeleton FROM NOW ON, by
  # inlining an equivalent check into
  # `_skeletons/sibling-template/.github/workflows/ci.yml` -- but, same shape
  # as every skeleton improvement this file exists to correct for, that only
  # ever helps a repo created afterwards. It never reaches the six already-
  # live siblings, which only ever receive files retroactively through a
  # shared-sync PR -- the case that gated tabsii-com/tabsii-geo#84.
  #
  # This is the generic form, run at the distribution point rather than
  # per-repo, so it closes the CLASS rather than one instance: it does not
  # need biffo-template to know in advance which future guard script will
  # ship unwired. It globs `scripts/*.test.sh` in EVERY applicable repo's own
  # `origin/<base>` tree and checks EVERY workflow file in that SAME repo --
  # same two rules `guard-self-test-wiring.sh` uses (a real, non-comment
  # reference anywhere in `.github/workflows/*.yml` counts as wired; nothing
  # is re-run here, only checked for a caller), just evaluated from outside
  # the repo instead of from inside it.
  #
  # A repo holding zero `scripts/*.test.sh` files is not a finding -- most
  # plugin repos hold none yet, and "holds no guards" is not what this
  # measures. A repo holding at least one, with at least one of those having
  # no caller anywhere in its own `.github/workflows/*.yml`, is.
  self_test_unwired=0
  printf '\nself-test wiring -- every scripts/*.test.sh a repo holds must have a caller in its own .github/workflows/*.yml (#1909)\n\n'
  repos=$(applicable_repo_list)
  stfindings=$(mktemp)
  printf '%s\n' "$repos" | while IFS="$TAB" read -r label d base; do
    [ -n "$d" ] || continue
    guards=$(git -C "$d" ls-tree -r --name-only "origin/$base" 2>/dev/null |
      grep -E '^scripts/[^/]+\.test\.sh$' || true)
    [ -n "$guards" ] || continue

    wfiles=$(git -C "$d" ls-tree -r --name-only "origin/$base" 2>/dev/null |
      grep -E '^\.github/workflows/[^/]+\.ya?ml$' || true)
    wired=$(mktemp)
    for wf in $wfiles; do
      git -C "$d" show "origin/$base:$wf" 2>/dev/null |
        grep -v '^[[:space:]]*#' |
        grep -o 'scripts/[A-Za-z0-9_-]*\.test\.sh'
    done | sort -u > "$wired"

    unwired=""
    guard_n=0
    for g in $guards; do
      guard_n=$((guard_n + 1))
      name=$(basename "$g")
      grep -qx "scripts/${name}" "$wired" || unwired="${unwired} ${name}"
    done
    rm -f "$wired"

    if [ -n "$unwired" ]; then
      printf '  \033[31m%-12s\033[0m %-24s no caller anywhere in .github/workflows for:%s\n' \
        'UNWIRED' "$label" "$unwired"
      printf 'unwired\n' >> "$stfindings"
    else
      printf '  %-12s %-24s %s guard(s), all wired\n' 'ok' "$label" "$guard_n"
    fi
  done
  grep -qx 'unwired' "$stfindings" 2>/dev/null && self_test_unwired=1
  rm -f "$stfindings"

  # A repo whose clone could not be fetched was neither current nor drifted --
  # it was unreadable, and exiting 0 over it is the fail-open this check exists
  # to remove one level down. `--check` feeds the daily dashboard, where a 0
  # renders as OK; a repo nobody could read must not be part of that OK.
  if [ "${failed:-0}" -gt 0 ]; then
    printf '\n\033[31m%s repo(s) could not be read.\033[0m Their drift is unknown, not clean.\n\n' \
      "$failed"
    exit 1
  fi

  if [ "$drifted" -gt 0 ] || [ "$uniform_worsened" -gt 0 ] || [ "${overrides_missing:-0}" -gt 0 ] ||
    [ "$key_worsened" -gt 0 ] || [ "${self_test_unwired:-0}" -gt 0 ] ||
    [ "${overrides_looser:-0}" -gt 0 ] || [ "${overrides_wider:-0}" -gt 0 ]; then
    if [ "$drifted" -gt 0 ]; then
      printf '\n\033[31mShared files have drifted.\033[0m Run without --check to open sync PRs.\n'
    fi
    if [ "$uniform_worsened" -gt 0 ]; then
      printf '\n\033[31mA mustBeUniform path exceeded its baseline.\033[0m That is a NEW divergence,\n'
      printf 'not the pre-existing residue the baseline tolerates -- reconcile the copies by\n'
      printf 'hand (see AGENTS.md section 9, "Reconcile before you distribute") rather than\n'
      printf 'raising the baseline to match.\n'
    fi
    if [ "${overrides_missing:-0}" -gt 0 ]; then
      printf '\n\033[31mA repo is missing an override the canonical copy declares.\033[0m\n'
      printf 'Running WITHOUT --check opens a sync PR that adds the missing key(s) (#1352).\n'
      printf 'If the round refuses that repo, add them by hand, refresh its lockfile, and check what\n'
      printf 'the override was FOR -- a missing security floor usually means the repo is still\n'
      printf 'resolving the vulnerable version, not merely that a line is absent.\n'
    fi
    if [ "${overrides_looser:-0}" -gt 0 ]; then
      printf '\n\033[31mA repo holds an override value looser than the canonical copy.\033[0m\n'
      printf 'Running WITHOUT --check will NOT fix this: a round rewrites only a value that is\n'
      printf 'strictly wider than canonical, never one with a higher floor or another form.\n'
      printf 'Tighten it by hand and refresh the lockfile.\n'
    fi
    if [ "$key_worsened" -gt 0 ]; then
      printf '\n\033[31mA keyMustBeUniform key exceeded its baseline.\033[0m That is a NEW\n'
      printf 'divergence in a subtree that must match, not the pre-existing residue the\n'
      printf 'baseline tolerates -- reconcile the copies by hand rather than raising the\n'
      printf 'baseline to match.\n'
    fi
    if [ "${self_test_unwired:-0}" -gt 0 ]; then
      printf '\n\033[31mA repo holds a scripts/*.test.sh guard with no caller anywhere in its own\033[0m\n'
      printf '\033[31m.github/workflows/*.yml.\033[0m (#1909) That guard contributes nothing to CI and\n'
      printf 'looks exactly like coverage from the workflow file alone -- add a `run:` line\n'
      printf 'invoking it (see scripts/guard-self-test-wiring.sh for the two accepted shapes:\n'
      printf 'a direct call, or a wrapped one for a runner missing a toolchain the guard needs).\n'
    fi
    printf '\n'
    exit 1
  fi
  printf '\n'
  exit 0
fi

if [ ! -s "$TARGETS" ]; then
  printf '\n%s current, %s drifted\n\n' "$current" "$drifted"
  [ "${failed:-0}" -gt 0 ] && exit 1
  exit 0
fi

# ---- The round gate ----------------------------------------------------------
#
# A round is not free: it opens one PR per drifted repo and nothing auto-merges
# them, so every round a human starts is ~12 more merges somebody has to land.
# On 2026-08-03 seven ad-hoc rounds produced 81 merges across 12 repos, 69 of
# them avoidable -- the estate's ENTIRE avoidable-merge count for the day, from
# this one script. Batching to one scheduled round takes that to ~12.
#
# So the default becomes "wait for the round", and shipping immediately becomes
# a thing you say out loud. "People will just stop running it by hand once a
# schedule exists" is behavioural, and this repo's own thesis -- argued at
# length in docs/guides/development-practices.md -- is that documented is not
# prevented.
#
# It is deliberately fail-OPEN on the schedule's absence, which is the opposite
# posture to most gates here and is the right one. If the daily round is not
# actually running, gating the manual path would leave drift undistributed
# forever while printing a confident message about a round that never comes --
# strictly worse than no gate. So the marker is written by the RUN, not by the
# install, and it ages out: a schedule that dies stops gating within 48 hours
# and the manual path reopens by itself.
_scheduled_round_is_live() {
  # Beside the ESTATE, not in `$HOME`. The question this answers is "has a
  # scheduled round run for THIS estate", so the estate is what it should be
  # keyed to — and a `$HOME`-global path made the answer depend on the machine
  # rather than the subject.
  #
  # That is not theoretical: the first version defaulted to
  # `$HOME/.shared-sync-daily.last`, and the moment a real round wrote one, seven
  # fixture tests began failing on this workstation — they drive throwaway
  # estates in `/tmp` and never set the variable, so they read the developer's
  # own marker and the gate stopped their rounds. CI has no marker, so it stayed
  # green: a local-gate/CI divergence in the direction that is hardest to
  # believe, where the suite passes in the place nobody is watching and fails in
  # the place somebody is.
  #
  # Keying it to `$ESTATE` fixes both at once and needs no test to know the gate
  # exists: a fixture estate is a fresh temp directory, so it has no marker, so
  # the gate is inert there by construction rather than by an opt-out somebody
  # has to remember at each call site.
  _marker="${SHARED_SYNC_MARKER:-$ESTATE/.shared-sync-daily.last}"
  [ -f "$_marker" ] || return 1
  _now_s=$(date +%s)
  _marker_s=$(date -r "$_marker" +%s 2>/dev/null || echo 0)
  [ "$((_now_s - _marker_s))" -lt 172800 ]
}

if [ -z "$SCHEDULED" ] && [ -z "$NOW" ]; then
  if _scheduled_round_is_live; then
    printf '\n%s current, %s drifted -- \033[33mnot shipping\033[0m\n\n' "$current" "$drifted"
    printf 'A scheduled round runs daily (scripts/shared-sync-daily.sh, last run %s).\n' \
      "$(cat "${SHARED_SYNC_MARKER:-$ESTATE/.shared-sync-daily.last}" 2>/dev/null || echo unknown)"
    printf 'Starting another one by hand costs %s more PRs that somebody has to merge,\n' "$drifted"
    printf 'and that cost was 69 of the estate'"'"'s 69 avoidable merges on 2026-08-03.\n\n'
    printf '  wait      the next round distributes this automatically\n'
    printf '  --now     ship immediately anyway (governance change that must not wait)\n'
    printf '  --check   report drift without opening anything\n\n'
    exit 0
  fi
  printf '\n\033[33mNo scheduled round has run in the last 48h\033[0m -- shipping this one, because\n'
  printf 'gating it would leave drift undistributed with nothing to pick it up.\n'
  printf 'Install the daily round to stop paying for ad-hoc ones; the crontab line is\n'
  printf 'in the header of scripts/shared-sync-daily.sh.\n'
fi

# ---- Phase 1: rehearse -------------------------------------------------------
#
# Every target, before any of them ships. The order matters: staging repo 7 and
# finding the gate broken there must not leave six PRs already open in repos
# 1-6 -- which is why the FULL verdict table is gathered before phase 2 opens
# anything, rather than shipping incrementally as each repo's rehearsal
# finishes.
#
# A rehearsal FAILURE in one repo does NOT abort the round for every other
# repo (biffo-template#1632). It used to: one candidate failing its gate --
# including a stray local scratch clone that was never a real satellite at
# all -- set `rehearsal_failures` and the round exited 1 before phase 2 ever
# ran, so 14 legitimate satellites got zero convergence for 14 consecutive
# days over a single bad candidate. That is the exact shape #1836 already
# fixed for a STAGING failure (a repo's own git state, e.g. undestroyable
# foreign debris) -- contained to that repo, everyone else still ships. A
# rehearsal failure gets the same containment here: by the time phase 1's loop
# finishes, every OTHER repo's verdict is already known (PASS or NO-CI), so
# there is nothing left to protect them from -- their own gate already proved
# the candidate files safe FOR THEM. The failing repo is excluded from phase 2
# (see the `FAIL` skip there) and its staged worktree is left in place for a
# human to look at, same as before; it just no longer holds every other
# satellite hostage while that happens.
if [ -n "$NO_REHEARSE" ]; then
  printf '\n\033[31m--no-rehearse: shipping %s repos unproven.\033[0m ' "$(wc -l < "$TARGETS" | tr -d ' ')"
  printf 'Nothing has run the gate against these candidates.\n'
else
  printf '\nrehearsing %s repos - staging the candidates and running each gate\n\n' \
    "$(wc -l < "$TARGETS" | tr -d ' ')"
  # The staged `.biffo-shared-version` pins every satellite's bridge to
  # `npx @biffo/cli@<that version>`. Right after a merge the tag exists before
  # the npm publish finishes, so every rehearsal would fail on ETARGET/E404.
  # Check once, wait a bounded time, and name it as its own verdict rather
  # than a FAIL per satellite. Only a definite "not found" counts; any other
  # npm trouble (offline, registry blip) falls through to the rehearsals.
  _pin=$(git -C "$TEMPLATE_ROOT" describe --tags --match 'core-v*' --abbrev=0 2>/dev/null | sed 's/^core-v//')
  if [ -n "$_pin" ] && [ -s "$TARGETS" ]; then
    _tries=${SHARED_SYNC_NPM_VIEW_TRIES:-10}
    _wait=${SHARED_SYNC_NPM_VIEW_WAIT:-30}
    _n=0
    while :; do
      _n=$((_n + 1))
      _view_rc=0
      _view_out=$(npm view "@biffo/cli@$_pin" version 2>&1) || _view_rc=$?
      [ "$_view_rc" -eq 0 ] && break
      case "$_view_out" in
        *E404*|*ETARGET*|*"No match found"*) ;;
        *) break ;;
      esac
      if [ "$_n" -ge "$_tries" ]; then
        printf '\033[31mCLI %s not yet published\033[0m - @biffo/cli@%s is not on npm after %s checks, so no satellite bridge can run it.\n' \
          "$_pin" "$_pin" "$_n"
        printf 'Nothing was rehearsed or shipped. Re-run once the npm publish completes.\n\n'
        exit 1
      fi
      printf 'waiting for @biffo/cli@%s on npm (check %s/%s)\n' "$_pin" "$_n" "$_tries"
      sleep "$_wait"
    done
  fi
  rehearsal_failures=0
  blocked=0
  while IFS="$TAB" read -r label d slug base; do
    # Read the status IMMEDIATELY. `if ! stage_repo ...` would have collapsed
    # "could not stage" (1) and "nothing to sync" (2) into one branch, and
    # reported a repo that was already current as a staging failure.
    stage_repo "$d" "$label" "$base"
    stage_rc=$?
    if [ "$stage_rc" -eq 2 ]; then
      printf '%-26s \033[32mnothing to sync\033[0m\n' "$label"
      printf '%s%s%s%s%s\n' "$label" "$TAB" SKIP "$TAB" 'nothing to sync' >> "$VERDICTS"
      continue
    fi
    # 3 is its own outcome, not a staging failure (#1577): the repo staged
    # fine, and the guard refused because a candidate file would DELETE tests
    # this satellite has and the canonical copy does not. Reporting it as
    # "fetch or worktree failed" would send whoever reads this table looking
    # at git rather than at the two files -- and the fix is upstream in the
    # template (fold the satellite's tests into the canonical copy, #1575 is
    # the worked example), not in the satellite.
    if [ "$stage_rc" -eq 3 ]; then
      printf '%-26s \033[31mWOULD DELETE CONTENT\033[0m - see the refusal above\n' "$label"
      printf '%s%s%s%s%s\n' "$label" "$TAB" FAIL "$TAB" \
        'canonical copy is not a superset -- would delete satellite tests' >> "$VERDICTS"
      rehearsal_failures=$((rehearsal_failures + 1))
      continue
    fi
    # 4 is "the reduction check could not run" (missing tsx / CLI, exit
    # 126/127). Still a refusal, but it says nothing about the content.
    if [ "$stage_rc" -eq 4 ]; then
      printf '%-26s \033[31mREDUCTION CHECK COULD NOT RUN\033[0m - toolchain missing (cli/node_modules/.bin/tsx); run pnpm install in the template\n' "$label"
      printf '%s%s%s%s%s\n' "$label" "$TAB" FAIL "$TAB" \
        'reduction check could not run -- cli toolchain (tsx) missing, nothing judged' >> "$VERDICTS"
      rehearsal_failures=$((rehearsal_failures + 1))
      continue
    fi
    # biffo-template#1836: everything else stage_repo returns 1 for (a fetch
    # blip, a stale lock, or -- the #1785/#1829 case -- `reclaim_sync_branch`
    # correctly refusing to force-remove a foreign worktree it cannot prove is
    # safe to destroy) says only that THIS repo's own local git state could
    # not be brought to a stageable tree. None of those are evidence that the
    # CANDIDATE FILES are broken. This is BLOCKED, not FAIL: excluded from
    # THIS repo's own shipment (see the phase 2 skip check below) and counted
    # in the overall `failed` tally so the run never reports quiet success,
    # but it does not touch `rehearsal_failures` and so cannot block any other
    # repo's PR. (Since #1632, a genuine rehearsal FAIL is contained the same
    # way -- see the comment above this loop -- but BLOCKED is kept as its own
    # distinct verdict rather than folded into FAIL: a repo's own git
    # housekeeping failing to stage says nothing about whether the candidate
    # files themselves are broken, which is worth knowing when reading the
    # report.)
    if [ "$stage_rc" -ne 0 ]; then
      printf '%-26s \033[31mCANNOT STAGE\033[0m - fetch or worktree failed; skipping only this repo, round continues\n' "$label"
      printf '%s%s%s%s%s\n' "$label" "$TAB" BLOCKED "$TAB" \
        'could not stage -- needs manual investigation, see log above' >> "$VERDICTS"
      blocked=$((blocked + 1))
      failed=$((failed + 1))
      continue
    fi
    verdict_line=$(rehearse_repo "$d/.worktrees/shared-sync")
    verdict=$(printf '%s' "$verdict_line" | cut -f1)
    detail=$(printf '%s' "$verdict_line" | cut -f2-)
    case "$verdict" in
      PASS)  printf '%-26s \033[32mPASS\033[0m  %s\n' "$label" "$detail" ;;
      NO-CI) printf '%-26s \033[90mNO-CI\033[0m %s\n' "$label" "$detail" ;;
      INCONCLUSIVE)
        printf '%-26s \033[33mINCONCLUSIVE\033[0m  lanes: %s\n' "$label" "$detail"
        if grep -q "^$label${TAB}" "$ROTTEN" 2>/dev/null; then
          printf '%-26s       has an open sync PR -- phase 2 refreshes its branch onto the base, then reaps this tree\n' ''
        else
          printf '%-26s       staged tree left at %s\n' '' "$d/.worktrees/shared-sync"
        fi
        rehearsal_failures=$((rehearsal_failures + 1)) ;;
      *)
        printf '%-26s \033[31mFAIL\033[0m  %s\n' "$label" "$detail"
        # biffo-template#2004 defect 2: a repo already carrying an open sync
        # PR (recorded in $ROTTEN by the survey loop, before phase 1 ever
        # runs) does NOT keep this staged tree around -- phase 2 commits and
        # pushes it anyway, to refresh that PR's branch onto the base, then
        # reaps it exactly as a successful ship would. Saying "left at ..."
        # for a tree that is about to be pushed and removed would be false.
        if grep -q "^$label${TAB}" "$ROTTEN" 2>/dev/null; then
          printf '%-26s       has an open sync PR -- phase 2 refreshes its branch onto the base despite this failure, then reaps this tree\n' ''
        else
          printf '%-26s       staged tree left at %s\n' '' "$d/.worktrees/shared-sync"
        fi
        rehearsal_failures=$((rehearsal_failures + 1)) ;;
    esac
    printf '%s%s%s%s%s\n' "$label" "$TAB" "$verdict" "$TAB" "$detail" >> "$VERDICTS"
  done < "$TARGETS"

  if [ "$rehearsal_failures" -gt 0 ]; then
    printf '\n\033[31mrehearsal failed in %s repo(s)\033[0m -- excluded from this round; every\n' \
      "$rehearsal_failures"
    printf 'other candidate that rehearsed clean still ships (biffo-template#1632: one\n'
    printf 'broken or unreadable candidate must not hold every other satellite hostage).\n'
    printf 'Fix the candidate files here in the template -- or, if a failing target is not\n'
    printf 'a real satellite at all (a stray local clone, say), remove it -- then run this\n'
    printf 'again to pick up the excluded repo(s).\n'
    printf 'The failing repos keep their staged worktree so the gate can be run there.\n\n'
    while IFS="$TAB" read -r label verdict detail; do
      case "$verdict" in FAIL|INCONCLUSIVE) ;; *) continue ;; esac
      printf '  %-24s %s %s\n' "$label" "$verdict" "$detail"
      # Counted here, not in the phase-1 loop above: `rehearsal_failures` is
      # scoped to THIS gate (it also decides the phase-2 skip), while `failed`
      # is the run's overall tally used for the final summary and exit code.
      # Keeping them separate is what let BLOCKED do the same thing already
      # (`blocked`/`failed` above) without a rehearsal failure double-counting.
      failed=$((failed + 1))
    done < "$VERDICTS"
    printf '\n'
  fi
  if [ "$blocked" -gt 0 ]; then
    printf '\n\033[33m%s repo(s) blocked from staging\033[0m -- their own local git state could not\n' \
      "$blocked"
    printf 'be made ready (see CANNOT STAGE lines above); they are excluded from this\n'
    printf 'round and counted in the failure total below. Investigate each by hand --\n'
    printf 'nothing here pages on it, so it will keep recurring silently until someone\n'
    printf 'does. Every other repo still ships: a staging problem local to one repo is\n'
    printf 'not evidence the candidate files are unsafe anywhere else.\n'
  fi
  if [ "$rehearsal_failures" -gt 0 ] || [ "$blocked" -gt 0 ]; then
    printf '\nrehearsal clean in every other repo\n'
  else
    printf '\nrehearsal clean in every repo\n'
  fi
fi

if [ -n "$REHEARSE_ONLY" ]; then
  # Staged worktrees are left in place deliberately: --rehearse answers "would
  # this land?", and the tree that answered it is the thing to go and look at.
  printf '\n--rehearse: nothing pushed, no PRs opened. Staged trees are at\n'
  printf '<repo>/.worktrees/shared-sync; re-run without --rehearse to ship.\n\n'
  exit 0
fi

# ---- Phase 2: ship -----------------------------------------------------------
printf '\nopening PRs\n\n'
while IFS="$TAB" read -r label d slug base; do
  grep -q "^$label${TAB}SKIP${TAB}" "$VERDICTS" 2>/dev/null && continue
  # biffo-template#1836: BLOCKED repos were already counted in `failed` when
  # phase 1 found them un-stageable, and stage_repo already cleaned up after
  # itself on that path -- there is no staged worktree here to ship. Re-running
  # stage_repo would just reproduce the identical refusal a second time.
  grep -q "^$label${TAB}BLOCKED${TAB}" "$VERDICTS" 2>/dev/null && continue
  # biffo-template#1632: a rehearsal FAILURE is isolated to its own repo (see
  # the phase 1 report above) -- already counted in `failed` there. ship_repo
  # (which would open a PR nobody asked for on a tree that failed its own
  # gate) must never run against it, and that part is unchanged.
  #
  # biffo-template#2004 defect 2: what changed is that a repo whose rehearsal
  # just failed is not necessarily starting from nothing -- the survey loop
  # recorded, in $ROTTEN, every drifted repo that already carries an open
  # sync PR. For one of those, leaving the staged worktree untouched (the old
  # behaviour) means the branch that PR points at never moves again until
  # someone happens to fix the rehearsal failure in the template -- which is
  # exactly how two real PRs fell BEHIND and then went DIRTY while this
  # repo's own gate kept failing for other reasons. refresh_rotting_pr commits
  # and force-pushes the SAME staged tree onto the current base regardless,
  # so the branch itself can never be BEHIND or DIRTY even while the content
  # it carries keeps failing the gate -- and it reaps the worktree on success,
  # same as ship_repo does. A repo with no open PR yet gets none of this: the
  # worktree is left in place for a human to inspect, same as before.
  if grep -qE "^$label${TAB}(FAIL|INCONCLUSIVE)${TAB}" "$VERDICTS" 2>/dev/null; then
    if grep -q "^$label${TAB}" "$ROTTEN" 2>/dev/null; then
      if refresh_rotting_pr "$d" "$label" "$base"; then
        rotting_refreshed=$((rotting_refreshed + 1))
      fi
      # Not `failed=$((failed + 1))` either way: phase 1's own FAIL-verdict
      # loop already counted this repo once, and a refresh outcome here is
      # additional information about the SAME failure, not a second one.
    fi
    continue
  fi
  # --no-rehearse skips phase 1 entirely, so nothing has staged these yet.
  if [ -n "$NO_REHEARSE" ]; then
    stage_repo "$d" "$label" "$base"
    case $? in
      2) printf '%-26s \033[32mnothing to sync\033[0m\n' "$label"; continue ;;
      3) printf '%-26s \033[31mWOULD DELETE CONTENT\033[0m - refused (#1577)\n' "$label"
         failed=$((failed + 1)); continue ;;
      4) printf '%-26s \033[31mREDUCTION CHECK COULD NOT RUN\033[0m - toolchain missing (cli/node_modules/.bin/tsx)\n' "$label"
         failed=$((failed + 1)); continue ;;
      1) printf '%-26s \033[31mCANNOT STAGE\033[0m\n' "$label"; failed=$((failed + 1)); continue ;;
    esac
  fi
  if ship_repo "$d" "$label" "$slug" "$base"; then
    synced=$((synced + 1))
    # A repo that rehearsed PASS and was already in $ROTTEN got refreshed by
    # the ordinary ship_repo push above (it rebuilds the branch from the
    # current base every time, same as refresh_rotting_pr does for a FAIL) --
    # count it here so the summary below never says a rotting PR was left
    # unrefreshed when it was fixed by the normal path.
    grep -q "^$label${TAB}" "$ROTTEN" 2>/dev/null && rotting_refreshed=$((rotting_refreshed + 1))
  else
    failed=$((failed + 1))
  fi
done < "$TARGETS"

printf '\n%s current, %s drifted, %s PR(s) opened' "$current" "$drifted" "$synced"
[ "${failed:-0}" -gt 0 ] && printf ', \033[31m%s failed\033[0m' "$failed"
printf '\n'
# Distinct from the drifted count above on purpose (biffo-template#2004 defect
# 2): a rotting PR is not "drift nothing has shipped for yet", it is "already
# shipped, and nothing merged it before its branch started decaying" -- folding
# it into `drifted` is what let two of them decay all the way to DIRTY while
# every daily report kept saying only "drifted".
if [ "${rotting:-0}" -gt 0 ]; then
  printf '\033[33m%s already-open sync PR(s) were BEHIND or DIRTY\033[0m going into this round' \
    "$rotting"
  if [ "${rotting_refreshed:-0}" -gt 0 ]; then
    printf ' -- %s refreshed onto the current base, so %s branch can no longer be unmergeable\n' \
      "$rotting_refreshed" "$([ "$rotting_refreshed" -eq 1 ] && echo its || echo their)"
  else
    printf ' -- see the lines above for why none could be refreshed this round\n'
  fi
fi
printf '\n'
[ "${failed:-0}" -gt 0 ] && exit 1
exit 0
