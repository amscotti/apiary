# Apiary Deep-Research & Resilience Plan (`updates.md`)

## 1. Root-Cause Diagnosis: Why the Swarm Currently "Gives Up"

Inspection of the codebase (`lib/apiary/swarm/*`, `lib/apiary/search/*`) and the real failed runs recorded in `apiary_dev.db` reveals **seven compounding mechanisms** that cause the swarm to stall, loop, or give up prematurely:

1. **Hard Turn & Token Caps Kill Active Work (`lib/apiary/swarm/budget.ex`, `conductor.ex`, `agent.ex`)**
   - `Budget` enforces hard ceilings (`max_turns_per_agent: 12`, `max_tokens_per_agent: 150_000`, `max_tokens_per_run: 600_000`, `max_messages: 400`, `max_searches_per_agent: 10`).
   - When an agent hits `turns_exhausted?` or `agent_exhausted?`, `Conductor` posts `"@agent is out of turns; the coordinator will work around it"` (`conductor.ex:175`), marks the task `:blocked`, and **does nothing to work around it**.
   - Downstream tasks whose `depends_on` list includes the `:blocked` task can never satisfy `deps_done` (`t.status in [:done, :awaiting_verify]`, `conductor.ex:370`), leaving the entire run deadlocked until the stall timer kills it (as happened in Run 2 `6avxolw3`).

2. **Lifetime Single-Search Lockout (`lib/apiary/swarm/agent.ex:204, 213`)**
   - `Agent` initializes `searched: false` in `init/1` and sets `searched: state.searched or search_results != nil` in `start_turn/4`, **never resetting `state.searched` when a turn finishes**.
   - Worse, if a research agent's first turn omits `"search"` (or fails JSON parsing), `auto_search_query/1` (`agent.ex:226`) fires a naive query (`"#{task.title} #{run.prompt}"`), flips `state.searched = true`, and permanently locks the agent out of searching for the rest of the run.
   - In Run 2 (`6avxolw3`), `@probe` spent turns #10 through #15 outputting `"search": "..."` and `"status": "in_progress"` (`"Firing the single permitted search now..."`). Because `state.searched` was already `true`, `Agent` silently ignored `turn.search` every time, re-dispatched `@probe` because status was `in_progress`, and burned all 12 turns in a tight loop.

3. **Multi-Task Assignee Lookup Bug Causes Immediate Deadlock (`lib/apiary/swarm/conductor.ex:609`)**
   - When the planner assigns two tasks to the same agent handle (e.g., `@scout` owning both `research-candidates` and `used-pricing` in Run 1 `mssdgelr`), `Conductor.update_task_after_turn/4` looks up the agent's task via `task_for_agent/2`, which picks the highest-ID task assigned to `@scout` (`used-pricing`, status `:ready`) instead of the task that just ran (`research-candidates`, status `:running`).
   - As a result, `research-candidates` stays stuck in `:running` forever while `state.active` becomes empty, deadlocking the entire swarm after a single turn.

