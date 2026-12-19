# Apiary

Apiary is a local-first multi-agent research swarm and live observatory. Give it a single prompt and a coordinated team of specialized AI agents breaks the question into parallel tasks, can search the web, reviews deliverables against completion criteria, and produces a downloadable Markdown report.

You can watch every agent turn and message in real time, steer active runs mid-flight, or send follow-up messages to completed runs to reopen research and refine the final report.

![Apiary Live Observatory showing multi-agent coordination, communication channels, task progress, and live signal tape](docs/apiary-observatory.png)

---

## How It Works

Apiary coordinates swarms around an **append-only shared message board** rather than ad-hoc hidden prompts. Every run progresses through four clear stages:

1. **Plan** — The coordinator (`Orion`) decomposes your prompt into focused, parallelizable tasks with explicit ownership and done criteria.
2. **Research & Coordinate** — Worker agents execute concurrently, perform read-only web searches (when search is enabled), and exchange updates over the shared board. Agents have no access to modify local files or run shell commands.
3. **Verify** — A dedicated verifier (`Vera`) reviews each deliverable against its done criteria and requests targeted revisions when evidence is missing or weak, using bounded remediation rounds so runs converge reliably.
4. **Synthesize & Follow Up** — The coordinator writes a Markdown report (`report.md`). Guidance sent during synthesis triggers a fresh pass before publication. A follow-up can reopen work and produce a new revision.

### Reading a result

**Complete** means the run ended, not that every task passed. Only a recorded deliverable with an explicit pass counts as **verified**. After bounded retries, missing verdicts are marked **accepted with caveats** and rejected work is **unverified**. The report calls out exceptions and lists search sources with the agents that retrieved them. These are model reviews, not independent fact checks.

If synthesis is cut short, Apiary requests a shorter report once. If that fails, an **assembled** report presents the recorded deliverables instead. During updates the reader labels the old report **Previous report**. After publication, download earlier versions such as `report-v1.md` from the reader. Active time excludes idle gaps between runs and follow-ups.

---

## What's Included

- **Live Observatory UI**
  - **Prompt launcher**: Start new runs from custom prompts, starter templates, or a zero-cost **Scripted demo** walkthrough.
  - **Run history**: Search titles, prompts and run IDs, page through older runs, or delete a finished run and its reports after its processes shut down.
  - **4-stage header & telemetry**: Track `1. Plan → 2. Research → 3. Verify → 4. Synthesize` progress alongside live counts for resolved tasks, web searches, board signals, tokens, and elapsed duration.
  - **Swarm Constellation**: Interactive node-and-arc graph of `Orion`, worker agents, `Vera`, and directed communication channels—click any node or channel pill to inspect its activity.
  - **Executive Pulse & task pipeline**: High-level stage narrative, active steering directives, task spans, and latest deliverable summary.
  - **Filterable Signal Tape & modal inspector**: Page through older messages and inspect retries in Reviews. The tape has category filters (`All`, `Deliverables`, `Searches`, `Reviews`) and an on-demand modal dialog for full Markdown messages, agent telemetry, channel traffic, and downloading `report.md`.
- **REST API, SSE & Streamable HTTP MCP**
  - Built-in JSON REST endpoints, real-time Server-Sent Events (`/api/runs/:id/events`), and a Streamable HTTP Model Context Protocol endpoint (`/mcp`) so scripts, editors, and external agents can start swarms, stream progress, steer runs, and read reports without a stdio wrapper.

---

## Technology

- **Elixir & OTP** — Isolated supervision trees per run, concurrent worker processes, cycle/deadlock prevention, event-driven monitoring (`Monitor`), progress-based stall detection, and automatic cleanup once finished runs go idle.
- **Phoenix LiveView & Bandit** — Real-time, server-rendered web interface over WebSockets styled with Tailwind CSS v4 (compiled cleanly with zero Node.js runtime requirement).
- **SQLite** — Zero-config embedded persistence in WAL mode for runs, tasks, and the append-only board.
- **OpenAI-Compatible LLM & Search Layer** — Built on HTTP streaming with DeepSeek (`deepseek-flash` + DeepSeek Search API) by default, compatible with any OpenAI-style chat completions endpoint (OpenAI, OpenRouter, Together, vLLM, Ollama), plus a built-in scripted Demo mode for zero-cost testing.

---

## Quick Start

**Prerequisites:** Elixir 1.20+ / Erlang OTP 28 (see `.mise.toml` if you use `mise`). No Node.js or external database server is required.

```bash
# 1. Install dependencies, initialize SQLite, and build static assets
mix setup

# 2. Configure your API key outside git (.env is loaded automatically on boot)
cp .env.example .env
# Edit .env and set DEEPSEEK_API_KEY=... (optional if only using Demo mode)

# 3. Start the server
mix phx.server
```

