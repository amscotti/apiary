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
    Application.get_env(:apiary, :artifacts_root) || Path.join([File.cwd!(), "priv", "artifacts"])
  end

  def ensure!(run) do
    case list(run) do
      [] -> write_report(run, draft_report(run))
      existing -> existing
    end
  end

  def list(run) do
    path = dir(run.public_id)

    case File.ls(path) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, ".md"))
        |> Enum.map(fn name ->
          full = Path.join(path, name)
          %{name: name, path: full, size: File.stat!(full).size}
        end)
        |> Enum.sort_by(& &1.name)

      {:error, :enoent} ->
        []
    end
  end

  def read(run, name) do
    if String.contains?(name, "..") or String.contains?(name, "/") do
      {:error, :invalid_name}
    else
      case File.read(Path.join(dir(run.public_id), name)) do
        {:ok, body} -> {:ok, body}
        {:error, :enoent} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def write_report(run, body) do
    path = dir(run.public_id)
    File.mkdir_p!(path)
    file = Path.join(path, "report.md")
    File.write!(file, body)
    [%{name: "report.md", path: file, size: byte_size(body)}]
  end

  def compile_deliverables_report(run, tasks, messages) do
    by_seq = Map.new(messages, &{&1.seq, &1})
    goal = get_in(run.meta || %{}, ["goal"]) || run.prompt

    worker_tasks =
      tasks
      |> Enum.reject(&(&1.assignee_key == "verifier"))
      |> Enum.sort_by(& &1.id)

    sections =
      Enum.map(worker_tasks, fn task ->
        deliverable =
          (task.result_seq && Map.get(by_seq, task.result_seq)) ||
            messages
            |> Enum.reverse()
            |> Enum.find(fn m ->
              m.sender_key == task.assignee_key and m.kind in [:answer, :proposal, :critique]
            end)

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
      |> Enum.find(&(&1.kind == :verify))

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

  defp draft_report(run) do
    messages = Runs.list_messages(run.id, 200)

    summary =
      messages
      |> Enum.reverse()
      |> Enum.find(fn m ->
        m.kind == :summary and not String.starts_with?(to_string(m.body), "Run complete. Tasks:")
      end)

    if summary && String.trim(to_string(summary.body)) != "" do
      summary.body
    else
      compile_deliverables_report(run, Runs.list_tasks(run.id), messages)
    end
  end
end
