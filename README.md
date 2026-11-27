# Apiary

A multi-agent swarm observatory: give the swarm one prompt, a coordinator decomposes it into specialized tasks, agents run web research and coordinate on an append-only board, a verifier checks every task against done criteria, and the coordinator synthesizes a final Markdown deliverable.

Built with Phoenix LiveView + SQLite + any OpenAI-compatible chat completions endpoint. Defaults to DeepSeek (`deepseek-flash`) with DeepSeek Search API support.

## Deployment & Security Warning

> Apiary ships **without authentication** and with **unlimited token/turn budgets by default**. Do **not** expose it directly to the public internet. Bind to `127.0.0.1` or place it behind an authenticating reverse proxy, and configure explicit `APIARY_MAX_*` limits in production.

## Quick Start

```bash
# 1. Install toolchain & dependencies
mix setup

# 2. Configure API key outside git (config/runtime.exs loads .env outside :test)
#    Add DEEPSEEK_API_KEY=... (or APIARY_LLM_API_KEY=...) to .env or export it

# 3. Run the server
mix phx.server
```

Open <http://localhost:4000>. Enter a prompt or toggle **Demo swarm** for a zero-cost scripted walkthrough.

## UI Overview (Apiary Observatory)

- **Landing surface**: Prompt composer with launcher controls (`Demo swarm`, template starters) and recent run history.
- **4-Stage Observatory header**: Progress stepper (`1. Plan` → `2. Research` → `3. Verify` → `4. Synthesize`), live KPI telemetry (tasks resolved, web searches, signals, tokens, elapsed duration), constellation motion pause/resume toggle, Report button, and Stop control.
- **Swarm Constellation**: Live node-and-arc visualization of the coordinator (`Orion`), worker agents, verifier (`Vera`), and directed communication channels. Click any node or channel count pill to inspect.
- **Executive Pulse & Task Spans**: Stage narrative, active steering directives, task pipeline spans, and latest deliverable digest.
- **1-Line Signal Tape & Modal Inspector**: Chronological compact event stream with category filters (`All`, `Deliverables`, `Searches`, `Reviews`) and an on-demand `<dialog>` modal (`inspector-dialog`) for reading full Markdown messages, agent telemetry, channel traffic, and downloadable `report.md` deliverables.

## Architecture

```
Browser (ApiaryWeb.SwarmLive)
   │ Phoenix socket + PubSub
   ▼
Apiary.Application
   ├── Apiary.Swarm.RunMonitor  (watches coordinators; marks abandoned runs failed)
   └── Apiary.RunSupervisor (DynamicSupervisor)
         └── Apiary.Swarm.RunSupervisor (:rest_for_one)
               ├── Apiary.Board.Server      (single writer -> SQLite -> PubSub)
               ├── DynamicSupervisor        (per-agent GenServers)
               │     └── Apiary.Swarm.Agent ── Apiary.TaskSupervisor -> LLM / Search
               └── Apiary.Swarm.Conductor   (planning, dispatch, steer, verification, synthesis, reaper)
```

- **Single-writer append-only board**: All messages pass through `Apiary.Board.Server`, which enforces role-based message kind rules, monotonic `seq` numbers, taint propagation via `Envelope.derive_taint/1`, and DB persistence before broadcast.
- **Evidence-driven convergence**: Every worker task is reviewed by `@verifier` (`Vera`). Failed tasks reopen for up to `@max_remediation_rounds` (`2`) rounds with verifier feedback, then either pass or advance to synthesis with documented verifier caveats (or mark `:failed` if no deliverable exists).
- **Stage 4 synthesis & artifacts**: Completed deliverables are synthesized into a final Markdown report saved to `artifacts_root/report.md` (with `Artifacts.compile_deliverables_report/3` as fallback if the summary LLM call fails).
- **Process lifecycle & cleanup**: `Conductor` includes an in-process stall timer (180s warn / 480s fail), immediate deadlock/cycle rejection, and automatic post-completion supervision tree reaping (`run_reap_ms`).
- **Tools**: Agents only have read-only web search (`Apiary.Search`); they cannot modify local files or execute commands.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `APIARY_LLM_BASE_URL` | `https://api.deepseek.com/v1` | OpenAI-compatible chat completions base URL |
| `APIARY_LLM_API_KEY` | `$DEEPSEEK_API_KEY` | Bearer token for LLM + Search |
| `APIARY_MODEL` | `deepseek-flash` | Default model for coordinator and workers |
| `APIARY_MODEL_VERIFIER` | same as `APIARY_MODEL` | Optional model override for `@verifier` |
| `APIARY_LLM_TIMEOUT_MS` | `180000` | Per-request HTTP timeout in ms |
| `APIARY_REASONING_EFFORT` | unset | Optional `reasoning_effort` forwarded to provider |
| `APIARY_LLM_JSON_MODE` | `off` | Set `on` to pass `response_format: {"type": "json_object"}` on structured turns |
| `APIARY_SEARCH` | `on` | Set `off` to disable web search |
| `APIARY_SEARCH_BASE_URL` | `https://api.deepseek.com` | Search endpoint base URL |
| `APIARY_ARTIFACTS_ROOT` | `priv/artifacts` (or sibling of `DATABASE_PATH` in prod) | Writable root for `report.md` artifacts |
| `APIARY_MAX_AGENTS` | `6` | Max worker tasks allowed in a plan |
| `APIARY_MAX_CONCURRENCY` | `6` | Max concurrent active agents |
| `APIARY_MAX_TOKENS_RUN` | `:infinity` (unlimited) | Positive integer caps total run tokens |
| `APIARY_MAX_TOKENS_AGENT` | `:infinity` (unlimited) | Positive integer caps per-agent tokens |
| `APIARY_MAX_MESSAGES` | `:infinity` (unlimited) | Positive integer caps board messages per run |
| `APIARY_MAX_TURNS_AGENT` | `:infinity` (unlimited) | Positive integer caps turns per agent |
| `APIARY_MAX_SEARCHES_AGENT` | `:infinity` (unlimited) | Positive integer caps web searches per agent |

> **Cost note:** DeepSeek Search is billed at $0.75 per 1,000 successful requests per DeepSeek pricing docs, while LLM input/output token spend depends on prompt size, number of remediation/steer turns, and model reasoning mode. Set `APIARY_MAX_TOKENS_RUN` / `APIARY_MAX_TOKENS_AGENT` before exposing runs.

## Release Deployment Environment Variables

In `:prod` (`config/runtime.exs`), the release expects:

- `DATABASE_PATH` — Path to the SQLite database file (also derives default `artifacts/` sibling directory unless `APIARY_ARTIFACTS_ROOT` is set).
- `SECRET_KEY_BASE` — Phoenix secret key (`mix phx.gen.secret`).
- `PHX_SERVER=true` — Starts the web endpoint inside a release.
- `PHX_HOST` — Public hostname for URL generation.
- `PORT` — HTTP port (defaults to `4000`).

## Tests and Gates

```bash
mix gate
```

Runs `format --check-formatted`, `compile --warnings-as-errors`, the ExUnit suite (`MIX_ENV=test`), Node-free asset compilation check (`scripts/check_no_node.sh`), plan reference check (`scripts/check_plan_refs.sh`), layer boundary enforcement (`scripts/check_layers.sh`), and secret scan (`scripts/check_secrets.sh`).
