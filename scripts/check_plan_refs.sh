#!/usr/bin/env bash
# Code must not cite plan phases, ADR numbers or task ids. The plan is disposable;
# the code is not.
set -euo pipefail
cd "$(dirname "$0")/.."

if grep -RInE '(Phase [0-9]|ADR-[0-9]|\bT[0-9]+:)' lib test priv 2>/dev/null | grep -Ev '^priv/(artifacts/|static/assets/|repo/migrations/.*2026)'; then
  echo "plan reference found in code" >&2
  exit 1
fi

echo "no plan references in code"