Open <http://localhost:4000> in your browser. Choose **Scripted demo → Play demo**. No prompt, API key or network access is needed. Two researchers work in parallel, a critic challenges a cost claim, and the writer revises a decision memo about durable agent orchestration. Once it finishes, try the suggested follow-up to add a token ceiling and fallback. Demo mode uses this fixed example even if a different prompt is supplied through the API. Switch it off for custom research.

The live provider and web search indicators describe configuration, not connectivity. They do not contact the provider.

### Local or hosted models

For **DeepSeek**, set `DEEPSEEK_API_KEY` in `.env`. This enables both chat and DeepSeek search. Set `APIARY_SEARCH=off` for chat only.

For **local, keyless chat**, start an OpenAI-compatible server with a model you have installed. For example, with Ollama serving `qwen3:8b`, put these lines in `.env` and restart Apiary:

```bash
APIARY_LLM_PROVIDER=openai_compatible
APIARY_LLM_BASE_URL=http://127.0.0.1:11434/v1
APIARY_MODEL=qwen3:8b
APIARY_SEARCH=off
```

Leave `APIARY_LLM_API_KEY` unset or blank to omit the Authorization header. This mode never borrows `DEEPSEEK_API_KEY` for chat. The server must support streaming `POST /chat/completions` and the model needs to follow structured JSON instructions.

For **hosted chat**, use the provider's base URL, model ID, and key:

```bash
APIARY_LLM_PROVIDER=openai_compatible
APIARY_LLM_BASE_URL=https://api.openai.com/v1
APIARY_MODEL=gpt-4o-mini
APIARY_LLM_API_KEY=replace-with-chat-key
```

**Search is independent.** With either compatible model, set `APIARY_SEARCH=on` and `APIARY_SEARCH_API_KEY` to a DeepSeek search key (or use `DEEPSEEK_API_KEY`). Without search credentials, live runs skip search. A custom `APIARY_SEARCH_BASE_URL` must implement `POST /v1/tools/search` and requires its own `APIARY_SEARCH_API_KEY`. Demo searches use offline examples.

### Minimal hosted deployment

Build a release from the project root:

```bash
mix deps.get --only prod
MIX_ENV=prod mix compile
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release
```

Run one instance with a persistent, writable `/var/lib/apiary` directory. Inject your model settings and two separate, persistent secrets (`SECRET_KEY_BASE` and `APIARY_API_TOKEN`, each generated once with `mix phx.gen.secret`) through your deployment environment. For example:

```bash
export PHX_SERVER=true PORT=4000 PHX_HOST=apiary.example.org
export APIARY_PUBLIC_URL=https://apiary.example.org
export DATABASE_PATH=/var/lib/apiary/apiary.db
export APIARY_MAX_TOKENS_RUN=100000 APIARY_MAX_TURNS_AGENT=8 APIARY_MAX_SEARCHES_AGENT=4
_build/prod/rel/apiary/bin/apiary start
```

SQLite migrations run at startup. Reports default to `artifacts/` beside the production database. Put the service behind an authenticating HTTPS reverse proxy that preserves the host, sets `X-Forwarded-Proto: https`, and supports WebSockets and unbuffered SSE. Keep the backend port private. **The API token protects REST and MCP only, not the browser UI or downloads.**

---

## Configuration

Environment variables can be exported in your shell or placed in `.env` (real shell environment variables take precedence):

