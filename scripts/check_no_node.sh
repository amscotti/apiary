#!/usr/bin/env bash
# Fails if the asset pipeline needs Node. The Mix-managed esbuild and Tailwind
# binaries are standalone; this is the claim, checked rather than asserted.
set -euo pipefail
cd "$(dirname "$0")/.."

CLEAN_PATH="$(dirname "$(command -v mix)"):$(dirname "$(command -v erl)"):/usr/local/bin:/usr/bin:/bin"

if PATH="$CLEAN_PATH" command -v node >/dev/null 2>&1; then
  echo "node is still on PATH; the no-build claim is not proven" >&2
  exit 1
fi

if PATH="$CLEAN_PATH" command -v npm >/dev/null 2>&1; then
  echo "npm is still on PATH" >&2
  exit 1
fi

PATH="$CLEAN_PATH" MIX_HOME="${MIX_HOME:-$HOME/.local/mix}" mix assets.build >/dev/null
echo "assets built with no node/npm on PATH"
