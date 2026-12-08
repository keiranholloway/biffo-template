#!/usr/bin/env sh
#
# Proves .github/workflows/dependency-audit-report.yml installs the
# product-domain layer (scripts/sync-domain-deps.sh) before it audits (#2596).
# The per-PR/push audit does not block on an unchanged domain pin, so this
# scheduled scan is what reports it -- and it can only report what is installed.
# `uv sync` removes the domain layer, so the order matters too: after the last
# `uv sync`, before the first audit.
#
# Run: sh scripts/dependency-audit-report-domain-deps.test.sh

set -u

here=$(cd "$(dirname "$0")/.." && pwd)
workflow="$here/.github/workflows/dependency-audit-report.yml"

# Line number of the first ($2 = head) or last ($2 = tail) non-comment line
# matching $1.
line_of() {
  grep -nE -- "$1" "$workflow" | grep -vE '^[0-9]+:[[:space:]]*#' | "$2" -n 1 | cut -d: -f1
}

sync=$(line_of 'uv sync ' tail)
domains=$(line_of 'run: sh scripts/sync-domain-deps\.sh$' head)
audit=$(line_of 'sh scripts/py-dependency-audit\.sh' head)
extract=$(line_of 'uv run pip-audit -f json' head)

for anchor in "uv sync:$sync" "py-dependency-audit.sh:$audit" "pip-audit extraction:$extract"; do
  [ -n "${anchor##*:}" ] || {
    echo "FAIL: no '${anchor%:*}' line in $workflow -- this guard is no longer reading it" >&2
    exit 1
  }
done

[ -n "$domains" ] || {
  echo "FAIL: the scheduled scan never runs scripts/sync-domain-deps.sh, so domain packages are never audited" >&2
  exit 1
}

if [ "$domains" -le "$sync" ] || [ "$domains" -ge "$audit" ] || [ "$domains" -ge "$extract" ]; then
  echo "FAIL: sync-domain-deps.sh (line $domains) must run after uv sync (line $sync) and before the audit (line $audit) and extraction (line $extract)" >&2
  exit 1
fi

echo "PASS: the scheduled scan installs the product-domain layer before it audits"
