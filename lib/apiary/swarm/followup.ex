defmodule Apiary.Swarm.Followup do
  @moduledoc "Reconstructs completed plans and tracks dependencies and rollback for revisions."
  alias Apiary.Runs
  alias Apiary.Swarm.Plan

  def rework_plan(tasks, instruction, max_agents) do
    workers = Enum.reject(tasks, &(&1.assignee_key == "verifier"))
    existing = MapSet.new(workers, & &1.key)
    additions = Plan.normalize_followup_tasks(instruction["new_tasks"] || [], tasks, max_agents)
    requested = MapSet.intersection(existing, MapSet.new(List.wrap(instruction["reopen_tasks"])))
    reopen = if MapSet.size(requested) == 0 and additions == [], do: existing, else: requested
    {expand_downstream_dependents(reopen, workers), additions}
  end

  # Unchanged tasks retain their evidence across revisions. They are not
  # proof that a requested update produced anything new.
  def failed_rework?(%{followup_backup: backup}, workers) when is_map(backup) do
    not Enum.any?(workers, fn task ->
      prior = Map.get(backup, task.key)
      task.result_seq != nil and (prior == nil or prior.result_seq != task.result_seq)
    end)
  end

  def failed_rework?(_, _), do: false

  defp expand_downstream_dependents(reopen_set, worker_tasks) do
    added =
      Enum.reduce(worker_tasks, reopen_set, fn t, acc ->
        if Enum.any?(List.wrap(t.depends_on), &MapSet.member?(acc, &1)) do
          MapSet.put(acc, t.key)
        else
          acc
        end
      end)

    if MapSet.size(added) > MapSet.size(reopen_set) do
      expand_downstream_dependents(added, worker_tasks)
    else
      added
    end
  end

  def update_plan_for_followup(nil, tasks, new_specs),
    do: update_plan_for_followup(%Plan{tasks: []}, tasks, new_specs)

  def update_plan_for_followup(plan, tasks, new_specs) do
    worker_keys =
      tasks
      |> Map.values()
      |> Enum.reject(&(&1.assignee_key == "verifier"))
      |> Enum.sort_by(& &1.id)
      |> Enum.map(& &1.key)

    %{plan | tasks: plan.tasks ++ new_specs, verifier_covers: worker_keys}
  end

  def reconstruct_plan(run, tasks) do
    meta = run.meta || %{}
    worker_tasks = Enum.reject(tasks, &(&1.assignee_key == "verifier"))

    specs =
      Enum.map(worker_tasks, fn t ->
        %{
          key: t.key,
          agent: t.assignee_key,
          role: "WORKER",
          title: t.title,
          owns: List.wrap(t.owns || []),
          must_not_touch: List.wrap(t.must_not_touch || []),
          done: t.done_criteria || "",
          depends_on: List.wrap(t.depends_on || [])
        }
      end)

    %Plan{
      swarm_name: run.title || "Resumed swarm",
      goal: get_in(meta, ["goal"]) || run.prompt,
      done_looks_like: get_in(meta, ["done_looks_like"]) || "",
      tasks: specs,
      verifier_covers: Enum.map(worker_tasks, & &1.key)
    }
  end

  def restore_followup_backup(%{followup_backup: backup} = state) when is_map(backup) do
    tasks =
      Enum.reduce(backup, state.tasks, fn {key, prev_task}, acc ->
        attrs = %{
          status: prev_task.status,
          result_seq: prev_task.result_seq,
          verify_attempts: prev_task.verify_attempts,
          depends_on: prev_task.depends_on,
          meta: prev_task.meta
        }

        case Map.get(acc, key) do
          nil ->
            acc

          current ->
            case Runs.update_task(current, attrs) do
              {:ok, restored} -> Map.put(acc, key, restored)
              _ -> acc
            end
        end
      end)

    verifier_covers =
      tasks
      |> Map.values()
      |> Enum.reject(&(&1.assignee_key == "verifier"))
      |> Enum.map(& &1.key)

    plan = if state.plan, do: %{state.plan | verifier_covers: verifier_covers}, else: state.plan
    %{state | tasks: tasks, plan: plan}
  end

  def restore_followup_backup(state), do: state
end
