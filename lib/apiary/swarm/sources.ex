defmodule Apiary.Swarm.Sources do
  @moduledoc "Run-wide source index, independent of the board and prompt windows."

  import Ecto.Query

  alias Apiary.{Repo, Search}
  alias Apiary.Runs.Message

  @spec markdown(pos_integer()) :: String.t()
  def markdown(run_id) do
    entries =
      from(m in Message,
        where: m.run_id == ^run_id and m.kind == :search,
        order_by: [asc: m.seq],
        select: {m.sender_key, m.meta}
      )
      |> Repo.all()
      |> Enum.flat_map(&results/1)

    agents = Enum.group_by(entries, fn {result, _} -> Search.source_key(result) end, &elem(&1, 1))

    lines =
      entries
      |> Enum.uniq_by(fn {result, _} -> Search.source_key(result) end)
      |> Enum.map_join("\n", fn {result, _} ->
        handles =
          agents
          |> Map.fetch!(Search.source_key(result))
          |> Enum.uniq()
          |> Enum.map_join(", ", &"@#{&1}")

        "- [#{Search.citation_id(result)}] #{link(result)} — #{handles}"
      end)

    if lines == "", do: "", else: "## Sources\n\n" <> lines
  end

  defp results({agent, %{"results" => results}}) when is_list(results) do
    for %{} = r <- results,
        url = text(r["url"]),
        title = text(r["title"]),
        url != "" or title != "" do
      {%{url: url, title: title, snippet: r["snippet"], summary: r["summary"]}, agent}
    end
  end

  defp results(_), do: []

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_), do: ""

  defp link(%{title: title, url: url}) do
    label =
      if title == "" do
        "Untitled source"
      else
        title
        |> String.replace(~r/\s+/u, " ")
        |> String.replace(["[", "<"], "(")
        |> String.replace(["]", ">"], ")")
      end

    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        href = URI.encode(url, &(&1 == ?% or (URI.char_unescaped?(&1) and &1 not in ~c"()*[]")))
        "[#{label}](#{href})"

      _ ->
        label
    end
  end
end
