defmodule Apiary.Board.Mentions do
  @moduledoc "Mentions are routing hints, not authorization. The board re-derives them."

  @pattern ~r/(?:^|[\s(])@([a-z][a-z0-9-]{1,23})/

  def parse(nil), do: []

  def parse(body) when is_binary(body) do
    @pattern
    |> Regex.scan(body)
    |> Enum.map(fn [_, key] -> key end)
    |> Enum.uniq()
  end

  @doc "Recipients that are addressed to everyone rather than a named member."
  def broadcast?(body) do
    String.contains?(body, "@all") or String.contains?(body, "@board")
  end
end
