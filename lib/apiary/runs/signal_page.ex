defmodule Apiary.Runs.SignalPage do
  @moduledoc "A bounded, newest-first window over matching board signals."

  import Ecto.Query
  alias Apiary.Repo
  alias Apiary.Runs.Message

  @size 200
  @kinds %{
    deliverables: [:proposal, :answer, :summary],
    searches: [:search],
    reviews: [:verify, :critique, :question, :status]
  }
  @review_status ~r/\b(fail|failed|cap|capped|stall|stalled|caveat|caveats|blocked|stopped|retry)\b/i

  defstruct [:filter, by_seq: %{}, older?: false, newer?: false]

  def size, do: @size

  def load(run_id, filter, cursor \\ :latest) do
    query = from m in Message, where: m.run_id == ^run_id, limit: @size + 1

    query =
      case Map.fetch(@kinds, filter) do
        {:ok, kinds} -> where(query, [m], m.kind in ^kinds)
        :error -> query
      end

    rows = matching(query, filter, cursor) |> Enum.take(@size + 1)
    more? = length(rows) > @size

    {older?, newer?} =
      case {rows, cursor} do
        {[], _} -> {false, false}
        {_, :latest} -> {more?, false}
        {_, {:older, _}} -> {more?, true}
        {_, {:newer, _}} -> {true, more?}
      end

    %__MODULE__{
      filter: filter,
      by_seq: Map.new(Enum.take(rows, @size), &{&1.seq, Apiary.Board.Server.to_payload(&1)}),
      older?: older?,
      newer?: newer?
    }
  end

  # Status reviews need a word-boundary check. Scan bounded batches until
  # the page and one lookahead row are full, even for sparse matches.
  defp matching(query, filter, cursor) do
    cursor
    |> Stream.unfold(fn
      nil ->
        nil

      position ->
        batch = Repo.all(window(query, position))
        next = if length(batch) > @size, do: {direction(position), List.last(batch).seq}
        {batch, next}
    end)
    |> Stream.flat_map(& &1)
    |> Stream.filter(&matches?(&1, filter))
  end

  defp direction(:latest), do: :older
  defp direction({dir, _}), do: dir

  defp window(query, :latest), do: order_by(query, [m], desc: m.seq)

  defp window(query, {:older, seq}),
    do: from(m in query, where: m.seq < ^seq, order_by: [desc: m.seq])

  defp window(query, {:newer, seq}),
    do: from(m in query, where: m.seq > ^seq, order_by: [asc: m.seq])

  def matches?(_, :all), do: true
  def matches?(%{kind: :status, body: body}, :reviews), do: Regex.match?(@review_status, body)
  def matches?(message, filter), do: message.kind in Map.fetch!(@kinds, filter)

  def ordered(page), do: page.by_seq |> Map.values() |> Enum.sort_by(& &1.seq, :desc)

  # Don't displace the page being read when new signals arrive.
  def insert(%{newer?: true} = page, _message), do: page

  def insert(page, message) do
    if matches?(message, page.filter) and not Map.has_key?(page.by_seq, message.seq) do
      index = Map.put(page.by_seq, message.seq, message)

      if map_size(index) > @size do
        %{page | by_seq: Map.delete(index, Enum.min(Map.keys(index))), older?: true}
      else
        %{page | by_seq: index}
      end
    else
      page
    end
  end
end
