defmodule Apiary.Swarm.Synthesis do
  @moduledoc "Build and validate a final report, retrying incomplete output once."
  require Logger
  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.LLM.Request
  alias Apiary.Swarm.{Budget, Prompts, Sources, Verification}

  def generate(run, tasks) do
    pinned_seqs =
      tasks
      |> Enum.map(& &1.result_seq)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    pinned = Runs.get_messages_by_seqs(run.id, pinned_seqs)
    recent = Runs.list_messages(run.id, 60)
    board = (pinned ++ recent) |> Enum.uniq_by(& &1.seq) |> Enum.sort_by(& &1.seq)
    request = Request.new(:summary, run.model, Prompts.summary_messages(run, tasks, board))

    case attempt(run, request) do
      {:error, reason} when reason in [:incomplete, :incomplete_stream, :empty_stream] ->
        Board.append(run.public_id, "orchestra", %{
          kind: :status,
          body: "Incomplete report. Retry 1/1: requesting a shorter synthesis."
        })

        hint = %{
          role: "user",
          content:
            "The previous report was incomplete. Return a concise, complete Markdown report in under 1,500 words. Preserve key evidence and citations."
        }

        attempt(run, %{request | messages: request.messages ++ [hint]})

      result ->
        result
    end
  end

  defp attempt(run, request) do
    with {:ok, result} <- Budget.complete(run, request) do
      body = extract_summary_markdown(result.text)

      if Map.get(result, :finish_reason) in [nil, "stop"] and body != "" do
        {:ok, body}
      else
        {:error, :incomplete}
      end
    end
  end

  def publish(run, tasks, result) do
    {body, source} = report(run, tasks, result)

    post_body =
      if String.length(body) > 60_000 do
        String.slice(body, 0, 59_800) <>
          "\n\n*(Truncated for the board log — see `report.md` for the complete report.)*"
      else
        body
      end

    revision = Artifacts.revision(run) + 1

    metadata = %{
      "report_revision" => revision,
      "report_source" => source,
      "report_preview" => post_body != body
    }

    posted =
      Board.append(run.public_id, "orchestra", %{
        kind: :summary,
        body: post_body,
        to: [],
        meta: metadata
      })

    saved =
      try do
        Artifacts.write_report(run, body)
        true
      rescue
        e ->
          Logger.warning("failed writing report.md for #{run.public_id}: #{Exception.message(e)}")

          false
      end

    if not saved and (not match?({:ok, _}, posted) or post_body != body) do
      {:error, "Could not save the full report. Check artifact directory permissions."}
    else
      meta =
        (run.meta || %{})
        |> Map.merge(metadata)
        |> Map.delete("report_retained")
        |> Map.put("report_saved", saved)
        |> Map.put(
          "report_seq",
          case posted do
            {:ok, payload} -> payload.seq
            _ -> nil
          end
        )

      {:ok, meta}
    end
  end

  defp report(run, tasks, result) do
    {body, source} =
      case result do
        {:ok, markdown} ->
          {markdown, if(run.mode == :demo, do: "scripted", else: "synthesized")}

        {:error, _reason} ->
          assembled =
            Artifacts.compile_deliverables_report(run, tasks, Runs.list_messages(run.id, 100))

          {"> **Assembled report:** Final synthesis was unavailable or incomplete. These are the recorded worker deliverables.\n\n" <>
             assembled, "assembled"}
      end

    notes =
      tasks
      |> Enum.sort_by(& &1.id)
      |> Enum.flat_map(fn task ->
        case Verification.outcome(task) do
          :verified ->
            []

          :not_applicable ->
            []

          status ->
            label = if status == :unverified, do: "Unverified", else: "Accepted with caveats"

            reason =
              (task.meta || %{})["verifier_caveat"] || "No verified deliverable (#{task.status})."

            ["> **#{label} — #{task.title}:** #{reason}"]
        end
      end)

    markdown =
      ([body | notes] ++ [Sources.markdown(run.id)])
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    {markdown, source}
  end

  defp extract_summary_markdown(text) when is_binary(text) do
    trimmed =
      text
      |> String.trim()
      |> strip_outer_fence()

    if String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "```json") do
      parsed = Apiary.Swarm.Turn.parse(trimmed)

      body =
        if parsed.parsed and is_binary(parsed.say) and parsed.say != "",
          do: parsed.say,
          else: trimmed

      String.trim(body)
    else
      trimmed
    end
  end

  defp extract_summary_markdown(_), do: ""

  defp strip_outer_fence(text) do
    case Regex.run(~r/\A```[a-zA-Z0-9_-]*\r?\n(.*?)\r?\n```\z/s, text) do
      [_, inner] -> String.trim(inner)
      _ -> text
    end
  end
end
