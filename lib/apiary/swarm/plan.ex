defmodule Apiary.Swarm.Plan do
  @moduledoc """
  The coordinator's decomposition, validated before a single agent starts.
  A plan that does not divide cleanly is rejected with reasons the UI can show.
  """

  defstruct [:swarm_name, :goal, :done_looks_like, :tasks, :verifier_covers]

  @max_tasks 6
  @key_re ~r/^[a-z][a-z0-9-]{1,23}$/

  def parse(text, max_agents \\ 6) do
    with {:ok, json} <- extract_json(text),
         {:ok, tasks} <- fetch_tasks(json),
         {:ok, tasks} <- normalize_tasks(tasks, min(max_agents, @max_tasks)),
         :ok <- validate_keys(tasks),
         :ok <- validate_deps(tasks) do
      {verifier_tasks, worker_tasks} = Enum.split_with(tasks, &(&1.agent == "verifier"))
      worker_tasks = ensure_synthesis_owner(worker_tasks)

      # Every worker task must be judged; a model that omits one does not get to
      # leave it unverified forever. Order follows the plan, not the model's list.
      covers = Enum.map(worker_tasks, & &1.key)

      verify_task =
        case verifier_tasks do
          [task | _] ->
            %{
              task
              | owns: ["verdict", "evidence check"],
                must_not_touch: ["rewriting the work"],
                depends_on: covers
            }

          [] ->
            synthetic_verifier_task(covers)
        end

      if worker_tasks == [] do
        {:error, ["plan has no worker tasks"]}
      else
        {:ok,
         %__MODULE__{
           swarm_name: clean(json["swarm_name"], "Untitled swarm", 48),
           goal: clean(json["goal"], "", 400),
           done_looks_like: clean(json["done_looks_like"], "", 400),
           tasks: worker_tasks,
           verifier_covers:
             Enum.filter(covers, &(&1 in Enum.map(worker_tasks, fn t -> t.key end)))
         }, verify_task}
      end
    end
  end

  defp extract_json(text) do
    trimmed = String.trim(text)

    stripped =
      ~r/^```(?:json)?\s*/m
      |> Regex.replace(trimmed, "")
      |> then(&Regex.replace(~r/```\s*$/m, &1, ""))
      |> String.trim()

    candidates = Enum.uniq([stripped, slice_object(stripped), trimmed])

    Enum.find_value(candidates, {:error, ["no JSON object found"]}, fn candidate ->
      case Jason.decode(String.trim(candidate)) do
        {:ok, map} when is_map(map) -> {:ok, map}
        _ -> nil
      end
    end)
  end

  defp slice_object(text) do
    with {first, _} <- :binary.match(text, "{"),
         [_ | _] = matches <- :binary.matches(text, "}") do
      {last, _} = List.last(matches)
      binary_part(text, first, last - first + 1)
    else
      _ -> text
    end
  end

  defp fetch_tasks(json) do
    case json["tasks"] do
      list when is_list(list) and list != [] -> {:ok, list}
      _ -> {:error, ["missing tasks"]}
    end
  end

  defp normalize_tasks(tasks, max) do
    if length(tasks) > max do
      {:error, ["plan has #{length(tasks)} tasks; the cap is #{max}"]}
    else
      normalized =
        tasks
        |> Enum.map(&normalize_task/1)
        |> Enum.reject(&is_nil/1)

      if normalized == [] do
        {:error, ["no usable tasks"]}
      else
        {:ok, normalized}
      end
    end
  end

  defp normalize_task(task) when is_map(task) do
    key = normalize_key(task["key"] || slug(task["title"]))
    agent = normalize_key(task["agent"] || task["assignee"] || key)

    if key == "" or agent == "" do
      nil
    else
      %{
        key: key,
        agent: agent,
        role: clean(task["role"], "WORKER", 16) |> String.upcase(),
        title: clean(task["title"], key, 80),
        owns: string_list(task["owns"]),
        must_not_touch: string_list(task["must_not_touch"]),
        done: clean(task["done"] || task["done_criteria"], "", 300),
        depends_on:
          task["depends_on"]
          |> List.wrap()
          |> Enum.map(&normalize_key/1)
          |> Enum.reject(&(&1 == ""))
      }
    end
  end

  defp normalize_task(_), do: nil

  defp validate_keys(tasks) do
    keys = Enum.map(tasks, & &1.key)
    dupes = keys -- Enum.uniq(keys)
    bad = Enum.reject(keys, &Regex.match?(@key_re, &1))

    cond do
      dupes != [] -> {:error, ["duplicate task keys: #{Enum.join(Enum.uniq(dupes), ", ")}"]}
      bad != [] -> {:error, ["invalid task keys: #{Enum.join(bad, ", ")}"]}
      true -> :ok
    end
  end

  defp validate_deps(tasks) do
    keys = MapSet.new(Enum.map(tasks, & &1.key))

    missing =
      tasks
      |> Enum.flat_map(fn t -> Enum.map(t.depends_on, &{t.key, &1}) end)
      |> Enum.reject(fn {_k, dep} -> MapSet.member?(keys, dep) end)

    if missing == [] do
      :ok
    else
      {:error, Enum.map(missing, fn {k, dep} -> "task #{k} depends on unknown #{dep}" end)}
    end
  end

  defp synthetic_verifier_task(covers) do
    %{
      key: "verify",
      agent: "verifier",
      role: "VERIFY",
      title: "Verify the work",
      owns: ["verdict", "evidence check"],
      must_not_touch: ["rewriting the work"],
      done: "One verdict per task, each with a concrete reason.",
      depends_on: covers
    }
  end

  defp ensure_synthesis_owner([]), do: []

  defp ensure_synthesis_owner(worker_tasks) do
    ranking_re = ~r/\b(final\s+rank|ranking|recommendation)\b/i

    all_forbid_ranking? =
      Enum.all?(worker_tasks, fn t ->
        Enum.any?(t.must_not_touch, &Regex.match?(ranking_re, &1))
      end)

    any_owns_ranking? =
      Enum.any?(worker_tasks, fn t ->
        Enum.any?(t.owns, &Regex.match?(ranking_re, &1))
      end)

    if all_forbid_ranking? and not any_owns_ranking? do
      {init, [last]} = Enum.split(worker_tasks, length(worker_tasks) - 1)

      updated_last = %{
        last
        | owns: Enum.uniq(last.owns ++ ["final synthesis and ranked recommendation"]),
          must_not_touch: Enum.reject(last.must_not_touch, &Regex.match?(ranking_re, &1))
      }

      init ++ [updated_last]
    else
      worker_tasks
    end
  end

  defp normalize_key(nil), do: ""

  defp normalize_key(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.trim_leading("@")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9-]/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
    |> String.slice(0, 24)
  end

  defp normalize_key(_), do: ""

  defp slug(nil), do: ""

  defp slug(title),
    do:
      title
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

  defp clean(nil, default, _max), do: default

  defp clean(value, _default, max),
    do: value |> to_string() |> String.slice(0, max) |> String.trim()

  defp string_list(nil), do: []
  defp string_list(value) when is_binary(value), do: [String.slice(value, 0, 120)]

  defp string_list(list) when is_list(list),
    do: Enum.map(list, &(to_string(&1) |> String.slice(0, 120)))

  defp string_list(_), do: []
end