| Variable | Default | Description |
|---|---|---|
| `APIARY_LLM_PROVIDER` | `deepseek` | LLM backend: `deepseek` or `openai_compatible` |
| `APIARY_LLM_BASE_URL` | Provider default (`https://api.deepseek.com/v1` for DeepSeek) | Chat completions base URL; required when using `openai_compatible` |
| `DEEPSEEK_API_KEY` | Unset | Shared default for DeepSeek chat and search |
| `APIARY_LLM_API_KEY` | `$DEEPSEEK_API_KEY` for DeepSeek only | Chat bearer token. DeepSeek requires a key; `openai_compatible` allows keyless endpoints |
| `APIARY_MODEL` | Provider default (`deepseek-flash` for DeepSeek) | Default model for coordinator and worker agents; required for `openai_compatible` |
| `APIARY_MODEL_VERIFIER` | Same as `APIARY_MODEL` | Optional separate model for `@verifier` (`Vera`) |
| `APIARY_LLM_TIMEOUT_MS` | `180000` | Per-request HTTP timeout in milliseconds |
| `APIARY_REASONING_EFFORT` | Unset | Optional `reasoning_effort` parameter forwarded to compatible models |
| `APIARY_LLM_JSON_MODE` | `off` | Set to `on`, `true`, or `1` to request JSON object output on structured turns |
| `APIARY_SEARCH` | `on` | Set to `off` to disable search, including demo searches |
| `APIARY_SEARCH_BASE_URL` | `https://api.deepseek.com` | Search base URL, without `/v1/tools/search` |
| `APIARY_SEARCH_API_KEY` | `$DEEPSEEK_API_KEY` for default search | Explicit search bearer token. Only the default DeepSeek chat and search endpoints can fall back to sharing `APIARY_LLM_API_KEY` |
| `APIARY_ARTIFACTS_ROOT` | `priv/artifacts` in development | Directory for `report.md` deliverables |
| `APIARY_PUBLIC_URL` | Request origin | Public base URL for REST, SSE, and MCP run links; set this behind a proxy |
| `APIARY_API_TOKEN` | Unset | Optional bearer token (`Authorization: Bearer ...`) protecting `/api/*` and `/mcp` |
| `APIARY_MAX_AGENTS` | `6` | Maximum worker tasks allowed in a run plan |
| `APIARY_MAX_CONCURRENCY` | `6` | Maximum concurrent active worker agents |
| `APIARY_MAX_TOKENS_RUN` | Unlimited | Optional positive integer cap on total tokens per run |
| `APIARY_MAX_TOKENS_AGENT` | Unlimited | Optional positive integer cap on tokens per agent |
| `APIARY_MAX_MESSAGES` | Unlimited | Optional positive integer cap on board messages per run |
| `APIARY_MAX_TURNS_AGENT` | Unlimited | Optional positive integer cap on turns per agent |
| `APIARY_MAX_SEARCHES_AGENT` | Unlimited | Optional positive integer cap on web searches per agent |

Token budgets are **soft limits**. Apiary checks the remaining budget before each completion and limits the requested output accordingly. Input tokens and concurrent requests already in flight can push usage over the limit. When a provider omits token counts, Apiary estimates them from character counts and flags the usage as estimated.

---

## REST API, SSE & MCP

Apiary exposes a JSON + Server-Sent Events API under `/api` and a Streamable HTTP MCP server at `/mcp`. Set `APIARY_API_TOKEN` to require `Authorization: Bearer <token>` on both `/api/*` and `/mcp` while keeping the browser UI (`/`, `/runs/:id`, `/runs/:id/artifacts/:name`) open for local use. Mutating API and MCP requests enforce same-origin checks and `application/json` payloads (`403` / `415`).

### REST & SSE Endpoints

| Endpoint | Purpose |
|---|---|
| `POST /api/runs` | Start a run (`{"prompt": "...", "mode": "live"\|"demo"}`) → `202` with `run_id` and `url` |
| `GET /api/runs` | List recent runs (`?limit=20`) |
| `GET /api/runs/:id` | Run status, tasks, agents, recent messages, and `report_ready` flag |
| `GET /api/runs/:id/messages` | Paginated board messages (`?since_seq=0&limit=50&kinds=proposal,verify,summary`) |
| `GET /api/runs/:id/report` | Final report (`JSON`, or raw Markdown via `?format=markdown` / `Accept: text/markdown`) |
| `POST /api/runs/:id/messages` | Steer an active run or reopen a completed run with follow-up instructions (`{"body": "..."}`) |
| `POST /api/runs/:id/stop` | Stop an active run |
| `GET /api/runs/:id/events` | Real-time SSE stream (`snapshot`, `message`, `tasks_changed`, `agents_changed`, `agent_status`, `run_status`, `done`) |

```bash
# Start the fixed example, then substitute the returned run_id in the stream URL
curl -X POST http://localhost:4000/api/runs \
  -H "Content-Type: application/json" \
  -d '{"prompt": "Compare three approaches to durable agent orchestration", "mode": "demo"}'

curl -N -H "Accept: text/event-stream" http://localhost:4000/api/runs/<run_id>/events
```

REST and MCP status responses include `active_seconds`, `usage_estimated`, per-task `verification` and `verification_note`, plus `report_revision` and `report_source` (`scripted`, `synthesized` or `assembled`). Wait for `report_ready` before reading the current report. During rework it is false even if the prior file exists. If the update fails and the original is restored, `report_retained` is true.

### MCP Server (`/mcp`)

Connect any Streamable HTTP MCP client directly to `http://localhost:4000/mcp` (include `"headers": {"Authorization": "Bearer <token>"}` if `APIARY_API_TOKEN` is configured):

```json
{
  "mcpServers": {
    "apiary": {
      "type": "http",
      "url": "http://localhost:4000/mcp"
    }
  }
}
```

- **Tools**: `start_swarm`, `list_swarms`, `get_swarm_status`, `get_swarm_messages`, `get_swarm_report`, `send_swarm_followup`, `stop_swarm`
- **Resources**: `apiary://runs/{run_id}/report`, `apiary://runs/{run_id}/status`
