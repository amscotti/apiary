defmodule Apiary.Ecto.StringList do
  @moduledoc "JSON-encoded list of strings stored in a text column (SQLite has no array type)."
  use Ecto.Type

  def type, do: :string

  def cast(value) when is_list(value) do
    if Enum.all?(value, &is_binary/1), do: {:ok, value}, else: :error
  end

  def cast(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, list} when is_list(list) -> {:ok, Enum.filter(list, &is_binary/1)}
      _ -> :error
    end
  end

  def cast(_), do: :error

  def load(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, list} when is_list(list) -> {:ok, Enum.filter(list, &is_binary/1)}
      _ -> {:ok, []}
    end
  end

  def load(_), do: {:ok, []}

  def dump(value) when is_list(value), do: {:ok, Jason.encode!(value)}
  def dump(_), do: :error
end
