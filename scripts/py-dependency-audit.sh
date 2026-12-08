#!/bin/sh
#
# Python dependency audit that fails the build on a real advisory but NOT on a
# broken registry/network response (#591) — same class of flake as the JS
# dependency audit (scripts/js-dependency-audit.sh), applied preventively here
# since pip-audit queries PyPI/OSV over the network per dependency and is
# subject to the same kind of transient hiccup.
#
# `pip-audit -f json` emits a `{"dependencies": [{"name", "version", "vulns"},
# ...]}` shape on a real run; a network/parse failure produces no parseable
# JSON at all (traceback on stderr, non-zero exit, empty/partial stdout). So we
# fail only when the parsed output actually contains a vulnerability, retry a
# few times on an unparseable run, and treat a persistent failure as
# INCONCLUSIVE (warn, don't block) rather than as a vulnerability.
# "Couldn't run the check" and "the check found a problem" must not be the same
# signal on a required gate.
#
# ## Skeleton lockfiles are audited too (#719)
#
# `_skeletons/**/` are scaffolding trees: `biffo sibling create` / `plugin
# create` copy them verbatim into a brand-new repo. They are NOT part of this
# repo's uv project, so `uv sync` never installs them and a workspace-scoped
# `uv run pip-audit` never saw them — which meant the Python half of every
# scaffolded sibling came from a lockfile no CI gate had ever looked at.
#
# #644 closed exactly this hole for the JS skeleton lockfile, where it had
# already cost four unseen high-severity advisories; this is the same hole one
# language over. It is the fail-open shape this file already exists to fight,
# one level up: the gate was green because it was not looking, and "we checked
# and it is clean" read identically to "we never checked".
#
# Unlike `pnpm audit --ignore-workspace`, pip-audit cannot simply be run inside
# a nested directory: it is not an installed environment, and pip-audit's
# default mode audits an environment. So we export `--frozen` requirements from
# the nested lockfile (a read of the committed lock, no re-resolution) and
# audit those with `-r`, from the workspace, which is where pip-audit is
# actually installed.
#
# ## Discovery, not a fixed path list (#1270)
#
# A fixed sweep of "workspace + `_skeletons/**`" is the same shape of gap one
# level further down: it reports clean on any uv.lock outside that pair, and an
# INSTANCE grows trees this repo never has — vendored plugin services such as
# `services/idea-scout/uv.lock`. Found live: that lockfile and
# `services/ideation/uv.lock` both sat on `cryptography@49.0.0` (CVE-2026-69247)
# while this gate stayed green, because it never looked there.
#
# So every uv.lock under the repo is DISCOVERED by walking from the git root,
# rather than assumed from a hardcoded list — see "Discover the trees" below.
#
# ## This file is distributed verbatim (#743)
#
# Both skeletons and every existing sibling/plugin repo hold a BYTE-IDENTICAL
# copy, listed in `shared-files.json` and pushed by `scripts/shared-sync.sh`.
# Until then the hardening above lived in this repo only, while both skeletons
# shipped a raw `uv run pip-audit` — so every satellite was born with the
# original defect and reddened a required check on any PyPI/OSV hiccup.
#
# It therefore takes its WORKSPACE tree from the CURRENT WORKING DIRECTORY —
# the CI job's `working-directory` — rather than assuming a repo layout: `.` is
# the root project here and in a plugin repo, `services/api` in a sibling. Keep
# it layout-agnostic, or the copies stop being interchangeable and
# `shared-sync.sh --check` starts reporting drift that is really divergence.
#
# ## Pre-existing vs introduced (#1673)
#
# The checks above (network flake vs real finding) say nothing about WHEN the
# vulnerable version got there. PYSEC-2026-3721 was published against pip
# 26.1.2 on 2026-08-21 and turned this lane red on PRs #1669/#1670 — neither
# of which touched uv.lock or any Python dependency; dev's own lockfile had
# been green on that exact pip version the same morning, before the advisory
# existed. The timestamp this file already prints proves the *scan* was
# fresh; it says nothing about whether the *finding* belongs to the diff
# under test, so a pre-existing advisory on dev and a real regression read
# as an identical red — a reader cannot tell which one to fix without
# re-deriving the same by-hand diagnosis #1673 was filed to save.
#
# The fix compares the flagged package's version against the SAME tree's
# lockfile on the PR's base branch, not against the diff: a PR can leave
# uv.lock untouched while another package's line moves it, or the base
# branch itself may already have upgraded — checking "did the diff touch
# uv.lock" would get both wrong. Comparing per-package versions is also what
# tells a PR that upgrades a DIFFERENT package into a vulnerable version
# apart from one that never touches the flagged package at all.
#
# The installed workspace environment also holds the product-domain layer
# `sync-domain-deps.sh` adds from `domains/<name>/requirements.txt`, so a
# package absent from the base lockfile is compared against those files on the
# base commit too (#2596).
#
# `GITHUB_BASE_REF` is the base branch name and is set ONLY for a
# `pull_request`/`pull_request_target` event. A `push` (including the push to
# `dev` that follows a merge) and a `merge_group` run have no base branch, but
# their event payload names the commit they moved from — `.before` and
# `.merge_group.base_sha` — so findings are compared against that (#2593).
# Without it, an advisory published overnight turned every push to `dev` red
# on findings no commit had introduced (tabsii-platform#1739). Every other
# event (`schedule`, `workflow_dispatch`, a local run) has no change to
# attribute a finding to, so every finding blocks — the scheduled base-branch
# scan relies on exactly that. The messages then say that no base-branch
# comparison applies to the event, rather than naming a diff that does not
# exist (#2588).
#
# `origin/$GITHUB_BASE_REF` must already be a resolvable local ref for the
# comparison to run at all — the `python` job's checkout uses
# `fetch-depth: 0` precisely so it is (see that job's own comment). If it is
# NOT resolvable (a shallow checkout, or a distributed copy of this script
# running somewhere that checkout is missing), comparison fails CLOSED: every
# finding blocks, same as before this fix, rather than silently waving a real
# regression through because the check could not be performed. The same holds
# for a push whose previous commit does not resolve (a new branch, a force
# push, a shallow checkout).
#
# POSIX sh (the CI step runs `sh scripts/...`, i.e. dash) — no `pipefail`.
set -u

