defmodule Apiary.Secrets do
  @moduledoc """
  Scrubs credentials from text before it is logged, stored on the board or shown
  in the UI. Covers common key shapes and the literal API keys that are
  configured for the LLM and search providers, so providers whose keys do not
  look like `sk-...` are protected too.
  """

  @doc "Returns `term` as a redacted string, truncated to `limit` characters."
  @spec redact(term(), pos_integer()) :: String.t() | nil
  def redact(nil, _limit), do: nil

  def redact(term, limit) when is_binary(term) do
    term
    |> redact_literals()
    |> String.replace(~r/sk-[A-Za-z0-9_-]{10,}/, "sk-***")
    |> String.replace(~r/Bearer\s+\S+/i, "Bearer ***")
    |> String.slice(0, limit)
  end

  def redact(term, limit), do: term |> inspect() |> redact(limit)

  defp redact_literals(text) do
    configured_keys()
    |> Enum.reduce(text, fn key, acc -> String.replace(acc, key, "***") end)
  end

  defp configured_keys do
    llm_and_search =
      [Application.get_env(:apiary, :llm, []), Application.get_env(:apiary, :search, [])]
      |> Enum.map(&Keyword.get(&1, :api_key))

    [Application.get_env(:apiary, :api_token) | llm_and_search]
    |> Enum.filter(&(is_binary(&1) and String.length(&1) >= 8))
    |> Enum.uniq()
  end
end
