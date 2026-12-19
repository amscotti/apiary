#!/usr/bin/env bash
# The web layer talks to contexts, never to Repo directly; only the LLM and Search
# modules perform outbound HTTP.
set -euo pipefail
cd "$(dirname "$0")/.."

status=0

if grep -RIn 'Apiary\.Repo' lib/apiary_web 2>/dev/null | grep -v 'live/swarm_live.ex.*alias' | grep -v 'use ApiaryWeb, :controller'; then
  echo "web layer reaches into Repo" >&2
  status=1
fi

if grep -RIn 'Req\.' lib/apiary --exclude-dir=llm --exclude-dir=search 2>/dev/null; then
  echo "outbound HTTP outside lib/apiary/{llm,search}" >&2
  status=1
fi

if grep -RIn 'get_env(:apiary, :llm' lib --exclude-dir=llm 2>/dev/null | grep -v 'lib/apiary/secrets.ex'; then
  echo "LLM config read outside lib/apiary/llm" >&2
  status=1
fi

[ "$status" -eq 0 ] && echo "layer checks passed"
exit "$status"
