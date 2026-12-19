# Apiary — Project Status

Phoenix LiveView + SQLite multi-agent research observatory running via Bandit at <http://localhost:4000>.

## Current Capabilities

- **4-Stage Workflow**: Planning (`Orion`) → Parallel Research & Execution → Evidence Verification (`Vera`) → Final Markdown Synthesis (`report.md`).
- **Observability UI (`ApiaryWeb.SwarmLive`)**:
  - Single-page LiveView switching cleanly between prompt launcher and live observatory via `push_patch`.
  - Searchable, paginated run history with safe deletion of finished runs and archived reports (`report-v1.md`, etc.).
  - Constellation view showing agents, roles, searches used, and directed communication arcs.
  - Executive Pulse summary, task spans, paged filterable signal tape (`phx-update="stream"`), and on-demand `<dialog>` modal inspection.
- **Fault Tolerance & Convergence**:
  - `Apiary.Swarm.RunMonitor` watches coordinators and marks abandoned runs failed on unexpected exit.
  - Cycle & self-dependency validation in `Plan.parse/2`; instant deadlock detection in `Scheduler` / `Conductor`.
  - Event-driven monitoring (`Apiary.Swarm.Monitor`) separates substantive progress from raw chatter and wakes `Orion` on duplicate searches, repeated retries, stalled tasks, or prolonged lack of progress under cooldown and per-run caps.
  - Verifier remediation capped at 2 rounds with bounded handling for omitted verdicts and configurable backoff. `Verification.outcome/1` distinguishes `:verified`, `:accepted_with_caveats`, and `:unverified`, and per-task turn caps prevent endless empty turns.
  - Taint derivation across search/board inputs, fenced prompt segments, and role-enforced board message kinds.
- **Reports, API & MCP**:
  - Revision archiving (`report-v1.md`, etc.), `report_retained` handling on failed rework, synthesis `finish_reason` checks with concise retry and labeled assembled fallback, and source listings.
  - JSON REST API (`/api/*`), real-time SSE (`/api/runs/:id/events`), and Streamable HTTP MCP (`/mcp`) with optional bearer-token protection via `APIARY_API_TOKEN`.
- **Limits & Search**:
  - Soft limits default to unlimited (`:infinity`) and can be constrained via `APIARY_MAX_*` environment variables.
  - `APIARY_SEARCH=off` gracefully switches prompts and scripted demo mode to search-free operation.

## Known Operational Notes

- Single-node SQLite deployment. `APIARY_API_TOKEN` protects `/api/*` and `/mcp` only, not the browser UI or artifact downloads; run behind an authenticating HTTPS reverse proxy or on localhost.
- Live LLM runs depend on upstream provider latency and reasoning token budgets (`APIARY_MODEL`, `APIARY_REASONING_EFFORT`). The default `deepseek-flash` alias is used for coordinator, workers, and verifier unless overridden.
- Finished runs automatically clean up their supervision tree after `:run_reap_ms` (default 300s for completed runs, immediate for failed/stopped/capped runs) and resume cleanly on human follow-up messages when the board is still open.

## Verification

Run `mix gate` to execute formatting checks, strict compilation (`--warnings-as-errors`), all ExUnit suites (`MIX_ENV=test`), Node-free asset build checks, layer boundaries, and secret scans.
