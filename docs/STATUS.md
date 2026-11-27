# Apiary — Project Status

Phoenix LiveView + SQLite multi-agent research observatory running via Bandit at <http://localhost:4000>.

## Current Capabilities

- **4-Stage Workflow**: Planning (`Orion`) → Parallel Research & Execution → Evidence Verification (`Vera`) → Final Markdown Synthesis (`report.md`).
- **Observability UI (`ApiaryWeb.SwarmLive`)**:
  - Single-page LiveView switching cleanly between prompt launcher and live observatory via `push_patch`.
  - Constellation view showing agents, roles, searches used, and directed communication arcs.
  - Executive Pulse summary, task spans, clickable compact signal tape (`phx-update="stream"`), and on-demand `<dialog>` modal inspection.
- **Fault Tolerance & Convergence**:
  - `Apiary.Swarm.RunMonitor` watches coordinators and marks abandoned runs failed on unexpected exit.
  - Cycle & self-dependency validation in `Plan.parse/2`; instant deadlock detection in `Conductor`.
  - Verifier remediation capped at 2 rounds (advancing with caveats when a deliverable exists), bounded handling for omitted verdicts with configurable backoff, and per-task turn caps preventing endless empty turns.
  - Taint derivation across search/board inputs, fenced prompt segments, and role-enforced board message kinds.
- **Limits & Search**:
  - Soft limits default to unlimited (`:infinity`) and can be constrained via `APIARY_MAX_*` environment variables.
  - `APIARY_SEARCH=off` gracefully switches prompts and scripted demo mode to search-free operation.

## Known Operational Notes

- Single-node SQLite deployment with no built-in authentication; run behind a reverse proxy or on localhost only.
- Live LLM runs depend on upstream provider latency and reasoning token budgets (`APIARY_MODEL`, `APIARY_REASONING_EFFORT`).
- Finished runs automatically clean up their supervision tree after `:run_reap_ms` (default 300s for completed runs, immediate for failed/stopped/capped runs) and resume cleanly on human follow-up messages when the board is still open.

## Verification

Run `mix gate` to execute formatting checks, strict compilation (`--warnings-as-errors`), all ExUnit suites (`MIX_ENV=test`), Node-free asset build checks, layer boundaries, and secret scans.