# jq is the parser this whole distinction rests on. Without it EVERY response
# reads as unparseable, so the script reports INCONCLUSIVE on every invocation
# and the gate goes green while scanning nothing — the exact fail-open shape it
# exists to prevent, and precisely what the dash `echo` defect did until #717. A
# missing jq is a deterministic environment defect, not a transient network
# hiccup, so it fails loudly instead of degrading into a permanent pass.
if ! command -v jq >/dev/null 2>&1; then
  echo "::error::jq is not installed on this runner. The dependency audit cannot tell a clean run from an unparseable one without it, and would report INCONCLUSIVE forever — a gate that is green because it never ran. Install jq."
  exit 1
fi

attempts=3
inconclusive=0
failed=0
preexisting_total=0

# Extract the version pinned for package `$1` from a uv.lock's content, read
# on stdin. uv.lock's TOML shape is a flat list of `[[package]]` tables, each
# starting with a `name = "..."` line immediately followed by a
# `version = "..."` line (verified against this repo's own uv.lock) — so a
# small awk state machine is enough without pulling in a real TOML parser.
# Prints nothing (empty string) if the package is not in the lockfile at all.
_lockfile_version_for() {
  pkg="$1"
  awk -v pkg="$pkg" '
    /^\[\[package\]\]/ { name = "" }
    /^name = "/ {
      line = $0
      sub(/^name = "/, "", line)
      sub(/".*$/, "", line)
      name = line
      next
    }
    /^version = "/ {
      if (name == pkg) {
        line = $0
        sub(/^version = "/, "", line)
        sub(/".*$/, "", line)
        print line
        exit
      }
    }
  '
}

# Succeeds if a product-domain requirements file on the base commit pins
# package `$1` at version `$2`. `sync-domain-deps.sh` installs those files into
# the workspace environment on top of uv.lock, so a package only a domain needs
# is in no lockfile and read as new on every run (#2596). The files are the ones
# `domain_requirements.py` lists. Names compare as PEP 503 and versions as PEP
# 440 (`2.0` equals `2.0.0`), because these files are written by hand or by another tool, unlike
# uv.lock. A transitive dependency a file leaves unpinned has no base version
# to compare, so it still blocks.
DOMAINS_PATH="services/api/src/api/domains"
_pinned_by_base_domain() {
  pins_file="$(mktemp)"
  git -C "$REPO_ROOT" ls-tree -r --name-only "$BASE_REMOTE_REF" -- "$DOMAINS_PATH" 2>/dev/null \
    | grep -E "^${DOMAINS_PATH}/[^_/][^/]*/requirements\.txt\$" \
    | while IFS= read -r pins_path; do
        git -C "$REPO_ROOT" show "${BASE_REMOTE_REF}:${pins_path}" 2>/dev/null
        echo
      done > "$pins_file"
  awk -v name="$1" -v version="$2" '
    function dist(n) { n = tolower(n); gsub(/[-_.]+/, "-", n); return n }
    function num(n) { sub(/^0+/, "", n); return n == "" ? "0" : n }
    # One spelling per PEP 440 version, as `_version_key` in
    # domain_requirements.py does; the skeletons do not ship that module.
    function canon(v,    key, loc, part, count, i, word, n) {
      v = tolower(v)
      sub(/^v/, "", v)
      if (i = index(v, "+")) {
        count = split(substr(v, i + 1), part, /[-_.]/)
        for (n = 1; n <= count; n++)
          loc = loc (n > 1 ? "." : "+") (part[n] ~ /^[0-9]+$/ ? num(part[n]) : part[n])
        v = substr(v, 1, i - 1)
      }
      if (match(v, /^[0-9]+!/)) {
        n = num(substr(v, 1, RLENGTH - 1))
        if (n != "0") key = n "!"
        v = substr(v, RLENGTH + 1)
      }
      if (!match(v, /^[0-9]+(\.[0-9]+)*/)) return key v loc
      count = split(substr(v, 1, RLENGTH), part, ".")
      v = substr(v, RLENGTH + 1)
      while (count > 1 && num(part[count]) == "0") count--
      for (i = 1; i <= count; i++) key = key (i > 1 ? "." : "") num(part[i])
      while (v != "") {
        if (match(v, /^-[0-9]+/)) {
          word = "post"
          n = substr(v, 2, RLENGTH - 1)
          v = substr(v, RLENGTH + 1)
        } else {
          sub(/^[-_.]/, "", v)
          if (!match(v, /^[a-z]+/)) break
          word = substr(v, 1, RLENGTH)
          v = substr(v, RLENGTH + 1)
          n = ""
          if (match(v, /^[-_.]?[0-9]+/)) {
            n = substr(v, 1, RLENGTH)
            sub(/^[-_.]/, "", n)
            v = substr(v, RLENGTH + 1)
          }
          if (word == "alpha") word = "a"
          else if (word == "beta") word = "b"
          else if (word == "c" || word == "pre" || word == "preview") word = "rc"
          else if (word == "rev" || word == "r") word = "post"
        }
        key = key "." word num(n)
      }
      return key v loc
    }
    {
      sub(/#.*/, "")
      sub(/;.*/, "")
      gsub(/[ \t\r]/, "")
      if (split($0, pin, "==") != 2) next
      sub(/\[.*\]/, "", pin[1])
      if (dist(pin[1]) == dist(name) && canon(pin[2]) == canon(version)) found = 1
    }
    END { exit !found }
  ' "$pins_file"
  pins_rc=$?
  rm -f "$pins_file"
  return "$pins_rc"
}

# Classify one (package, version) finding as "introduced" (blocks),
# "pre-existing" or "pre-existing-domain" (neither does) by comparing against
# the SAME tree's uv.lock on the base commit (the PR's base branch, or what a
# push started from). `$1` name, `$2` the version pip-audit flagged, `$3` the
# tree's uv.lock path relative to the repo root, `$4` the pip-audit selection
# flags — empty for the installed workspace environment, the only place domain
# requirements apply. Always prints "introduced" — the old, safe behaviour —
# when a comparison cannot be made at all: no base for this event, or the base
# does not resolve locally.
_classify_finding() {
  finding_name="$1"
  finding_version="$2"
  finding_lockfile_relpath="$3"
  finding_selection="$4"

  if [ "$COMPARE_MODE" -ne 1 ]; then
    printf 'introduced'
    return
  fi

  base_lock_content="$(git show "${BASE_REMOTE_REF}:${finding_lockfile_relpath}" 2>/dev/null)"
  if [ -z "$base_lock_content" ]; then
    # Tree (or this path within it) did not exist on the base branch at all
    # — cannot be anything other than new, by this diff.
    printf 'introduced'
    return
  fi

  # Read from a regular file, not a pipe: `_lockfile_version_for`'s awk `exit`s
  # on its first match and closes its stdin, so a pipe with `printf` still
  # writing into it gets SIGPIPE and dash reports a stray "printf: I/O error"
  # into the log (#2120 -- the same mechanism #1995 removed from the dump path).
  base_lock_file="$(mktemp)"
  printf '%s\n' "$base_lock_content" > "$base_lock_file"
  base_version="$(_lockfile_version_for "$finding_name" < "$base_lock_file")"
  rm -f "$base_lock_file"
  if [ -n "$base_version" ] && [ "$base_version" = "$finding_version" ]; then
    printf 'pre-existing'
  elif [ -z "$base_version" ] && [ -z "$finding_selection" ] \
    && _pinned_by_base_domain "$finding_name" "$finding_version"; then
    printf 'pre-existing-domain'
  else
    printf 'introduced'
  fi
}

# Audit one dependency set. Returns 0 if clean or inconclusive, 1 on a real
# finding that the change under test introduced or upgraded to. `$1` is a
# human label,
# `$2` the extra pip-audit flags that select what to audit — empty for this
# workspace's installed environment, or `-r <file>` for a requirements file
# exported from a skeleton lockfile. `$3` is this tree's uv.lock path
# relative to the repo root, used to look up the SAME package's version on
# the base branch (#1673) — never empty, every caller passes one.
audit_deps() {
  label="$1"
  extra="$2"
  lockfile_relpath="$3"

  last_rc=""
  last_err=""
  for attempt in $(seq 1 "$attempts"); do
    # stderr and the exit status are kept, not discarded: with them thrown away
    # (`2>/dev/null`), a pip-audit that segfaulted on CPython 3.15 before
    # printing a byte read exactly like a registry that returned junk
    # ("no parseable JSON output"), and the fix went looking at the network
    # (biffo-plugin-marketing#218, 2026-10-10). Only the first lines of stderr
    # are reported, and only when the JSON is unusable.
    err_file="$(mktemp)"
    # shellcheck disable=SC2086
    out="$(uv run pip-audit -f json $extra 2>"$err_file")"
    rc=$?
    err_head="$(head -n 5 "$err_file" | tr '\n' ' ' | cut -c1-400)"
    rm -f "$err_file"
    # Stamped when the advisory source answered, not when the run started —
    # pip-audit queries PyPI/OSV live, so its verdict is time-dependent in the
    # same way pnpm audit's is (#1269). Without the stamp a pass cannot be
    # distinguished from a pass taken before an advisory was published.
    seen_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    # printf, never echo: the CI step runs `sh scripts/...` i.e. dash, whose
    # `echo` interprets backslash escapes. Advisory payloads contain them, so
    # `echo "$out" | jq` mangles the JSON and jq rejects it — the run then reads
    # as "the registry returned junk" and reports INCONCLUSIVE. That is this
    # gate failing open inside the very fix that exists to stop it failing open
    # (#591): green, every time, while scanning nothing. #644 found the JS gate
    # had been doing exactly that on every run.
    if printf '%s' "$out" | jq -e '.dependencies' >/dev/null 2>&1; then
      vuln_count="$(printf '%s' "$out" | jq '[.dependencies[].vulns[]?] | length')"
      pkg_count="$(printf '%s' "$out" | jq '.dependencies | length')"
      # A count jq could not produce is empty, which fails the `-gt 0` test
      # below and would report the tree clean (#2591).
      case "${vuln_count:-x}" in
        *[!0-9]*)
          echo "::error::${label}: could not read the vulnerability count from the audit output, so this is INCONCLUSIVE and BLOCKS (#2591); advisory source answered ${seen_at}."
          inconclusive=$((inconclusive + 1))
          return 0
          ;;
      esac
      if [ "$vuln_count" -gt 0 ]; then
        introduced_count=0
        preexisting_count=0
        findings_file="$(mktemp)"
        printf '%s' "$out" | jq -r '.dependencies[] | select(.vulns | length > 0) | "\(.name)\t\(.version)"' > "$findings_file"
        # POSIX `while read` from a file (not a pipe) so counters set inside
        # the loop survive it — a pipeline would run the loop in a subshell
        # and lose every update the instant it exits.
        while IFS="$(printf '\t')" read -r finding_pkg finding_ver; do
          [ -z "$finding_pkg" ] && continue
          verdict="$(_classify_finding "$finding_pkg" "$finding_ver" "$lockfile_relpath" "$extra")"
          if [ "$verdict" = "pre-existing" ] || [ "$verdict" = "pre-existing-domain" ]; then
            preexisting_count=$((preexisting_count + 1))
            pinned_in="lockfile"
            [ "$verdict" = "pre-existing-domain" ] && pinned_in="product-domain requirements"
            echo "::warning::${label}: ${finding_pkg}@${finding_ver} has an advisory but is unchanged from ${BASE_REMOTE_REF}'s ${pinned_in} — pre-existing, not introduced by ${CHANGE_LABEL} (#1673)."
          elif [ -z "$CHANGE_LABEL" ]; then
            introduced_count=$((introduced_count + 1))
            echo "::error::${label}: ${finding_pkg}@${finding_ver} has an advisory — no base-branch comparison applies to this event, so it blocks."
          else
            introduced_count=$((introduced_count + 1))
            echo "::error::${label}: ${finding_pkg}@${finding_ver} — new to this tree or upgraded to this version by ${CHANGE_LABEL} (or a base-branch comparison was not possible)."
          fi
        done < "$findings_file"
        rm -f "$findings_file"

        # Written to a regular file first, then truncated with `head -c` from
        # that file rather than from a live pipe -- the same reason
        # `findings_file` above does it. `head -c 4000` piped directly onto
        # `jq`'s output closes its read end the instant it has enough bytes;
        # if the filtered JSON exceeds 4000 bytes, jq (and on a big enough
        # payload, the upstream `printf` still writing into jq's now-closed
        # stdin) can get SIGPIPE and dash's builtin `printf` reports that as a
        # stray "printf: I/O error" line into an otherwise-clean, passing log
        # (#1995). Reading a finished, regular file has no concurrent writer
        # to break, so there is no pipe left for `head` to close early on.
        dump_file="$(mktemp)"
        printf '%s' "$out" | jq '[.dependencies[] | select(.vulns | length > 0)]' 2>/dev/null > "$dump_file"
        head -c 4000 "$dump_file"
        rm -f "$dump_file"

        # Every vulnerable package counted must have been classified above.
        # One that was not is neither introduced nor pre-existing, and must not
        # fall through to a pass (#2591).
        vuln_pkg_count="$(printf '%s' "$out" | jq '[.dependencies[] | select(.vulns | length > 0)] | length')"
        unclassified_count=$((vuln_pkg_count - introduced_count - preexisting_count))
        if [ "$unclassified_count" -gt 0 ]; then
          echo "::error::${label}: ${unclassified_count} vulnerable package(s) counted but not itemised, so they cannot be classified — blocking (#2591)."
          return 1
        fi

        if [ "$introduced_count" -gt 0 ]; then
          if [ -z "$CHANGE_LABEL" ]; then
            echo "::error::${label}: ${introduced_count} vulnerability(ies) found; no base-branch comparison applies to this event, so every finding blocks."
          else
            echo "::error::${label}: ${introduced_count} vulnerability(ies) introduced or upgraded by ${CHANGE_LABEL} (${preexisting_count} more pre-existing, not counted against it)."
          fi
          return 1
        fi

        preexisting_total=$((preexisting_total + preexisting_count))
        echo "${label}: ${preexisting_count} vulnerability(ies) found, all pre-existing on ${BASE_REMOTE_REF} and unrelated to ${CHANGE_LABEL} — not blocking (#1673)."
        return 0
      fi
      # State the population and the moment, so the green is falsifiable: a
      # pass over 0 packages and a pass over 92 look identical otherwise, and
      # the first is the failure this whole file exists to prevent.
      echo "${label}: 0 vulnerabilities across ${pkg_count} package(s); advisory source answered ${seen_at}."
      return 0
    fi

    last_rc=$rc
    last_err=$err_head
    echo "${label}: attempt ${attempt}/${attempts} produced no parseable JSON output (pip-audit exited ${rc}${err_head:+; stderr: ${err_head}})."
    [ "$attempt" -lt "$attempts" ] && sleep "$((attempt * 3))"
  done

  # An exit status above 128 is a signal: the tool crashed (139 is SIGSEGV),
  # which is a broken interpreter or package, not a network fault -- say so,
  # so nobody re-runs it hoping the registry recovers.
  if [ -n "$last_rc" ] && [ "$last_rc" -gt 128 ]; then
    echo "::error::${label}: pip-audit was killed by signal $((last_rc - 128)) (exit ${last_rc}) on every attempt -- it crashed before printing anything. Check which Python uv resolved (an unpinned setup-uv picked CPython 3.15 on 2026-10-10, where pip-audit segfaults); a .python-version or UV_PYTHON pins it.${last_err:+ stderr: ${last_err}}"
  fi
  echo "::error::${label}: could not produce parseable output after ${attempts} attempts (pip-audit last exited ${last_rc:-unknown}${last_err:+; stderr: ${last_err}}). Advisory scanning was NOT performed for this tree, so this is INCONCLUSIVE and BLOCKS — a gate that cannot see its input must not report clean (#1269, #591). If this is a missing tool rather than a network fault, the fix is to declare it: biffo-plugin-ideation rode this path on every run, permanently green while scanning nothing."
  inconclusive=$((inconclusive + 1))
  return 0
}

# ## Discover the trees (#1270)
#
# Walk from the git root — not the CWD this script happens to run from — so a
# vendored tree anywhere in the repo is found regardless of where the CI job's
# `working-directory` points. Excludes `node_modules`, `.git`, `.worktrees`
# (other agents' in-progress checkouts) and `.venv` (an installed environment,
# not a lockfile source).
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null)
if [ -z "$REPO_ROOT" ]; then
  echo "::error::py-dependency-audit: not inside a git repository ('git rev-parse --show-toplevel' failed). Discovery cannot walk a tree it cannot find." >&2
  exit 2
fi

WORKSPACE_ABS=$(pwd -P)

# Decide once, for the whole run, whether a base comparison is even possible
# (#1673, #2593 — see the docstring above `set -u`). Where it is not,
# COMPARE_MODE stays 0 and every finding blocks.
BASE_REMOTE_REF=""
COMPARE_MODE=0
# What a finding is attributed to in the messages. Empty means there is nothing
# to attribute it to, so every finding blocks.
CHANGE_LABEL=""
if [ -n "${GITHUB_BASE_REF:-}" ]; then
  CHANGE_LABEL="this diff"
  candidate="origin/${GITHUB_BASE_REF}"
  if git rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null 2>&1; then
    BASE_REMOTE_REF="$candidate"
    COMPARE_MODE=1
  else
    echo "::warning::py-dependency-audit: base branch is '${GITHUB_BASE_REF}' but '${candidate}' does not resolve locally (shallow checkout?) — cannot tell a pre-existing finding from one this diff introduced, so every finding will block, same as before #1673."
  fi
else
  # No PR, but a push or a merge-queue entry still names the commit it moved
  # the branch from, in the event payload (#2593). NOT `origin/<branch>`: on a
  # push that is already HEAD, and every finding would read as pre-existing.
  event_base_field=""
  case "${GITHUB_EVENT_NAME:-}" in
    push) event_base_field='.before' event_change="this push" ;;
    merge_group) event_base_field='.merge_group.base_sha' event_change="this merge group" ;;
  esac
  if [ -n "$event_base_field" ]; then
    event_base="$(jq -r "${event_base_field} // empty" "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null)"
    if [ -n "$event_base" ] && git rev-parse --verify --quiet "${event_base}^{commit}" >/dev/null 2>&1; then
      BASE_REMOTE_REF="$event_base"
      COMPARE_MODE=1
      CHANGE_LABEL="$event_change"
      echo "py-dependency-audit: comparing against ${event_base}, the commit ${event_change} started from."
    else
      echo "::warning::py-dependency-audit: ${GITHUB_EVENT_NAME} event, but its previous commit ('${event_base:-not in the event payload}') does not resolve locally (new branch, force push or shallow checkout?) — nothing to compare against, so every finding will block."
    fi
  fi
