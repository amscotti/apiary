defmodule ApiaryWeb.Markdown do
  @moduledoc """
  A deliberately small markdown renderer. Everything is HTML-escaped first, then
  a fixed set of inline/list rules is applied, so agent output cannot inject
  markup or scripts. Earmark was rejected: retired, with a stored-XSS advisory.
  """

  import Phoenix.HTML, only: [html_escape: 1, safe_to_string: 1]

  def render(nil), do: ""

  def render(text) when is_binary(text) do
    text
    |> escape()
    |> String.split("\n")
    |> blocks([])
    |> Enum.reverse()
    |> Enum.join("\n")
    |> Phoenix.HTML.raw()
  end

  defp escape(text), do: text |> html_escape() |> safe_to_string()

  defp blocks([], acc), do: acc
  defp blocks(["```" <> _ | rest], acc), do: code_block(rest, [], acc)
  defp blocks(["" | rest], acc), do: blocks(rest, acc)

  defp blocks(["# " <> line | rest], acc), do: blocks(rest, ["<h3>#{inline(line)}</h3>" | acc])
  defp blocks(["## " <> line | rest], acc), do: blocks(rest, ["<h4>#{inline(line)}</h4>" | acc])
  defp blocks(["### " <> line | rest], acc), do: blocks(rest, ["<h4>#{inline(line)}</h4>" | acc])
  defp blocks(["---" | rest], acc), do: blocks(rest, ["<hr>" | acc])
  defp blocks(["***" | rest], acc), do: blocks(rest, ["<hr>" | acc])

  defp blocks([line, separator | rest], acc)
       when is_binary(line) and is_binary(separator) do
    if table_header?(line) and table_separator?(separator) do
      table_block([line, separator | rest], acc)
    else
      table_or_block(line, [separator | rest], acc)
    end
  end

  defp blocks([line | rest], acc) do
    table_or_block(line, rest, acc)
  end

  defp table_or_block(line, rest, acc) do
    cond do
      bullet?(line) -> list_block([line | rest], [], acc)
      numbered?(line) -> numbered_block([line | rest], [], acc)
      blockquote?(line) -> blockquote_block([line | rest], [], acc)
      true -> blocks(rest, ["<p>#{inline(line)}</p>" | acc])
    end
  end

  defp table_header?(line), do: String.starts_with?(String.trim(line), "|")

  defp table_separator?(line) do
    trimmed = String.trim(line)

    String.starts_with?(trimmed, "|") and
      String.contains?(trimmed, "-") and
      trimmed
      |> table_cells()
      |> then(fn cells ->
        cells != [] and
          Enum.all?(cells, fn cell ->
            stripped = Regex.replace(~r/\s+/, cell, "")
            stripped != "" and Regex.match?(~r/^:?-{1,}:?$/, stripped)
          end)
      end)
  end

  defp table_block([header, _separator | rest], acc) do
    {row_lines, remaining} = Enum.split_while(rest, &table_header?/1)
    html = table_html(header, row_lines)
    blocks(remaining, [html | acc])
  end

  defp table_html(header, rows) do
    head_cells = header |> table_cells() |> Enum.map(&"<th>#{inline(&1)}</th>") |> Enum.join()

    body_rows =
      rows
      |> Enum.map(fn row ->
        cells = row |> table_cells() |> Enum.map(&"<td>#{inline(&1)}</td>") |> Enum.join()
        "<tr>#{cells}</tr>"
      end)
      |> Enum.join()

    "<div class=\"markdown-table-wrap\"><table><thead><tr>#{head_cells}</tr></thead><tbody>#{body_rows}</tbody></table></div>"
  end

  defp table_cells(line) do
    line
    |> String.trim()
    |> String.trim_leading("|")
    |> String.trim_trailing("|")
    |> String.split("|")
    |> Enum.map(&String.trim/1)
  end

  defp code_block([], lines, acc) do
    Enum.reverse(["<pre><code>#{Enum.join(Enum.reverse(lines), "\n")}</code></pre>" | acc])
  end

  defp code_block(["```" <> _ | rest], lines, acc) do
    blocks(rest, ["<pre><code>#{Enum.join(Enum.reverse(lines), "\n")}</code></pre>" | acc])
  end

  defp code_block([line | rest], lines, acc), do: code_block(rest, [line | lines], acc)

  defp bullet?(line), do: String.starts_with?(line, "- ") or String.starts_with?(line, "* ")

  defp numbered?(line), do: Regex.match?(~r/^\d+\.\s/, line)

  defp blockquote?(line) do
    trimmed = String.trim_leading(line)
    trimmed == "&gt;" or String.starts_with?(trimmed, "&gt; ")
  end

  defp strip_blockquote_prefix(line) do
    trimmed = String.trim_leading(line)

    cond do
      String.starts_with?(trimmed, "&gt; ") -> String.replace_prefix(trimmed, "&gt; ", "")
      trimmed == "&gt;" -> ""
      true -> trimmed
    end
  end

  defp blockquote_block([line | rest], lines, acc) do
    if blockquote?(line) do
      blockquote_block(rest, [strip_blockquote_prefix(line) | lines], acc)
    else
      blocks([line | rest], [render_blockquote(lines) | acc])
    end
  end

  defp blockquote_block([], lines, acc), do: [render_blockquote(lines) | acc]

  defp render_blockquote(lines) do
    content =
      lines
      |> Enum.reverse()
      |> Enum.reject(&(&1 == ""))
      |> Enum.map_join("<br>", &inline/1)

    "<blockquote><p>#{content}</p></blockquote>"
  end

  defp list_block([line | rest], items, acc) do
    if bullet?(line) do
      list_block(rest, [String.slice(line, 2..-1//1) | items], acc)
    else
      blocks([line | rest], ["<ul>#{list_items(items)}</ul>" | acc])
    end
  end

  defp list_block([], items, acc), do: ["<ul>#{list_items(items)}</ul>" | acc]

  defp numbered_block([line | rest], items, acc) do
    if numbered?(line) do
      text = Regex.replace(~r/^\d+\.\s*/, line, "")
      numbered_block(rest, [text | items], acc)
    else
      blocks([line | rest], ["<ol>#{list_items(items)}</ol>" | acc])
    end
  end

  defp numbered_block([], items, acc), do: ["<ol>#{list_items(items)}</ol>" | acc]

  defp list_items(items) do
    items
    |> Enum.reverse()
    |> Enum.map_join("", fn item -> "<li>#{inline(item)}</li>" end)
  end

  defp inline(text) do
    text
    |> bold()
    |> italic()
    |> code()
    |> links()
  end

  defp bold(text), do: Regex.replace(~r/\*\*(.+?)\*\*/, text, "<strong>\\1</strong>")
  defp italic(text), do: Regex.replace(~r/(^|[^*])\*([^*\n]+)\*/, text, "\\1<em>\\2</em>")
  defp code(text), do: Regex.replace(~r/`([^`\n]+)`/, text, "<code>\\1</code>")

  defp links(text) do
    Regex.replace(~r/\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)/, text, fn _, label, url ->
      ~s(<a href="#{url}" target="_blank" rel="noopener noreferrer">#{label}</a>)
    end)
  end
end
