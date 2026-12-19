defmodule Apiary.Swarm.Scheduler do
  @moduledoc "Dependency, ordering and deadlock decisions for the per-run conductor."

  def next_ready(state) do
    state.tasks
    |> Map.values()
    |> Enum.sort_by(& &1.id)
    |> Enum.find(fn task -> dispatchable?(task, state) end)
  end

  defp dispatchable?(task, state) do
    verifier? = task.assignee_key == "verifier"

    deps_done =
      Enum.all?(task.depends_on, fn dep ->
        case Map.get(state.tasks, dep) do
          nil -> false
          t when verifier? -> t.status in [:done, :awaiting_verify, :blocked, :failed]
          t -> t.status in [:done, :awaiting_verify]
        end
      end)

    verify_ready =
      if verifier? do
        Map.get(state, :verify_backoff_ref) == nil and
          Enum.any?(task.depends_on, fn dep ->
            case Map.get(state.tasks, dep) do
              %{status: :awaiting_verify} -> true
              _ -> false
            end
          end)
      else
        true
      end

    pending_backoff? =
      Map.has_key?(Map.get(state, :redispatch_refs, %{}), task.key)

    task.status in [:pending, :ready] and deps_done and verify_ready and
      not pending_backoff? and
      not MapSet.member?(state.active, task.assignee_key) and
      (not verifier? or (MapSet.size(state.active) == 0 and state.queue == []))
  end

  def deadlock_reason(tasks) do
    blocked =
      tasks
      |> Enum.filter(&(&1.status in [:blocked, :failed]))
      |> Enum.map(&"`#{&1.key}`")

    waiting =
      tasks
      |> Enum.filter(&(&1.status in [:pending, :ready]))
      |> Enum.map(&"`#{&1.key}`")

    cond do
      blocked != [] and waiting != [] ->
        "Run deadlocked: #{Enum.join(waiting, ", ")} cannot proceed because #{Enum.join(blocked, ", ")} failed or blocked."

      blocked != [] ->
        "Run failed: #{Enum.join(blocked, ", ")} blocked with no deliverable."

      true ->
        "Run deadlocked: #{Enum.join(waiting, ", ")} have unsatisfiable dependencies."
    end
  end

  def all_workers_awaiting_verify?(state) do
    workers = Enum.reject(Map.values(state.tasks), &(&1.assignee_key == "verifier"))
    workers != [] and Enum.all?(workers, &(&1.status in [:awaiting_verify, :done]))
  end

  def lead_agent(state) do
    state.tasks
    |> Map.values()
    |> Enum.reject(&(&1.assignee_key == "verifier"))
    |> Enum.sort_by(& &1.id)
    |> List.first()
    |> case do
      nil -> nil
      task -> task.assignee_key
    end
  end

  def task_for_agent(state, key) do
    state.tasks
    |> Map.values()
    |> Enum.filter(&(&1.assignee_key == key))
    |> Enum.min_by(fn task -> {task_priority(task.status), -task.id} end, fn -> nil end)
  end

  defp task_priority(:running), do: 0
  defp task_priority(:blocked), do: 1
  defp task_priority(status) when status in [:ready, :pending], do: 2
  defp task_priority(:awaiting_verify), do: 3
  defp task_priority(_), do: 4
end