fi

# shellcheck disable=SC2016
ALL_LOCKS=$(find "$REPO_ROOT" \
  \( -name node_modules -o -name .git -o -name .worktrees -o -name .venv \) -prune -o \
  -type f -name uv.lock -print 2>/dev/null | sort)

# Fail CLOSED, not open, on an empty discovery (#1270). Zero trees — including
# no uv.lock at the workspace root itself — means discovery is broken, not
# that the repo has nothing to audit. Same posture as `verify.sh`'s `ci_has()`
# (#1218) and `ci-wiring-audit.sh`'s empty-map check: "This audit checked
# nothing. That is a configuration error, not a pass." Exit 2, the estate's
# "cannot tell" code, distinct from "found a vulnerability" (1) and "clean"
# (0) — CI treats any non-zero as a failed step either way.
if [ -z "$ALL_LOCKS" ]; then
  printf '::error::py-dependency-audit: discovered ZERO uv.lock trees under %s.\n' "$REPO_ROOT" >&2
  printf 'This audit checked nothing. That is a configuration error, not a pass — see #1270.\n' >&2
  exit 2
fi

# Print what was scanned BEFORE auditing, so the list survives even if a later
# tree crashes the run — a bare green must be a falsifiable claim, not
# something a reader has to infer or re-enumerate by hand.
tree_count=$(printf '%s\n' "$ALL_LOCKS" | wc -l | tr -d ' ')
printf 'py-dependency-audit: discovered %s uv.lock tree(s):\n' "$tree_count"
for lock in $ALL_LOCKS; do
  dir=$(dirname "$lock")
  dir_abs=$(cd "$dir" 2>/dev/null && pwd -P)
  case "$dir_abs" in
    "$REPO_ROOT") rel=. ;;
    "$REPO_ROOT"/*) rel=${dir_abs#"$REPO_ROOT"/} ;;
    *) rel="$dir_abs" ;;
  esac
  if [ "$dir_abs" = "$WORKSPACE_ABS" ]; then
    printf '  - %s (workspace)\n' "$rel"
  else
    printf '  - %s\n' "$rel"
  fi
done

# ## Export the lockfile that is classified (#2120)
#
# `_classify_finding` compares a flagged version against `<tree>/uv.lock` on
# the base branch, so the export MUST read `<tree>/uv.lock` too. It did not for
# a tree that is a uv WORKSPACE MEMBER: `uv export` run inside a member walks
# up to the workspace root and exports the ROOT's `uv.lock`. The audit then
# scanned one lockfile and classified against another -- a pre-existing root
# advisory read as "introduced by this diff" for every member tree, and the
# member's own lock was never audited at all (biffo-platform PR 197).
#
# The cause is removed rather than detected: the tree's `pyproject.toml` and
# `uv.lock` are staged ALONE in a scratch directory outside the repository, so
# there is no workspace above them for uv to find. The bytes exported are then
# the bytes at the path the classifier reads, by construction -- no membership
# detection, no second lookup that could disagree. `--frozen` reads the lock
# without re-resolving, so `[tool.uv.sources]` entries (path, workspace) need
# not resolve from the scratch directory; verified against uv 0.11.
#
# `$1` is the tree directory, the remaining arguments are `uv export` flags.
# Returns non-zero -- never a partial success -- if the tree has no
# pyproject.toml/uv.lock to stage or the scratch directory cannot be made or
# sits inside the repository (a TMPDIR under the repo would put the workspace
# back above the copy and silently restore the defect).
_export_own_lock() {
  eo_dir="$1"
  shift
  eo_scratch="$(mktemp -d)" || return 1
  case "$(cd "$eo_scratch" && pwd -P)/" in
    "${REPO_ROOT}"/*)
      rm -rf "$eo_scratch"
      return 1
      ;;
  esac
  if ! cp "$eo_dir/pyproject.toml" "$eo_dir/uv.lock" "$eo_scratch/" 2>/dev/null; then
    rm -rf "$eo_scratch"
    return 1
  fi
  (cd "$eo_scratch" && uv export --frozen "$@")
  eo_rc=$?
  rm -rf "$eo_scratch"
  return "$eo_rc"
}

# Audit each discovered tree. The workspace's own lockfile is audited via the
# INSTALLED environment `uv sync` already produced (unchanged from before —
# `uv run pip-audit` with no `-r`). Every other discovered lockfile is not an
# installed environment, so it is exported with `--frozen` (a read of the
# committed lock, no re-resolution) and audited with `-r`, from the workspace,
# which is where pip-audit is actually installed.
for lock in $ALL_LOCKS; do
  dir=$(dirname "$lock")
  dir_abs=$(cd "$dir" 2>/dev/null && pwd -P)
  case "$dir_abs" in
    "$REPO_ROOT") rel=. ;;
    "$REPO_ROOT"/*) rel=${dir_abs#"$REPO_ROOT"/} ;;
    *) rel="$dir_abs" ;;
  esac
  # `find` was rooted at $REPO_ROOT, so $lock is always an absolute path
  # under it — this strip is unconditional, unlike $rel's dir_abs case
  # above (which also has to tolerate a symlink resolving outside the root).
  lock_rel=${lock#"$REPO_ROOT"/}

  if [ "$dir_abs" = "$WORKSPACE_ABS" ]; then
    audit_deps "pip-audit (workspace: ${rel})" "" "$lock_rel" || failed=1
    continue
  fi

  reqs="$(mktemp)"

  # `--no-emit-project` drops the tree's own package (nothing published to
  # audit); `--no-dev` keeps the audit to what actually ships.
  #
  # `--no-emit-local` drops LOCAL PATH dependencies, and without it this gate
  # cannot scan a plugin tree at all (#1340). `biffo-plugin-sdk` is pulled in
  # as `-e ./packages/python-sdk`; pip-audit tries to resolve it on PyPI, fails
  # with "Dependency not found on PyPI and could not be audited", and produces
  # no parseable output -- so the whole tree came back INCONCLUSIVE and blocked.
  # Every vendored Python plugin tree in every instance has that dependency, so
  # this was not a niche shape: it blocked all of them.
  #
  # Skipping it costs nothing real. A local path dependency is first-party
  # source, audited in its own repo, and never a published artefact an advisory
  # could name. Its TRANSITIVE dependencies are still exported and still
  # audited -- verified on `services/ideation`, where the export keeps 25
  # packages including three carried `via biffo-plugin-sdk`. So the answer this
  # gate gives is unchanged for every package an advisory can actually be about.
  if _export_own_lock "$dir" --no-dev --no-emit-project --no-emit-local >"$reqs" 2>/dev/null && [ -s "$reqs" ]; then
    # Report what was skipped rather than skipping it quietly: "audited
    # everything except the bits we could not" must never read the same as
    # "audited everything", which is the failure this whole file exists to
    # fight. Counted from the same lockfile, so the number is the tree's, not
    # a guess.
    local_deps=$(_export_own_lock "$dir" --no-dev --no-emit-project 2>/dev/null \
      | grep -cE '^-e |@ file://' || true )
    if [ "${local_deps:-0}" -gt 0 ]; then
      echo "  (${rel}: ${local_deps} local path dependenc$([ "$local_deps" -eq 1 ] && echo y || echo ies) excluded -- first-party, audited in their own repo; their transitive dependencies are still scanned)"
    fi
    audit_deps "pip-audit (${rel})" "-r $reqs" "$lock_rel" || failed=1
  else
    # An export failure is "couldn't run", not "clean" — same discipline as a
    # transient pip-audit error, and it must never read as a pass.
    echo "::error::pip-audit (${rel}): could not export requirements from ${lock}. Advisory scanning was NOT performed for this tree, so this is INCONCLUSIVE and BLOCKS (#1269, #719)."
    inconclusive=$((inconclusive + 1))
  fi

  rm -f "$reqs"
done

if [ "$failed" -ne 0 ]; then
  exit 1
fi

if [ "$inconclusive" -ne 0 ]; then
  # Exit 2, not 1: "could not determine" is a different fact from "found a real
  # advisory". Conflating them sends whoever reads the red hunting a
  # vulnerability that may not exist. Same three-valued contract as
  # scripts/claim.sh (0 free / 1 taken / 2 cannot tell).
  echo "::error::${inconclusive} tree(s) could not be audited; see the errors above. Failing closed."
  exit 2
fi

if [ "$preexisting_total" -gt 0 ]; then
  echo "py-dependency-audit: audited ${tree_count} tree(s), 0 blocking findings (${preexisting_total} pre-existing on ${BASE_REMOTE_REF}, unrelated to ${CHANGE_LABEL} — see #1673)."
else
  echo "py-dependency-audit: audited ${tree_count} tree(s), 0 blocking findings."
fi
exit 0
