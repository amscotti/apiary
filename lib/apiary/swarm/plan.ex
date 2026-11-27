defmodule Apiary.Swarm.Plan do
  @moduledoc """
  The coordinator's decomposition, validated before a single agent starts.
  A plan that does not divide cleanly is rejected with reasons the UI can show.
  """

  defstruct [:swarm_name, :goal, :done_looks_like, :tasks, :verifier_covers]

  @type task_spec :: %{
          key: String.t(),
          agent: String.t(),
          role: String.t(),
          title: String.t(),
          owns: [String.t()],
          must_not_touch: [String.t()],
          done: String.t(),
          depends_on: [String.t()]
        }

  @type t :: %__MODULE__{
          swarm_name: String.t(),
          goal: String.t(),
          done_looks_like: String.t(),
          tasks: [task_spec()],
          verifier_covers: [String.t()]
        }

  @max_tasks 6
  @key_re ~r/^[a-z][a-z0-9-]{1,23}$/
  @reserved_agents ["you", "orchestra", "coordinator", "system", "all", "board"]
  @reserved_keys ["you", "orchestra"]

  @spec parse(String.t(), pos_integer()) ::
          {:ok, t(), task_spec()} | {:error, [String.t()]}
  def parse(text, max_agents \\ 6) do
    with {:ok, json} <- extract_json_object(text),
         {:ok, tasks} <- fetch_tasks(json),
         {:ok, tasks} <- normalize_tasks(tasks, min(max_agents, @max_tasks)),
         :ok <- validate_keys(tasks),
         :ok <- validate_deps(tasks) do
      {verifier_tasks, worker_tasks} = Enum.split_with(tasks, &(&1.agent == "verifier"))
      worker_tasks = ensure_synthesis_owner(worker_tasks)

      # Every worker task must be judged; a model that omits one does not get to
      # leave it unverified forever. Order follows the plan, not the model's list.
      covers = Enum.map(worker_tasks, & &1.key)
      used_keys = MapSet.new(covers)

      verify_task =
        case verifier_tasks do
          [task | _] ->
            %{
              task
              | key: unique_verifier_key(task.key, used_keys),
                owns: ["verdict", "evidence check"],
                must_not_touch: ["rewriting the work"],
                depends_on: covers
            }

          [] ->
            synthetic_verifier_task(covers, used_keys)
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
           verifier_covers: covers
         }, verify_task}
      end
    end
  end

  @doc "Extracts the first valid JSON object from model output, stripping any outer code fence."
  @spec extract_json_object(String.t()) :: {:ok, map()} | {:error, [String.t()]}
  def extract_json_object(text) when is_binary(text) do
    trimmed = String.trim(text)
    stripped = strip_code_fence(trimmed)

    candidates =
      Enum.uniq([stripped] ++ slice_balanced_objects(stripped) ++ [trimmed])

    Enum.find_value(candidates, {:error, ["no JSON object found"]}, fn candidate ->
      case Jason.decode(String.trim(candidate)) do
        {:ok, map} when is_map(map) -> {:ok, map}
        _ -> nil
      end
    end)
  end

  def extract_json_object(_), do: {:error, ["no JSON object found"]}

  defp strip_code_fence(text) do
    case Regex.run(~r/\A```[a-zA-Z0-9_-]*\r?\n(.*?)\r?\n```\z/s, text) do
      [_, inner] -> String.trim(inner)
      _ -> text
    end
  end

  defp slice_balanced_objects(text) do
    scan_objects(text, 0, byte_size(text), [])
    |> Enum.reverse()
  end

  defp scan_objects(_text, pos, len, acc) when pos >= len, do: acc

  defp scan_objects(text, pos, len, acc) do
    case :binary.match(text, "{", scope: {pos, len - pos}) do
      {start_idx, _} ->
        case find_matching_brace(text, start_idx + 1, len, 1, false, false) do
          {:ok, end_idx} ->
            slice = binary_part(text, start_idx, end_idx - start_idx + 1)
            scan_objects(text, end_idx + 1, len, [slice | acc])

          :error ->
            acc
        end

      :nomatch ->
        acc
    end
  end

  defp find_matching_brace(_text, pos, len, _depth, _in_str, _esc) when pos >= len, do: :error

  defp find_matching_brace(text, pos, len, depth, in_str, esc) do
    byte = :binary.at(text, pos)

    cond do
      esc ->
        find_matching_brace(text, pos + 1, len, depth, in_str, false)

      in_str and byte == ?\\ ->
        find_matching_brace(text, pos + 1, len, depth, true, true)

      in_str and byte == ?" ->
        find_matching_brace(text, pos + 1, len, depth, false, false)

      in_str ->
        find_matching_brace(text, pos + 1, len, depth, true, false)

      byte == ?" ->
        find_matching_brace(text, pos + 1, len, depth, true, false)

      byte == ?{ ->
        find_matching_brace(text, pos + 1, len, depth + 1, false, false)

      byte == ?} and depth == 1 ->
        {:ok, pos}

      byte == ?} ->
        find_matching_brace(text, pos + 1, len, depth - 1, false, false)

      true ->
        find_matching_brace(text, pos + 1, len, depth, false, false)
    end
  end

  defp fetch_tasks(json) do
    case json["tasks"] do
      list when is_list(list) and list != [] -> {:ok, list}
      _ -> {:error, ["missing tasks"]}
    end
  end

  defp normalize_tasks(tasks, max) do
    normalized =
      tasks
      |> Enum.map(&normalize_task/1)
      |> Enum.reject(&is_nil/1)

    worker_count = Enum.count(normalized, &(&1.agent != "verifier"))

    cond do
      normalized == [] ->
        {:error, ["no usable tasks"]}

      worker_count > max ->
        {:error, ["plan has #{worker_count} worker tasks; the cap is #{max}"]}

      true ->
        {:ok, normalized}
    end
  end

  defp normalize_task(task) when is_map(task) do
    key = normalize_key(task["key"] || slug(task["title"]))
    raw_agent = normalize_key(task["agent"] || task["assignee"] || key)

    agent =
      if raw_agent in @reserved_agents do
        if key != "" and key not in @reserved_agents, do: key, else: "worker"
      else
        raw_agent
      end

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
        depends_on: normalize_deps(task["depends_on"])
      }
    end
  end

  defp normalize_task(_), do: nil

  defp normalize_deps(deps) do
    deps
    |> List.wrap()
    |> Enum.flat_map(fn item ->
      if is_binary(item), do: String.split(item, [",", ";"]), else: [to_string(item)]
    end)
    |> Enum.map(&normalize_key/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp validate_keys(tasks) do
    keys = Enum.map(tasks, & &1.key)
    dupes = keys -- Enum.uniq(keys)
    bad = Enum.reject(keys, &Regex.match?(@key_re, &1))
    reserved = Enum.filter(keys, &(&1 in @reserved_keys))

    cond do
      dupes != [] ->
        {:error, ["duplicate task keys: #{Enum.join(Enum.uniq(dupes), ", ")}"]}

      bad != [] ->
        {:error, ["invalid task keys: #{Enum.join(bad, ", ")}"]}

      reserved != [] ->
        {:error, ["reserved task keys: #{Enum.join(Enum.uniq(reserved), ", ")}"]}

      true ->
        :ok
    end
  end

  defp validate_deps(tasks) do
    keys = MapSet.new(Enum.map(tasks, & &1.key))

    missing =
      tasks
      |> Enum.flat_map(fn t -> Enum.map(t.depends_on, &{t.key, &1}) end)
      |> Enum.reject(fn {_k, dep} -> MapSet.member?(keys, dep) end)

    self_deps =
      tasks
      |> Enum.filter(fn t -> t.key in t.depends_on end)
      |> Enum.map(& &1.key)

    cond do
      missing != [] ->
        {:error, Enum.map(missing, fn {k, dep} -> "task #{k} depends on unknown #{dep}" end)}

      self_deps != [] ->
        {:error, Enum.map(self_deps, fn k -> "task #{k} depends on itself" end)}

      true ->
        case detect_cycle(tasks, MapSet.new()) do
          :ok ->
            :ok

          {:error, cyclic} ->
            {:error, ["dependency cycle detected involving: #{Enum.join(cyclic, ", ")}"]}
        end
    end
  end

  defp detect_cycle([], _resolved), do: :ok

  defp detect_cycle(remaining, resolved) do
    {ready, blocked} =
      Enum.split_with(remaining, fn t ->
        Enum.all?(t.depends_on, &MapSet.member?(resolved, &1))
      end)

    if ready == [] do
      {:error, Enum.map(blocked, & &1.key)}
    else
      next_resolved = Enum.reduce(ready, resolved, &MapSet.put(&2, &1.key))
      detect_cycle(blocked, next_resolved)
    end
  end

  defp unique_verifier_key(preferred, used_keys) do
    candidates = [
      preferred,
      "verify",
      "verify-work",
      "verify-2",
      "verify-3",
      "verify-4",
      "verify-5"
    ]

    Enum.find(candidates, fn k -> k != "" and not MapSet.member?(used_keys, k) end) ||
      "verify-end"
  end

  defp synthetic_verifier_task(covers, used_keys) do
    %{
      key: unique_verifier_key("verify", used_keys),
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
