#!/usr/bin/env bash
# Fails if the asset pipeline needs Node. The Mix-managed esbuild and Tailwind
# binaries are standalone; this is the claim, checked rather than asserted.
set -euo pipefail
cd "$(dirname "$0")/.."

RAW_PATH="$(dirname "$(command -v mix)"):$(dirname "$(command -v erl)"):/usr/local/bin:/usr/bin:/bin"
TMP_ROOT=""
cleanup() {
  if [ -n "$TMP_ROOT" ]; then
    rm -rf "$TMP_ROOT"
  fi
}
trap cleanup EXIT

FILTERED_DIRS=()
IFS=':' read -r -a CANDIDATE_DIRS <<< "$RAW_PATH"
for dir in "${CANDIDATE_DIRS[@]}"; do
  [ -d "$dir" ] || continue
  if [ -e "$dir/node" ] || [ -e "$dir/npm" ] || [ -e "$dir/npx" ] || [ -e "$dir/corepack" ]; then
    if [ -z "$TMP_ROOT" ]; then
      TMP_ROOT="$(mktemp -d)"
    fi
    safe_dir="$(mktemp -d "$TMP_ROOT/bin.XXXXXX")"
    for entry in "$dir"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name="$(basename "$entry")"
      case "$name" in
        node|npm|npx|corepack) continue ;;
        *) ln -s "$entry" "$safe_dir/$name" ;;
      esac
    done
    FILTERED_DIRS+=("$safe_dir")
  else
    FILTERED_DIRS+=("$dir")
  fi
done

CLEAN_PATH="$(IFS=':'; echo "${FILTERED_DIRS[*]}")"

if PATH="$CLEAN_PATH" command -v node >/dev/null 2>&1; then
  echo "node is still on PATH; the no-build claim is not proven" >&2
  exit 1
fi

if PATH="$CLEAN_PATH" command -v npm >/dev/null 2>&1; then
  echo "npm is still on PATH" >&2
  exit 1
fi

PATH="$CLEAN_PATH" mix assets.build >/dev/null
echo "assets built with no node/npm on PATH"
