defmodule Apiary.Swarm.Monitor do
  @moduledoc """
  Event-driven monitoring rules for the run coordinator. Separates substantive
  progress from raw board chatter and surfaces zero-cost anomaly triggers so
  Orion can steer stuck work without a separate monitoring agent.
  """

  alias Apiary.Swarm.Scheduler

  @periodic_turns 6
  @stuck_task_turns 3
  @retry_threshold 2
  @progress_steer_ms 120_000
  @steer_cooldown_ms 20_000
  @max_steers_per_run 6

  def periodic_turns, do: @periodic_turns
  def stuck_task_turns, do: @stuck_task_turns
  def progress_steer_ms, do: @progress_steer_ms
  def steer_cooldown_ms, do: @steer_cooldown_ms
  def max_steers_per_run, do: @max_steers_per_run

  @doc "Resets per-wave monitoring counters when work starts or restarts."
  def reset_wave(state, now_ms) do
    Map.merge(state, %{
      last_activity: now_ms,
      last_progress: now_ms,
      stall_warned: false,
      turns_since_steer: 0,
      steers_used: 0,
      last_steer_at: nil,
      pending_steer_reason: nil,
      retry_counts: %{},
      seen_queries: %{}
    })
  end

  @doc "Records substantive forward progress (deliverable, new search evidence, or resolved task)."
  def mark_progress(state, now_ms) do
    Map.merge(state, %{
      last_activity: now_ms,
      last_progress: now_ms,
      stall_warned: false
    })
  end

  @doc "Clears retry pressure once an agent produces substantive progress."
  def clear_retries(state, key) do
    counts = Map.get(state, :retry_counts, %{})
    Map.put(state, :retry_counts, Map.delete(counts, key))
  end

  @doc "Notes a retry for an agent and queues a steer reason once repeated."
  def note_retry(state, key, detail \\ nil) do
    counts = Map.get(state, :retry_counts, %{})
    count = Map.get(counts, key, 0) + 1
    state = Map.put(state, :retry_counts, Map.put(counts, key, count))

    if count >= @retry_threshold do
      suffix = if is_binary(detail) and detail != "", do: " (#{detail})", else: ""
      queue_reason(state, "repeated retries by @#{key} (#{count})#{suffix}")
    else
      state
    end
  end

  @doc """
  Inspects an incoming board message for progress or anomalies.
  - Non-empty `:search` results with unseen queries count as progress.
  - Duplicate search queries from the same agent queue a steering trigger.
  - `:status` messages announcing a retry increment the agent's retry count.
  """
  def observe_message(state, payload, now_ms) do
    kind = Map.get(payload, :kind)
    sender = Map.get(payload, :sender_key)
    body = to_string(Map.get(payload, :body, ""))
    meta = Map.get(payload, :meta) || %{}

    cond do
      sender in ["orchestra", "you"] ->
        state

      kind == :search ->
        observe_search(state, sender, meta, now_ms)

      kind == :status and String.contains?(body, "Retry ") ->
        note_retry(state, sender, "status retry")

      true ->
        state
    end
  end

  defp observe_search(state, sender, meta, now_ms) do
    queries =
      meta
      |> Map.get("queries", [])
      |> List.wrap()
      |> Enum.map(&normalize_query/1)
      |> Enum.reject(&(&1 == ""))

    has_results? =
      case Map.get(meta, "results") do
        [_ | _] -> true
        _ -> false
      end

    seen_by_agent = Map.get(state, :seen_queries, %{})
    seen = Map.get(seen_by_agent, sender, MapSet.new())
    duplicates = Enum.filter(queries, &MapSet.member?(seen, &1))
    new_queries = Enum.reject(queries, &MapSet.member?(seen, &1))
    updated_seen = Enum.reduce(queries, seen, &MapSet.put(&2, &1))

    state = Map.put(state, :seen_queries, Map.put(seen_by_agent, sender, updated_seen))

    state =
      if has_results? and (new_queries != [] or queries == []) do
        mark_progress(state, now_ms)
      else
        state
      end

    if duplicates != [] do
      queue_reason(state, "duplicate search by @#{sender}: #{hd(duplicates)}")
    else
      state
    end
  end

  @doc "Queues a steering trigger when a task stalls without a deliverable."
  def observe_task_turn(state, task, turns) do
    if task && task.assignee_key != "verifier" && task.status in [:ready, :running] &&
         is_nil(task.result_seq) && turns >= @stuck_task_turns do
      queue_reason(state, "task `#{task.key}` has no deliverable after #{turns} turns")
    else
      state
    end
  end

  @doc "Returns the idle duration since substantive progress (falling back to activity)."
  def progress_idle_ms(state, now_ms) do
    baseline = Map.get(state, :last_progress) || Map.get(state, :last_activity, now_ms)
    max(0, now_ms - baseline)
  end

  @doc "Queues a steering trigger if active work has made no substantive progress."
  def check_progress_stall(state, coordinator_llm_active?, now_ms) do
    idle = progress_idle_ms(state, now_ms)

    if not coordinator_llm_active? and MapSet.size(state.active) > 0 and
         idle >= @progress_steer_ms do
      queue_reason(state, "no substantive progress for #{div(idle, 1000)}s")
    else
      state
    end
  end

  @doc "Decides whether Orion should inspect and steer right now."
  def steer_decision(state, now_ms) do
    cooldown_ok? =
      case Map.get(state, :last_steer_at) do
        nil -> true
        at -> now_ms - at >= @steer_cooldown_ms
      end

    pending = Map.get(state, :pending_steer_reason)
    turns = Map.get(state, :turns_since_steer, 0)

    cond do
      state.status != :running ->
        :skip

      Map.get(state, :board) == nil ->
        :skip

      Map.get(state, :steer_ref) != nil ->
        :skip

      Map.get(state, :synthesizing, false) or Map.get(state, :followup_ref) != nil ->
        :skip

      Scheduler.all_workers_awaiting_verify?(state) ->
        :skip

      Map.get(state, :steers_used, 0) >= @max_steers_per_run ->
        :skip

      not cooldown_ok? ->
        :skip

      is_binary(pending) and pending != "" ->
        {:steer, pending}

      turns >= @periodic_turns ->
        {:steer, "periodic check after #{turns} turns"}

      true ->
        :skip
    end
  end

  @doc "Records that a steering check has been dispatched."
  def mark_steered(state, ref, now_ms) do
    Map.merge(state, %{
      steer_ref: ref,
      turns_since_steer: 0,
      steers_used: Map.get(state, :steers_used, 0) + 1,
      last_steer_at: now_ms,
      pending_steer_reason: nil
    })
  end

  defp queue_reason(state, reason) do
    if is_nil(Map.get(state, :pending_steer_reason)) do
      Map.put(state, :pending_steer_reason, reason)
    else
      state
    end
  end

  defp normalize_query(q) when is_binary(q) do
    q
    |> String.downcase()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp normalize_query(_), do: ""
end
