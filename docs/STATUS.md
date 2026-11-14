# Apiary — status

Built overnight (2026-11-14) from `PLAN-apiary.md`. Runs at
<http://localhost:4000> on this VM.

## What works

- Prompt-first landing → live run view (one LiveView, `push_patch`).
- Coordinator plans through DeepSeek v4 flash and posts a public brief per task.
- Named agents with generated pixel avatars, role chips, live status and token meters.
- Append-only board with `#seq`, `sender → @recipients`, search rows, verdict rows and system rules.
- Agents actually talk to each other: mentions wake a waiting agent, and every
  message names who it answers.
- DeepSeek Search API wired end to end; a research agent posts its results before
  answering. Fetch API is implemented in the provider but not used by prompts yet.
- Verifier judges every task against its stated done criterion; a fail re-opens
  the task. Completion is evidence-based, not self-certified.
- Runtime caps: 600k tokens/run, 150k/agent, 400 messages, 12 turns/agent, 10 searches/agent.
- Live token totals, elapsed time, plan checklist, agent detail pane, mobile avatar strip.
- Scripted "Demo swarm" mode for a zero-cost rehearsal.

## Verification

`mix gate` (format, warnings-as-errors, tests, no-Node assets, layer checks,
secret scan) is green. **33 tests**, including a full scripted run that asserts a
search row, a verifier verdict, a summary, four distinct senders and
agent-to-agent recipients.

Screenshots: `docs/screenshots/{landing,run-live,run-complete,run-mobile}.png`.

## Known limits

- Real runs are slow: 2–4 minutes for four agents. A per-turn deadline (150 s)
  and the stall sentinel (90 s warn / 180 s fail) stop hangs, but a model that
  reasons for minutes still burns wall-clock time.
- A verifier can fail work; the task is retried once, then the run fails visibly.
  That is intended, but it makes real-run cost less predictable than the demo.
- Single node, SQLite, no auth. Not exposed beyond localhost.
- `inotify-tools` is missing, so Phoenix live reload is off; edits need a restart.
- The `AGENTS.md` in the repo is Phoenix's generated boilerplate, not ours.

## Run it

```bash
source ~/.config/apiary/env    # DEEPSEEK_API_KEY
cd ~/code/apiary
mix phx.server                 # already running on :4000
```

`APIARY_SEARCH=off` disables search. `APIARY_MODEL` switches models.
