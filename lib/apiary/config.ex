defmodule Apiary.Config do
  @moduledoc """
  Strict runtime environment parsers so invalid caps or timeouts fail fast at
  boot instead of silently relaxing limits to defaults or `:infinity`.
  """

  @doc "Parses a strictly positive integer env var, returning `default` when unset or blank."
  @spec parse_pos_int!(String.t(), String.t() | nil, pos_integer()) :: pos_integer()
  def parse_pos_int!(_name, nil, default), do: default

  def parse_pos_int!(name, raw, default) when is_binary(raw) do
    case String.trim(raw) do
      "" ->
        default

      trimmed ->
        case Integer.parse(trimmed) do
          {n, ""} when n > 0 ->
            n

          _ ->
            raise ArgumentError,
                  "Invalid #{name}=#{inspect(raw)}: expected a positive integer"
        end
    end
  end

  @doc """
  Parses an optional cap env var: unset/blank/`0`/`infinity`/`unlimited` return
  `:infinity`; any positive integer returns `n`; anything else raises.
  """
  @spec parse_limit!(String.t(), String.t() | nil) :: pos_integer() | :infinity
  def parse_limit!(_name, nil), do: :infinity

  def parse_limit!(name, raw) when is_binary(raw) do
    trimmed = String.trim(raw)
    lower = String.downcase(trimmed)

    cond do
      trimmed == "" or lower in ["0", "infinity", "unlimited"] ->
        :infinity

      true ->
        case Integer.parse(trimmed) do
          {n, ""} when n > 0 ->
            n

          _ ->
            raise ArgumentError,
                  "Invalid #{name}=#{inspect(raw)}: expected a positive integer, \"infinity\", \"unlimited\", or \"0\""
        end
    end
  end
end
