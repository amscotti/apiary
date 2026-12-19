defmodule Apiary.Artifacts do
  @moduledoc """
  Run-scoped deliverables stored as files under `priv/artifacts/<public_id>/`.
  The board stays the source of truth; artifacts are convenience copies of the
  final synthesis so a finished run can be downloaded as markdown.
  """

  alias Apiary.Runs

  def dir(public_id) do
    Path.join([artifacts_root(), public_id])
  end

  defp artifacts_root do
    Application.get_env(:apiary, :artifacts_root) ||
      Application.app_dir(:apiary, "priv/artifacts")
  end

  def has_deliverables?(%Runs.Run{} = run) do
    tasks = Runs.list_tasks(run.id)

    any_task_deliverable? =
      Enum.any?(tasks, fn t ->
        t.assignee_key != "verifier" and not is_nil(t.result_seq)
      end)

    if any_task_deliverable? do
      true
    else
      run.id
      |> Runs.list_messages(200)
      |> Enum.any?(fn m ->
        m.kind == :summary and m.sender_key == "orchestra" and
          not String.starts_with?(to_string(m.body), "Run complete. Tasks:") and
          String.trim(to_string(m.body)) != ""
      end)
    end
  end

  def ensure!(run) do
    case list(run) do
      [] ->
        case draft_report(run) do
          nil -> []
          body -> write_report(run, body)
        end

      existing ->
        existing
    end
  end

  def list(run) do
    path = dir(run.public_id)

    case File.ls(path) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".md"))
        |> Enum.flat_map(fn name ->
          full = Path.join(path, name)

          case File.stat(full) do
            {:ok, %{size: size}} -> [%{name: name, path: full, size: size}]
            {:error, _} -> []
          end
        end)
        |> Enum.sort_by(& &1.name)

      {:error, _reason} ->
        []
    end
  end

  def read(run, name) do
    if name == "report.md" and get_in(run.meta || %{}, ["report_saved"]) == false do
      # A previous file may still exist after an unsuccessful replacement.
      {:error, :not_found}
    else
      read_file(run, name)
    end
  end

  defp read_file(run, name) do
    if valid_filename?(name) do
      case File.read(Path.join(dir(run.public_id), name)) do
        {:ok, body} -> {:ok, body}
        {:error, :enoent} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_name}
    end
  end

  def revision(run) do
    (run.meta || %{})["report_revision"] ||
      if(File.regular?(Path.join(dir(run.public_id), "report.md")), do: 1, else: 0)
  end

  def latest(run) do
    case read(run, "report.md") do
      {:ok, body} when body != "" ->
        {:ok, body}

      _ ->
        case draft_report(run) do
          body when is_binary(body) and body != "" -> {:ok, body}
          _ -> :not_ready
        end
    end
  end

  defp valid_filename?(name) do
    is_binary(name) and name != "" and name not in [".", ".."] and
      Path.basename(name) == name and not String.contains?(name, ["/", "\\", "\0"])
  end

  def write_report(run, body) do
    path = dir(run.public_id)
    File.mkdir_p!(path)
    file = Path.join(path, "report.md")
    version = revision(run)

    if version > 0 do
      case latest(run) do
        {:ok, previous} -> File.write!(Path.join(path, "report-v#{version}.md"), previous)
        :not_ready -> :ok
      end
    end

    temporary = file <> ".tmp"

    try do
      File.write!(temporary, body)
      File.rename!(temporary, file)
    after
      File.rm(temporary)
    end

    [%{name: "report.md", path: file, size: byte_size(body)}]
  end

  def compile_deliverables_report(run, tasks, messages) do
    goal = get_in(run.meta || %{}, ["goal"]) || run.prompt

    worker_tasks =
      tasks
      |> Enum.reject(&(&1.assignee_key == "verifier"))
      |> Enum.sort_by(& &1.id)

    base_by_seq = Map.new(messages, &{&1.seq, &1})

    missing_seqs =
      worker_tasks
      |> Enum.map(& &1.result_seq)
      |> Enum.reject(&(is_nil(&1) or Map.has_key?(base_by_seq, &1)))
      |> Enum.uniq()

    extra_pinned =
      if missing_seqs == [] or is_nil(Map.get(run, :id)) do
        []
      else
        Runs.get_messages_by_seqs(run.id, missing_seqs)
      end

    by_seq = Enum.reduce(extra_pinned, base_by_seq, &Map.put(&2, &1.seq, &1))
    task_counts_by_agent = Enum.frequencies_by(worker_tasks, & &1.assignee_key)

    sections =
      Enum.map(worker_tasks, fn task ->
        sole_task_for_agent? = Map.get(task_counts_by_agent, task.assignee_key, 0) == 1

        deliverable =
          (task.result_seq && Map.get(by_seq, task.result_seq)) ||
            messages
            |> Enum.reverse()
            |> Enum.find(fn m ->
              m.task_key == task.key and m.kind in [:answer, :proposal, :critique]
            end) ||
            if(sole_task_for_agent?,
              do:
                messages
                |> Enum.reverse()
                |> Enum.find(fn m ->
                  m.sender_key == task.assignee_key and m.kind in [:answer, :proposal, :critique]
                end)
            )

        body =
          if deliverable && String.trim(to_string(deliverable.body)) != "" do
            deliverable.body
          else
            "_No deliverable recorded for this task._"
          end

        caveat =
          if get_in(task.meta || %{}, ["verified_with_caveats"]) do
            note =
              get_in(task.meta || %{}, ["verifier_caveat"]) || "Completed with verifier caveats."

            "\n\n> **Verification note:** #{note}"
          else
            ""
          end

        "## #{task.title}\n\n#{body}#{caveat}"
      end)

    verify_msg =
      messages
      |> Enum.reverse()
      |> Enum.find(&(&1.kind == :verify and &1.sender_key == "verifier"))

    verify_section =
      if verify_msg do
        "\n\n---\n\n## Verification Summary\n\n#{verify_msg.body}"
      else
        ""
      end

    body_text =
      case sections do
        [] -> "_No worker deliverables recorded._"
        list -> Enum.join(list, "\n\n")
      end

    """
    # #{run.title || "Research Deliverable"}

    > **Goal:** #{goal}

    #{body_text}#{verify_section}
    """
    |> String.trim()
  end

  # A revision's board copy can be outside the recent window. Never archive
  # the incoming summary as the previous revision when the file is absent.
  def draft_report(%{meta: %{"report_preview" => true}}), do: nil

  def draft_report(%{meta: %{"report_seq" => seq}} = run) when is_integer(seq) do
    case Runs.get_message_by_seq(run.id, seq) do
      %{kind: :summary, sender_key: "orchestra", body: body} -> body
      _ -> nil
    end
  end

  def draft_report(run) do
    messages = Runs.list_messages(run.id, 200)

    summary =
      messages
      |> Enum.reverse()
      |> Enum.find(fn m ->
        m.kind == :summary and m.sender_key == "orchestra" and
          not String.starts_with?(to_string(m.body), "Run complete. Tasks:")
      end)

    cond do
      summary && String.trim(to_string(summary.body)) != "" ->
        summary.body

      has_deliverables?(run) ->
        compile_deliverables_report(run, Runs.list_tasks(run.id), messages)

      true ->
        nil
    end
  end
end
