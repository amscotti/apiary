defmodule Apiary.Swarm.Turn do
  @moduledoc """
  Parses the model's turn output. A model that ignores the contract still gets
  its prose posted; routing defaults are conservative and visible.
  """

  @statuses ["in_progress", "done", "blocked"]

  @type status :: :in_progress | :done | :blocked | nil
  @type kind ::
          :task
          | :question
          | :answer
          | :proposal
          | :critique
          | :status
          | :verify
          | :summary

  @type t :: %{
          say: String.t(),
          to: [String.t()],
          kind: kind(),
          task: String.t() | nil,
          status: status(),
          search: String.t() | nil,
          searches: [String.t()],
          verdicts: %{optional(String.t()) => String.t()},
          verdict: String.t() | nil,
          parsed: boolean()
        }

  @spec parse(String.t()) :: t()
  def parse(text) when is_binary(text) do
    case decode(text) do
      {:ok, map} ->
        raw_say = if is_binary(map["say"]), do: map["say"], else: ""

        searches =
          (clean_queries(map["search"]) ++
             clean_queries(dsml_searches(text)) ++
             clean_queries(dsml_searches(raw_say)))
          |> Enum.uniq()

        say_text = say(map, text)

        %{
          say: say_text,
          to: normalize_to(map["to"] || map["recipients"]),
          kind: kind(map["kind"]),
          task: normalize_key(map["task"] || map["task_key"]),
          status: infer_status(map["status"], say_text, searches),
          search: List.first(searches),
          searches: searches,
          verdicts: verdicts(map["verdicts"]),
          verdict: verdict(map["verdict"]),
          parsed: true
        }

      :error ->
        recovered = recover_map(text)

        searches =
          if recovered do
            (clean_queries(recovered["search"]) ++ clean_queries(dsml_searches(text)))
            |> Enum.uniq()
          else
            clean_queries(dsml_searches(text))
          end

        if recovered &&
             (recovered["say"] != nil || recovered["search"] != nil ||
                recovered["verdicts"] != nil) do
          say_text = say(recovered, text)

          %{
            say: say_text,
            to: normalize_to(recovered["to"]),
            kind: kind(recovered["kind"]),
            task: normalize_key(recovered["task"]),
            status: infer_status(recovered["status"], say_text, searches),
            search: List.first(searches),
            searches: searches,
            verdicts: verdicts(recovered["verdicts"]),
            verdict: verdict(recovered["verdict"]),
            parsed: true
          }
        else
          %{
            say: text |> strip_tool_markup() |> String.slice(0, 32_000),
            to: [],
            kind: :proposal,
            task: nil,
            status: nil,
            search: List.first(searches),
            searches: searches,
            verdicts: %{},
            verdict: nil,
            parsed: false
          }
        end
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
        {:ok, map} when is_map(map) ->
          if turn_map?(map), do: {:ok, map}, else: nil

        _ ->
          nil
      end
    end)
  end

  defp turn_map?(map) do
    Enum.any?(
      ["say", "search", "verdicts", "kind", "status", "task", "to", "recipients"],
      &Map.has_key?(map, &1)
    )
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

  defp say(map, _fallback) do
    raw =
      case map["say"] do
        s when is_binary(s) ->
          s

        list when is_list(list) ->
          list
          |> Enum.flat_map(fn
            item when is_binary(item) -> [item]
            item when is_number(item) or is_boolean(item) -> [to_string(item)]
            _ -> []
          end)
          |> Enum.join("\n\n")

        %{} = inner ->
          cond do
            is_binary(inner["markdown"]) -> inner["markdown"]
            is_binary(inner["text"]) -> inner["text"]
            is_binary(inner["content"]) -> inner["content"]
            true -> ""
          end

        _ ->
          ""
      end

    raw
    |> strip_tool_markup()
    |> String.slice(0, 32_000)
  end

  defp strip_tool_markup(text) when is_binary(text) do
    text
    |> then(
      &Regex.replace(
        ~r/<[｜|]*DSML[｜|]*\s*calls[^>]*>.*?<\/[｜|]*DSML[｜|]*\s*calls>/is,
        &1,
        ""
      )
    )
    |> then(&Regex.replace(~r/<[^>]*invoke[^>]*>.*?<\/[^>]*invoke>/is, &1, ""))
    |> then(&Regex.replace(~r/<tool_use\b[^>]*>.*?<\/tool_use>/is, &1, ""))
    |> then(&Regex.replace(~r/<tool_use\b[^>]*\/>/is, &1, ""))
    |> then(&Regex.replace(~r/<\/?tool_use\b[^>]*>/is, &1, ""))
    |> then(&Regex.replace(~r/<search[^>]*>.*?<\/search>/is, &1, ""))
    |> then(&Regex.replace(~r/<search_results[^>]*>.*?<\/search_results>/is, &1, ""))
    |> then(&Regex.replace(~r/<\/?[｜|]+DSML[｜|]+[^>]*>/iu, &1, ""))
    |> String.trim()
  end

  defp strip_tool_markup(other), do: to_string(other)

  @doc """
  Best-effort preview of the `say` field while a JSON turn is still streaming.
  Users should watch prose, not escaped JSON.
  """
  @spec preview_text(String.t()) :: String.t()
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
    |> Enum.reject(&(&1 in [nil, ""]))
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

  defp clean_queries(nil), do: []

  defp clean_queries(value) when is_binary(value) do
    case clean_query(value) do
      nil -> []
      q -> [q]
    end
  end

  defp clean_queries(list) when is_list(list) do
    list
    |> Enum.flat_map(fn item ->
      case clean_query(item) do
        nil -> []
        q -> [q]
      end
    end)
    |> Enum.uniq()
  end

  defp clean_queries(_), do: []

  defp clean_query(query) when is_binary(query) do
    q =
      query
      |> String.trim()
      |> String.replace(~r/^[Qq]uery:\s*/, "")
      |> String.trim()
      |> String.slice(0, 128)

    down = String.downcase(q)

    cond do
      q == "" ->
        nil

      down in ["none", "null", "nil", "n/a", "na", "false", "no", "no search", "nothing"] ->
        nil

      String.starts_with?(down, [
        "none ",
        "none—",
        "none-",
        "none:",
        "n/a ",
        "no query",
        "no search"
      ]) ->
        nil

      String.contains?(down, [
        "already on-board",
        "already retrieved",
        "already bound",
        "every numeral",
        "every figure"
      ]) ->
        nil

      true ->
        q
    end
  end

  defp clean_query(_), do: nil

  defp dsml_searches(text) when is_binary(text) do
    patterns = [
      ~r/<[^>]*invoke[^>]*name=["'](?:web_)?search["'][^>]*>(.*?)<\/[^>]*invoke>/is,
      ~r/<search[^>]*>(.*?)<\/search>/is
    ]

    xml_queries =
      patterns
      |> Enum.flat_map(fn pattern -> Regex.scan(pattern, text) end)
      |> Enum.flat_map(fn [_, body] -> extract_dsml_body(body) end)

    (xml_queries ++ tool_use_searches(text))
    |> Enum.uniq()
  end

  defp tool_use_searches(text) do
    paired =
      Regex.scan(
        ~r/<tool_use\b([^>]*)name=["'](?:web_)?search["']([^>]*)>(.*?)<\/tool_use>/is,
        text
      )
      |> Enum.flat_map(fn [_, pre, post, inner] ->
        extract_tool_use_queries(pre <> " " <> post, inner)
      end)

    self_closing =
      Regex.scan(
        ~r/<tool_use\b([^>]*name=["'](?:web_)?search["'][^>]*)\/>/is,
        text
      )
      |> Enum.flat_map(fn [_, attrs] -> extract_tool_use_queries(attrs, "") end)

    paired ++ self_closing
  end

  defp extract_tool_use_queries(attrs, inner) do
    inner = String.trim(inner)

    raw_input =
      case Regex.run(~r/\binput=(["'])(.*)\1\s*$/s, String.trim(attrs)) do
        [_, _, payload] ->
          payload

        _ ->
          case Regex.run(~r/\binput=["']?(\{.*\})/s, attrs) do
            [_, payload] -> payload
            _ -> inner
          end
      end
      |> String.replace("&quot;", "\"")
      |> String.replace("&#39;", "'")
      |> String.replace("&amp;", "&")
      |> String.trim()

    cond do
      raw_input == "" ->
        []

      match?({:ok, _}, Apiary.Swarm.Plan.extract_json_object(raw_input)) ->
        {:ok, map} = Apiary.Swarm.Plan.extract_json_object(raw_input)

        (map["queries"] || map["search"] || map["query"] || map["q"])
        |> List.wrap()
        |> Enum.flat_map(&extract_query_item/1)

      true ->
        extract_queries_from_chunk(raw_input)
    end
  end

  defp extract_dsml_body(body) when is_binary(body) do
    body = String.trim(body)

    chunks =
      case Regex.scan(~r/<[^>]*parameter[^>]*>(.*?)<\/[^>]*parameter>/is, body) do
        [] -> [body]
        matches -> Enum.map(matches, fn [_, inner] -> inner end)
      end

    Enum.flat_map(chunks, &extract_queries_from_chunk/1)
  end

  defp extract_queries_from_chunk(chunk) do
    chunk = String.trim(chunk)

    case Jason.decode(chunk) do
      {:ok, list} when is_list(list) ->
        Enum.flat_map(list, &extract_query_item/1)

      {:ok, map} when is_map(map) ->
        (map["queries"] || map["search"] || map["query"] || map["q"])
        |> List.wrap()
        |> Enum.flat_map(&extract_query_item/1)

      _ ->
        case Regex.scan(~r/"query"\s*:\s*"((?:[^"\\]|\\.)*)"/s, chunk) do
          [_ | _] = matches ->
            Enum.map(matches, fn [_, q] -> unescape(q) end)

          [] ->
            chunk
            |> then(&Regex.replace(~r/<[^>]+>/, &1, "\n"))
            |> String.split("\n")
            |> Enum.map(&String.trim/1)
            |> Enum.reject(fn line ->
              line == "" or String.starts_with?(line, "{") or String.starts_with?(line, "[")
            end)
        end
    end
  end

  defp extract_query_item(item) when is_binary(item), do: [item]

  defp extract_query_item(item) when is_map(item) do
    case item["query"] || item["q"] || item["search"] do
      val when is_binary(val) -> [val]
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  defp extract_query_item(_), do: []

  defp recover_map(text) do
    map = %{}

    map =
      case extract_field(text, "say") do
        nil -> map
        value -> Map.put(map, "say", value)
      end

    map =
      case extract_search_field(text) do
        nil -> map
        value -> Map.put(map, "search", value)
      end

    map =
      case extract_field(text, "status") do
        nil -> map
        value -> Map.put(map, "status", value)
      end

    map =
      case extract_field(text, "kind") do
        nil -> map
        value -> Map.put(map, "kind", value)
      end

    map =
      case extract_field(text, "task") do
        nil -> map
        value -> Map.put(map, "task", value)
      end

    map =
      case extract_to_field(text) do
        nil -> map
        value -> Map.put(map, "to", value)
      end

    map =
      case extract_verdicts_field(text) do
        nil -> map
        value -> Map.put(map, "verdicts", value)
      end

    if map_size(map) == 0, do: nil, else: map
  end

  defp extract_to_field(text) do
    case Regex.run(~r/"to"\s*:\s*(\[[^\]]*\])/s, text) do
      [_, raw_array] ->
        case Jason.decode(raw_array) do
          {:ok, list} when is_list(list) -> list
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp extract_verdicts_field(text) do
    case Regex.run(~r/"verdicts"\s*:\s*\{([^}]*)/s, text) do
      [_, inner] ->
        pairs =
          Regex.scan(~r/"([a-z0-9_-]+)"\s*:\s*(true|false|"[^"]*")/i, inner)
          |> Enum.reduce(%{}, fn
            [_, k, "true"], acc -> Map.put(acc, k, true)
            [_, k, "false"], acc -> Map.put(acc, k, false)
            [_, k, quoted], acc -> Map.put(acc, k, String.trim(quoted, "\""))
          end)

        if map_size(pairs) > 0, do: pairs, else: nil

      _ ->
        nil
    end
  end

  defp extract_search_field(text) do
    case extract_field(text, "search") do
      nil ->
        case Regex.run(~r/"search"\s*:\s*(\[[^\]]*\])/s, text) do
          [_, raw_array] ->
            case Jason.decode(raw_array) do
              {:ok, list} when is_list(list) -> list
              _ -> nil
            end

          _ ->
            nil
        end

      val ->
        val
    end
  end

  defp extract_field(text, field) do
    pattern = ~r/"#{field}"\s*:\s*"((?:[^"\\]|\\.)*)"/s

    case Regex.run(pattern, text) do
      [_, raw] ->
        unescape(raw)

      _ ->
        if field == "say" do
          extract_truncated_say(text)
        else
          nil
        end
    end
  end

  defp extract_truncated_say(text) do
    case Regex.run(~r/"say"\s*:\s*"(.*)$/s, text) do
      [_, raw] ->
        raw
        |> String.replace(~r/"\s*,?\s*"(to|kind|task|status|search|verdicts)".*$/s, "")
        |> String.trim_trailing("}")
        |> String.trim_trailing("\"")
        |> unescape_preview()
        |> String.trim()
        |> case do
          "" -> nil
          s -> String.slice(s, 0, 32_000)
        end

      _ ->
        nil
    end
  end

  defp infer_status(raw_status, say_text, searches) do
    case status(raw_status) do
      nil ->
        head = say_text |> to_string() |> String.slice(0, 600)

        if searches == [] and
             Regex.match?(
               ~r/(\*\*status\s*:\s*done\*\*|\bstatus\s*:\s*done\b|\bstatus\s*=\s*done\b)/i,
               head
             ) do
          :done
        else
          nil
        end

      parsed ->
        parsed
    end
  end

  defp unescape(raw) do
    case Jason.decode("\"#{raw}\"") do
      {:ok, value} -> value
      _ -> raw |> String.replace("\\n", "\n") |> String.replace("\\\"", "\"")
    end
  end

  defp verdicts(nil), do: %{}

  defp verdicts(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {normalize_key(k), normalize_verdict(v)} end)

  defp verdicts(_), do: %{}

  defp verdict(nil), do: nil
  defp verdict(value), do: normalize_verdict(value)

  defp normalize_verdict(true), do: "pass"
  defp normalize_verdict(false), do: "fail"

  defp normalize_verdict(v) when is_binary(v) do
    clean = v |> String.downcase() |> String.trim()

    cond do
      clean == "pass" -> "pass"
      String.starts_with?(clean, "pass") and not String.contains?(clean, "fail") -> "pass"
      String.starts_with?(clean, "fail") -> "fail"
      true -> clean
    end
  end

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
