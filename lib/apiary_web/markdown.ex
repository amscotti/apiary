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

  defp blocks([line | rest], acc) do
    cond do
      bullet?(line) -> list_block([line | rest], [], acc)
      numbered?(line) -> numbered_block([line | rest], [], acc)
      true -> blocks(rest, ["<p>#{inline(line)}</p>" | acc])
    end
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
