defmodule Apiary.Swarm.Turn do
  @moduledoc """
  Parses the model's turn output. A model that ignores the contract still gets
  its prose posted; routing defaults are conservative and visible.
  """

  @statuses ["in_progress", "done", "blocked"]

  def parse(text) when is_binary(text) do
    case decode(text) do
      {:ok, map} ->
        %{
          say: say(map, text),
          to: normalize_to(map["to"] || map["recipients"]),
          kind: kind(map["kind"]),
          task: normalize_key(map["task"] || map["task_key"]),
          status: status(map["status"]),
          search: clean_query(map["search"]),
          verdicts: verdicts(map["verdicts"]),
          verdict: verdict(map["verdict"]),
          parsed: true
        }

      :error ->
        %{
          say: String.slice(String.trim(text), 0, 8_000),
          to: [],
          kind: :proposal,
          task: nil,
          status: nil,
          search: nil,
          verdicts: %{},
          verdict: nil,
          parsed: false
        }
    end
  end

  defp decode(text) do
    trimmed = String.trim(text)

    stripped =
      ~r/^```(?:json)?\s*/m
      |> Regex.replace(trimmed, "")
      |> then(&Regex.replace(~r/```\s*$/m, &1, ""))
      |> String.trim()

    candidates = Enum.uniq([stripped, slice_object(stripped)])

    Enum.find_value(candidates, :error, fn c ->
      case Jason.decode(String.trim(c)) do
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

  defp say(map, fallback) do
    case map["say"] do
      s when is_binary(s) and s != "" -> String.slice(s, 0, 8_000)
      _ -> String.slice(String.trim(fallback), 0, 8_000)
    end
  end

  @doc """
  Best-effort preview of the `say` field while a JSON turn is still streaming.
  Users should watch prose, not escaped JSON.
  """
  def preview_text(text) when is_binary(text) do
    case :binary.match(text, "\"say\"") do
      {pos, _} ->
        rest = binary_part(text, pos, byte_size(text) - pos)

        case Regex.run(~r/"say"\s*:\s*"/, rest, return: :index) do
          [{0, len} | _] ->
            rest
            |> binary_part(len, byte_size(rest) - len)
            |> String.replace(~r/"\s*,?\s*"(to|kind|task|status|search|verdicts)".*$/s, "")
            |> unescape_preview()

          _ ->
            rest
        end

      :nomatch ->
        text
    end
  end

  defp unescape_preview(text) do
    text
    |> String.replace("\\n", "\n")
    |> String.replace("\\t", "  ")
    |> String.replace("\\\"", "\"")
    |> String.replace("\\\\", "\\")
  end

  defp normalize_to(nil), do: []

  defp normalize_to(list) when is_list(list) do
    list
    |> Enum.map(&normalize_key/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalize_to(value) when is_binary(value), do: normalize_to([value])
  defp normalize_to(_), do: []

  defp kind(nil), do: :proposal
  defp kind(kind) when is_atom(kind), do: kind |> Atom.to_string() |> kind()

  defp kind(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "task" -> :task
      "question" -> :question
      "answer" -> :answer
      "proposal" -> :proposal
      "critique" -> :critique
      "status" -> :status
      "verify" -> :verify
      "summary" -> :summary
      _ -> :proposal
    end
  end

  defp kind(_), do: :proposal

  defp status(nil), do: nil
  defp status(value) when value in @statuses, do: String.to_atom(value)
  defp status(_), do: nil

  defp clean_query(nil), do: nil

  defp clean_query(query) when is_binary(query) do
    q = String.trim(query)
    if q == "" or String.length(q) > 128, do: nil, else: q
  end

  defp clean_query(_), do: nil

  defp verdicts(nil), do: %{}

  defp verdicts(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {normalize_key(k), normalize_verdict(v)} end)

  defp verdicts(_), do: %{}

  defp verdict(nil), do: nil
  defp verdict(value), do: normalize_verdict(value)

  defp normalize_verdict(v) when is_binary(v), do: v |> String.downcase() |> String.trim()
  defp normalize_verdict(_), do: "unknown"

  defp normalize_key(nil), do: nil

  defp normalize_key(value) when is_binary(value) do
    key =
      value
      |> String.trim()
      |> String.trim_leading("@")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9-]/, "-")
      |> String.trim("-")

    if key == "", do: nil, else: key
  end

  defp normalize_key(_), do: nil
end