4. **Low `max_tokens: 2600` & Reasoning Token Exhaustion (`lib/apiary/swarm/agent.ex:163`)**
   - `Agent.start_turn/4` hardcodes `max_tokens: 2600`. When `deepseek-v4-flash` (or another reasoning model) emits long reasoning chains or detailed markdown tables, output hits 2,600 tokens and truncates mid-JSON (observed in both Run 1 and Run 2 post #14).
   - If all 2,600 tokens are consumed by reasoning (`content == ""`), `finish_empty/3` increments `turns_used`, posts nothing, and returns `:in_progress`.
   - Additionally, DeepSeek occasionally emits native `<｜DSML｜invoke name="search">` tool syntax instead of JSON (Run 2 post #9), which `Turn.parse/1` treats as unparsed prose.

5. **Aggressive Context Truncation & Word-Count Handcuffs (`lib/apiary/swarm/prompts.ex`)**
   - `Prompts.turn_messages/5` tells workers `"say": "markdown, <= 350 words"` and `"Use 'search' at most once"`.
   - `Prompts.board_context/1` (`prompts.ex:145`) slices every board message at **900 characters** (`String.slice(m.body || "", 0, 900)`). When `@scout` posts a 3,000-character research brief with citations, `@maker`, `@critic`, and `@verifier` only see the first 900 characters—cutting off most of the evidence and URLs.

6. **One-Wake Cap & Unanswered User Messages (`lib/apiary/swarm/conductor.ex:437-477`)**
   - `maybe_queue_wakes/2` enforces `used >= 1` (`conductor.ex:457`), meaning each worker can only respond to **one** `@mention` in the entire run. Multi-turn debate between `@maker` and `@critic` is cut off after one reply.
   - Messages from `@you` (the user) without an explicit `@worker` handle (e.g., `"How are things going?"` in Run 2 post #18) are ignored because neither `@orchestra` nor active workers are woken.

7. **Fragile Verification, Crash Bugs, and Unused Summary Prompt (`lib/apiary/swarm/conductor.ex`)**
   - `apply_verdicts/2` only allows a single retry (`task.verify_attempts < 1`) before permanently failing the task and the run. Conversely, if `verdicts` is empty or omits a task key, it silently defaults to `"pass"`.
   - `Conductor.handle_info({:turn_failed, ...})` (`conductor.ex:154`) assigns `task = Runs.update_task(task, %{status: :blocked})` (which returns `{:ok, task}`) and then accesses `task.key`, raising a `KeyError` crash.
   - `Agent.handle_cast(:cancel, ...)` (`agent.ex:90`) calls `Task.shutdown(state.task, :brutal_kill)`, where `state.task` is an Ecto `%Apiary.Runs.Task{}` struct rather than the spawned `%Task{pid: state.pid, ref: state.ref}`.
   - `Prompts.summary_messages/2` (`prompts.ex:118`) is never called by `Conductor.complete/1`, which posts a terse checklist instead of a synthesized final answer.

---

## 2. Detailed Improvement Plan

### Phase 1: Remove Hard Give-Up Caps & Make Runs Self-Healing

#### Files to Change
- `lib/apiary/swarm/budget.ex`
- `config/runtime.exs`
- `lib/apiary/swarm/conductor.ex`
- `lib/apiary/swarm/agent.ex`
- `lib/apiary_web/live/swarm_live.ex`

#### What to Change
1. **Unbounded-by-Default Budgets (`Budget`, `config/runtime.exs`)**:
   - Remove hard run termination on token count, turn count, message count, and search count by default (treat `0` or `:infinity` as unlimited, and default `APIARY_MAX_TOKENS_RUN`, `APIARY_MAX_TOKENS_AGENT`, `APIARY_MAX_TURNS_AGENT`, `APIARY_MAX_SEARCHES_AGENT`, and `APIARY_MAX_MESSAGES` to `:infinity` unless an operator explicitly sets an env var cap).
   - Keep tracking `tokens_in`, `tokens_out`, `turns_used`, `searches_used`, and `message_count` on `Run` and `Agent` for live UI telemetry.
   - Update the sidebar meter in `SwarmLive` (`swarm_live.ex:801-815`) and `SwarmComponents.meter_width/1` so that when budgets are unbounded, it displays live token/turn/search usage cleanly without a fake ceiling.
2. **Replace `:agent_exhausted` / `:blocked` Deadlocks with Coordinator Recovery (`Conductor`)**:
   - Remove the `Budget.turns_exhausted?` and `Budget.agent_exhausted?` blocks that mark tasks `:blocked` and abandon them.
   - Detect **unproductive spinning** instead of raw turn count: track consecutive turns on the same task that produce no search and no substantive board post (or identical repeated search queries). If an agent spins 3 times consecutively without progress, inject a coordinator hint prompt or split/reassign the task rather than failing the run.
3. **Heartbeat-Driven Stall Detection (`Conductor`, `Agent`)**:
   - Update `state.last_activity` in `Conductor` whenever `{:draft, key, _preview}` or `{:agent_status, key, _snapshot}` arrives over PubSub (not just when a completed post lands on the board). An agent actively streaming reasoning tokens or running web searches will never be falsely killed as "stalled".
   - If an individual LLM request genuinely hangs past the turn deadline, automatically retry the turn (up to 3 times with backoff) before escalating to the coordinator.

---

### Phase 2: Iterative Multi-Step Web Search & Deep Page Fetching

#### Files to Change
- `lib/apiary/swarm/agent.ex`
- `lib/apiary/swarm/turn.ex`
- `lib/apiary/swarm/prompts.ex`
- `lib/apiary/search.ex`
- `lib/apiary/search/deep_seek.ex`
- `lib/apiary/search/stub.ex`

#### What to Change
1. **Eliminate the Lifetime `state.searched` Lock (`Agent`)**:
   - Replace the boolean `state.searched` with per-turn `turn_searches` (allowing up to e.g. 4 iterative search-and-read cycles *within a single turn*) and reset `turn_searches: 0` on every new turn.
   - Accumulate `search_results` across iterative steps within a turn so the agent can run an initial broad query, inspect the results, run follow-up targeted queries to fill gaps or verify numbers, and only then post its synthesized findings (`"status": "done"` or `"in_progress"`).
   - Fix `auto_search_query/1`: only trigger fallback auto-search if the agent has `searches_used == 0`, claims `"status": "done"` on a research task without ever searching, and didn't request a search itself.
2. **Support Multi-Query Search & Native DSML Tool-Call Extraction (`Turn`, `Agent`)**:
   - In `Turn.parse/1`, accept `"search"` as either a single query string or a list of query strings (`["query 1", "query 2"]`), executing them concurrently via `Task.async_stream`.
   - Add a regex fallback in `Turn.parse/1` to extract search queries if DeepSeek outputs `<｜DSML｜invoke name="search">...` or similar XML/tool blocks, so native model tool habits trigger a real search instead of posting raw DSML markup to the board.
3. **Richer Search Excerpts & Deduplication (`Search`, `Search.DeepSeek`)**:
   - In `Apiary.Search.DeepSeek.search/2`, request `count: 8` (configurable) and support `need_content: true` (or extract longer page content/snippets up to ~1,500 chars per source) so agents get actual facts, quotes, and tables rather than 1-sentence snippets.
   - Deduplicate search results by URL within a turn and format each result with clear source metadata (`[S1] Title — Site (Date) — URL`) so downstream agents and the verifier can trace every claim to a concrete URL.
4. **Update Research Prompts (`Prompts`)**:
   - Remove `"Use 'search' at most once"` and `"Search once before you answer"` from `Prompts.turn_messages/5` and `Conductor.setup_plan/3`.
   - Instruct research/analyst agents to search iteratively: issue initial queries, inspect what is missing, issue follow-up queries for specific metrics/dates/sources, and only mark `"status": "done"` when every item in `done_criteria` is backed by retrieved evidence.

---

### Phase 3: Fix Task Scheduling, Multi-Task Tracking & Turn Reliability

#### Files to Change
- `lib/apiary/swarm/conductor.ex`
- `lib/apiary/swarm/agent.ex`
- `lib/apiary/swarm/plan.ex`
- `lib/apiary/swarm/turn.ex`

#### What to Change
1. **Track Explicit `task_key` Across Agent Turns (`Conductor`, `Agent`)**:
   - Include `task_key` in `{:turn_done, agent_key, task_key, payload, turn, mode}` and `{:turn_failed, agent_key, task_key, reason}`.
   - In `Conductor.update_task_after_turn/5`, look up `state.tasks[task_key]` directly (falling back to finding the agent's `:running` task, never a `:ready` task). This completely eliminates the Run 1 multi-task deadlock.
   - Also update `Plan.parse/2` so that if the planner assigns multiple tasks to the same `@handle`, either each task is tracked by `task.key` cleanly or distinct worker handles are normalized.
2. **Raise Output Token Limits & Handle Truncated/Empty Turns (`Agent`, `Turn`, `ReqClient`)**:
   - Raise `max_tokens` in `Agent.start_turn/4` from `2600` to `8192` (and `plan` `max_tokens` from `3000` to `4096`) so reasoning models have room for both thought chains and comprehensive markdown tables/reports.
   - In `Turn.parse/1`, add a partial-JSON recovery path: if an output is truncated right before the closing `"}`, salvage the `"say"`, `"search"`, and `"status"` fields instead of dumping raw JSON onto the board.
   - In `Agent.finish_empty/3`: if the model returned empty `"say"` without a search, retry the turn with a system reminder (`"Your previous response had an empty 'say' field; please provide your findings in the JSON 'say' field."`) up to 2 times before returning to the conductor.
3. **Fix Crash Bugs on Turn Failure & Cancel (`Conductor`, `Agent`)**:
   - In `Conductor.handle_info({:turn_failed, key, task_key, reason}, state)` (`conductor.ex:154`), pattern-match `{:ok, updated} = Runs.update_task(task, %{status: :ready})` and retry transient failures (up to 3 attempts per task) before marking a task `:blocked`.
   - In `Agent.handle_cast(:cancel, state)` (`agent.ex:90`), kill `state.pid` (`if state.pid, do: Process.exit(state.pid, :kill)`) instead of passing the Ecto `%Runs.Task{}` struct in `state.task` to `Task.shutdown/2`.

---

### Phase 4: Rich Context Windows, Unrestricted Collaboration & Verification Loops

#### Files to Change
- `lib/apiary/swarm/prompts.ex`
- `lib/apiary/runs/message.ex`
- `lib/apiary/board/envelope.ex`
- `lib/apiary/swarm/conductor.ex`

#### What to Change
1. **Stop Truncating Evidence on the Board (`Prompts`, `Message`, `Envelope`)**:
   - Increase `@max_body` in `Envelope` and `Message.changeset/2` from `12_000` to `64_000` characters, and `Turn.say/2` slice from `8_000` to `32_000` characters.
   - Remove `"<= 350 words"` from `Prompts.turn_messages/5`; encourage thorough, well-structured markdown with complete data tables and inline `[Title](URL)` citations.
   - In `Prompts.board_context/1`, **do not truncate `:proposal`, `:answer`, `:critique`, `:verify`, or `:question` posts at 900 characters**—include their full bodies (up to a generous per-message cap like 12,000 chars, prioritizing posts from `task.depends_on` and recent turns) while summarizing older `:task` brief posts and `:search` rows cleanly.
2. **Unrestricted Agent Wakes & Lateral Debate (`Conductor`)**:
   - Remove `used >= 1` in `Conductor.maybe_queue_wakes/2` (`conductor.ex:457`). Allow agents to wake whenever they are `@mentioned` in a `:question`, `:critique`, `:proposal`, or `:answer`, using a per-pair cooldown or active-queue check to prevent infinite ping-pong while allowing genuine multi-round collaboration.
   - When a task is marked `"status": "blocked"` because the agent asked a `:question` to another agent (e.g. `@maker` asking `@scout` for a missing metric), automatically transition the blocked task back to `:ready` as soon as the mentioned agent posts its `:answer`!
3. **Human-in-the-Loop Board Replies (`Conductor`)**:
   - When `@you` posts a message on the board:
     - If `@you` mentions specific agents (`@scout`, `@maker`, etc.), wake them immediately (even if the run had already completed, reopening the run to `:running`).
     - If `@you` does not mention a specific worker (e.g., `"How are things going?"` or `"Also compare Rust"`), wake `@orchestra` or the active lead worker to answer the user directly on the board and, if the user asked for new scope, create/re-open tasks accordingly.
4. **Multi-Round Evidence Verification & Synthesized Final Report (`Conductor`, `Prompts`)**:
   - In `Conductor.apply_verdicts/2`:
     - Require explicit verdicts for every task in `state.plan.verifier_covers` (do not silently default missing task keys to `"pass"`).
     - Remove the `task.verify_attempts < 1` single-retry cliff. Allow multiple verification-and-revision cycles where `@verifier`'s critique post is passed directly into the re-opened task's prompt so the worker knows the exact defect to fix and can run new searches to address it.
   - In `Conductor.complete/1`:
     - Actually invoke the LLM with `Prompts.summary_messages/2` (giving `@orchestra` the full verified deliverables from the board) so the run closes with an executive synthesis and final deliverable post rather than a bare task-status bullet list.

---

## 3. Summary of File-by-File Changes

| File | Key Changes |
|---|---|
| `config/runtime.exs` & `lib/apiary/swarm/budget.ex` | Make token, turn, search, and message limits unbounded (`:infinity`) by default; keep optional env-var overrides and live telemetry helpers. |
| `lib/apiary/swarm/agent.ex` | Reset search state per turn; allow multi-step search loops within a turn; raise `max_tokens` to `8192`; retry empty turns; fix `:cancel` `Process.exit(state.pid, :kill)`; pass `task.key` in conductor notifications. |
| `lib/apiary/swarm/turn.ex` | Support multi-query `"search"` lists; extract queries from `<｜DSML｜invoke name="search">` blocks; recover fields from truncated JSON; raise `say` length limit to `32_000`. |
| `lib/apiary/search.ex` & `lib/apiary/search/deep_seek.ex` | Increase default search count, enable richer content extraction (`need_content: true`), deduplicate URLs, and include fuller excerpts in `<search_results>`. |
| `lib/apiary/swarm/prompts.ex` | Remove `"<= 350 words"` and `"search at most once"` constraints; pass full untruncated bodies of upstream deliverables in `board_context/1`; include verifier defect feedback on re-opened tasks; upgrade `summary_messages/2`. |
| `lib/apiary/swarm/conductor.ex` | Fix `task_for_agent/2` multi-task bug by keying on `task_key`; fix `{:turn_failed, ...}` tuple crash and add automatic retries; remove `used >= 1` wake cap; unblock `:blocked` tasks when dependencies/answers arrive; handle `@you` messages; update `last_activity` on streaming drafts/status; run synthesized final summary on completion. |
| `lib/apiary/runs/message.ex` & `lib/apiary/board/envelope.ex` | Raise maximum message body length from `12_000` to `64_000` characters for comprehensive research reports. |
| `lib/apiary_web/live/swarm_live.ex` & `swarm_components.ex` | Update budget display in sidebar/agent cards to handle unbounded runs gracefully; allow sending follow-up messages to reopen/continue a run. |
| `test/apiary/swarm/*` | Add regression tests for multi-step search across turns, multi-task per agent (`task_key` routing), DSML tool fallback, multi-wake conversations, and verifier retry loops. |
