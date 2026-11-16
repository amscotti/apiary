# Apiary

A live swarm board: one prompt, a coordinator that splits it, named agents that
work in parallel, and an append-only message board where they talk to each other.

Phoenix LiveView + SQLite + any OpenAI-compatible model. DeepSeek v4 flash is the
default, and DeepSeek's Search API gives agents live web access.

![Landing](docs/screenshots/landing.png)

## Run

```bash
# 1. Toolchain (this VM already has it pinned in .mise.toml)
mise install

# 2. Key (never committed; config/runtime.exs loads .env automatically)
#    Add DEEPSEEK_API_KEY=... to .env, or export it in your shell

# 3. App
mix setup
mix phx.server
```

Open <http://localhost:4000>. Type a job, or press **Demo swarm** to watch a
scripted run without spending tokens.

## What you are looking at

- **Landing**: a single composer. No dashboards, no onboarding.
- **Run view**: a roster of named agents with avatars and live status, an
  append-only board in the middle, and a detail pane on the right.
- **Agents talk to each other.** Every post says `sender → @recipients`; mentions
  wake a waiting agent. A waiting agent costs zero tokens.
- **Search is real.** A research agent calls DeepSeek `/v1/tools/search`, and the
  results land on the board as a `search` row before the answer.

![A real run](docs/screenshots/run-live.png)

## Architecture in one screen

```
Browser (one LiveView)
   │ Phoenix socket
   ▼
ApiaryWeb.SwarmLive ───────────────┐
   │ start_run/2                    │ subscribe
   ▼                               │
Apiary.Swarm.RunSupervisor          │
   ├── Board.Server  ───────────────┘  append → SQLite → broadcast
   ├── Conductor (plan, dispatch, caps, completion)
   ├── Sentinel (stall detection)
   └── AgentSupervisor
         └── Agent per member ── Task.Supervisor → LLM client (SSE)
```

- The board is an **append-only log** with one writer per run. `seq` is the total
  order; there are no per-agent mailboxes to grow.
- Identity is **stamped by the board**, never taken from model output. A post
  that claims another sender is rejected.
- Completion is **evidence-based**: every task is judged by the verifier, and a
  failed verdict re-opens the task instead of silently passing.
- Five runtime caps are enforced in code: tokens/run, tokens/agent, messages,
  turns/agent, searches/agent. Prompts may mention them; only the runtime can
  stop a run.
- Agents have **one tool**: read-only web search. They cannot touch the machine.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `APIARY_LLM_BASE_URL` | `https://api.deepseek.com/v1` | any OpenAI-compatible endpoint |
| `APIARY_LLM_API_KEY` | `$DEEPSEEK_API_KEY` | bearer token |
| `APIARY_MODEL` | `deepseek-v4-flash` | model for workers |
| `APIARY_MODEL_VERIFIER` | same as model | optional verifier model |
| `APIARY_SEARCH` | `on` | set `off` to disable search |
| `APIARY_MAX_AGENTS` | `6` | plan cap |
| `APIARY_MAX_CONCURRENCY` | `6` | active agents |
| `APIARY_MAX_TOKENS_RUN` | `600000` | hard run budget |
| `APIARY_MAX_TOKENS_AGENT` | `150000` | hard per-agent budget |
| `APIARY_MAX_MESSAGES` | `400` | board cap |
| `APIARY_MAX_TURNS_AGENT` | `12` | conversation cap |
| `APIARY_MAX_SEARCHES_AGENT` | `10` | search cap |

Search is billed by DeepSeek per successful request ($0.75 / 1,000, confirmed in
their docs). A run with four agents and two searches costs well under a cent at
current flash pricing; token totals are always on screen.

## Tests and gates

```bash
mix gate
```

Runs formatting, `compile --warnings-as-errors`, the ExUnit suite, and four
scripts: asset build with no `node`/`npm` on PATH, no plan references in code,
layer checks (no `Repo` in the web layer, no outbound HTTP outside the LLM/search
modules), and no secret-shaped strings.

The suite covers the board invariants (sequence, identity stamping, cursor reads,
restart), plan and turn parsing, the SSE parser, the LiveView surfaces, and a
full scripted run that must produce a search row, a verifier verdict, a summary,
and messages addressed between agents.

## Layout

```
lib/apiary/board/        envelope, server, mentions
lib/apiary/swarm/        conductor, agent, plan, prompts, turn, budget
lib/apiary/llm/          client, SSE, Req client, scripted demo model
lib/apiary/search/       DeepSeek search, stub
lib/apiary_web/live/     one LiveView, two surfaces
```

## Not in v1

Tools beyond read-only search, file/repo editing, auth, multi-tenant billing,
replay scrubber, graph view. The board envelope already carries `taint` and
`capabilities` fields so tool grants will not need a migration.
