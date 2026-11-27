defmodule Apiary.LLM.SSE do
  @moduledoc """
  Server-sent events parser. TCP splits JSON mid-object, so partial lines stay
  buffered and a blank line dispatches one event.
  """

  defstruct buf: "", data: []

  def new, do: %__MODULE__{}

  @doc "Returns `{events, state}` where events are `{:data, map}` or `:done`."
  def push(%__MODULE__{} = state, chunk) when is_binary(chunk) do
    {lines, rest} = split_lines(state.buf <> chunk)
    {events, data} = Enum.reduce(lines, {[], state.data}, &feed/2)
    {Enum.reverse(events), %__MODULE__{buf: rest, data: data}}
  end

  @doc "Flushes any trailing incomplete line or pending event when the HTTP stream ends."
  def flush(%__MODULE__{buf: "", data: []}), do: {[], new()}

  def flush(%__MODULE__{buf: buf, data: data}) do
    {events, data} =
      if buf == "" do
        {[], data}
      else
        feed(buf, {[], data})
      end

    {events, _data} = do_feed("", {events, data})
    {Enum.reverse(events), new()}
  end

  defp split_lines(text) do
    parts = String.split(text, "\n")

    case List.last(parts) do
      "" -> {Enum.drop(parts, -1), ""}
      tail -> {Enum.drop(parts, -1), tail}
    end
  end

  defp feed(line, acc) do
    do_feed(String.trim_trailing(line, "\r"), acc)
  end

  defp do_feed("", {events, data}) do
    case Enum.reverse(data) do
      [] -> {events, []}
      lines -> {[decode(Enum.join(lines, "\n")) | events], []}
    end
  end

  defp do_feed(":" <> _comment, acc), do: acc

  defp do_feed("data:" <> rest, {events, data}) do
    {events, [strip_one_space(rest) | data]}
  end

  defp do_feed(_other, acc), do: acc

  defp strip_one_space(" " <> rest), do: rest
  defp strip_one_space(rest), do: rest

  defp decode("[DONE]"), do: :done

  defp decode(data) do
    case Jason.decode(data) do
      {:ok, map} -> {:data, map}
      {:error, _} -> {:error, data}
    end
  end
end
