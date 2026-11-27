#!/usr/bin/env bash
# No secret-shaped strings in source, tests, config or docs.
set -euo pipefail
cd "$(dirname "$0")/.."

if grep -RInE 'sk-[A-Za-z0-9_-]{20,}' lib config test priv docs scripts assets README.md AGENTS.md 2>/dev/null; then
  echo "secret-shaped string found in the repo" >&2
  exit 1
fi

echo "no secret-shaped strings in the repo"
