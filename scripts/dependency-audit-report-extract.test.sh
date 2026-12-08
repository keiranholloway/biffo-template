#!/usr/bin/env sh
#
# Proves the "Extract structured advisory findings (workspace root)" step of
# .github/workflows/dependency-audit-report.yml survives audit commands that
# FIND something. `pnpm audit` and `pip-audit` both exit non-zero then, and the
# step runs under `bash -e`, so it used to abort before filing anything.
#
# The step's own `run:` block is extracted from the workflow and executed under
# `bash -e` (as a shebang plus `set -e`, so scripts/interpreter-audit.sh has no
# unresolvable `bash <path>` call to refuse), with `pnpm` and `uv` stubbed to print valid JSON and exit 1. `gh`
# is stubbed to fail, so nothing here can reach GitHub.
#
# Run: sh scripts/dependency-audit-report-extract.test.sh

set -u

here=$(cd "$(dirname "$0")/.." && pwd)
workflow="$here/.github/workflows/dependency-audit-report.yml"

# The step skips extraction without jq, so a missing jq cannot be a pass.
command -v jq >/dev/null 2>&1 || {
  echo "FAIL: jq not on PATH -- the extraction step cannot be exercised." >&2
  exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

printf '#!/usr/bin/env bash\nset -e\n' > "$work/step.sh"
awk '
  /^      - name: Extract structured advisory findings \(workspace root\)$/ { instep = 1; next }
  instep && !inrun && /^        run: \|$/ { inrun = 1; next }
  inrun {
    if ($0 !~ /^[ \t]*$/ && $0 !~ /^          /) exit
    sub(/^          /, "")
    print
  }
' "$workflow" >> "$work/step.sh"
chmod +x "$work/step.sh"

for anchor in 'pnpm audit --json' 'pip-audit -f json' 'count='; do
  grep -q -- "$anchor" "$work/step.sh" || {
    echo "FAIL: extraction produced a script with no '$anchor' in it -- the step's shape in the workflow changed and this guard is no longer reading it" >&2
    exit 1
  }
done

cat > "$work/bin/pnpm" <<'STUB'
#!/usr/bin/env sh
[ "$*" = "audit --json" ] || { echo "pnpm stub: unexpected: $*" >&2; exit 99; }
echo '{"advisories":{"1":{"id":1,"github_advisory_id":"GHSA-test-npm0-0001","module_name":"vite","severity":"high"}}}'
exit 1
STUB
cat > "$work/bin/uv" <<'STUB'
#!/usr/bin/env sh
[ "$*" = "run pip-audit -f json" ] || { echo "uv stub: unexpected: $*" >&2; exit 99; }
echo '{"dependencies":[{"name":"certifi","version":"1.0","vulns":[{"id":"PYSEC-TEST-0001"}]}]}'
exit 1
STUB
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env sh
echo "gh stub: the extraction step must not call gh: $*" >&2
exit 97
STUB
chmod +x "$work/bin/pnpm" "$work/bin/uv" "$work/bin/gh"

: > "$work/github_output"
PATH="$work/bin:$PATH" RUNNER_TEMP="$work" GITHUB_OUTPUT="$work/github_output" \
  "$work/step.sh" > "$work/step.log" 2>&1
rc=$?

failures=0
fail() {
  echo "FAIL: $1" >&2
  failures=$((failures + 1))
}

[ "$rc" -eq 0 ] || fail "the step exited $rc when both audits found advisories"

tab=$(printf '\t')
for row in "npm${tab}GHSA-test-npm0-0001${tab}vite${tab}high" "PyPI${tab}PYSEC-TEST-0001${tab}certifi${tab}high"; do
  grep -qxF -- "$row" "$work/findings.tsv" 2>/dev/null || fail "finding missing from the TSV: $row"
done

count=$(sed -n 's/^count=//p' "$work/github_output")
[ "$count" = "2" ] || fail "expected count=2 in GITHUB_OUTPUT, got '${count}'"

if [ "$failures" -ne 0 ]; then
  echo "--- step output ---" >&2
  cat "$work/step.log" >&2
  exit 1
fi

echo "PASS: both findings reach the TSV (count=$count) when the audit commands exit 1"
