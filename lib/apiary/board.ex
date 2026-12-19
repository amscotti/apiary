defmodule Apiary.Board do
  @moduledoc """
  Public board API. Writes go through the single per-run `Board.Server`;
  reads are bounded queries, so an agent never scans a mailbox.
  """

  import Ecto.Query, warn: false

  alias Apiary.Repo
  alias Apiary.Runs
  alias Apiary.Runs.Message

  def topic(public_id), do: "run:#{public_id}"

  def alive?(public_id) when is_binary(public_id) do
    case Registry.lookup(Apiary.RunRegistry, {:board, public_id}) do
      [{pid, _}] -> Process.alive?(pid)
      [] -> false
    end
  end

  def append(public_id, caller_key, attrs) do
    if alive?(public_id) do
      try do
        GenServer.call(via(public_id), {:append, caller_key, attrs}, 15_000)
      catch
        :exit, _ -> {:error, :no_board}
      end
    else
      {:error, :no_board}
    end
  end

  def register_agent(public_id, agent) do
    if alive?(public_id) do
      try do
        GenServer.call(via(public_id), {:register, agent}, 5_000)
      catch
        :exit, _ -> {:error, :no_board}
      end
    else
      {:error, :no_board}
    end
  end

  @doc """
  Returns up to `limit` messages after `cursor`. When `kinds` or `filter` is
  set, scans forward across bounded windows until `limit` matching rows are
  found or the end of the board is reached.
  """
  def fetch_since(run_id, cursor, opts \\ []) do
    limit = Keyword.get(opts, :limit, 30)
    filter = Keyword.get(opts, :filter, :all)
    kinds = Keyword.get(opts, :kinds)
    me = Keyword.get(opts, :me)

    if is_nil(kinds) and filter == :all do
      selected =
        Repo.all(
          from m in Message,
            where: m.run_id == ^run_id and m.seq > ^cursor,
            order_by: [asc: m.seq],
            limit: ^limit
        )

      new_cursor = selected |> List.last() |> then(&if(&1, do: &1.seq, else: cursor))
      {selected, new_cursor}
    else
      window = max(limit * 3, 50)
      scan_since(run_id, cursor, cursor, limit, window, filter, kinds, me, [])
    end
  end

  defp scan_since(run_id, initial_cursor, scan_cursor, limit, window, filter, kinds, me, acc) do
    rows =
      Repo.all(
        from m in Message,
          where: m.run_id == ^run_id and m.seq > ^scan_cursor,
          order_by: [asc: m.seq],
          limit: ^window
      )

    if rows == [] do
      selected = acc |> Enum.reverse() |> Enum.take(limit)

      next_cursor =
        if selected != [],
          do: List.last(selected).seq,
          else: max(initial_cursor, scan_cursor)

      {selected, next_cursor}
    else
      matched =
        Enum.filter(rows, fn m ->
          kind_ok = is_nil(kinds) or m.kind in kinds
          filter_ok = filter_message(m, filter, me)
          kind_ok and filter_ok
        end)

      next_acc = Enum.reverse(matched) ++ acc
      last_row_seq = List.last(rows).seq

      if length(next_acc) >= limit or length(rows) < window do
        selected = next_acc |> Enum.reverse() |> Enum.take(limit)

        next_cursor =
          if selected != [],
            do: List.last(selected).seq,
            else: max(initial_cursor, last_row_seq)

        {selected, next_cursor}
      else
        scan_since(
          run_id,
          initial_cursor,
          last_row_seq,
          limit,
          window,
          filter,
          kinds,
          me,
          next_acc
        )
      end
    end
  end

  defp filter_message(_m, :all, _me), do: true
  defp filter_message(m, :mentions, me), do: me in (m.recipients || [])
  defp filter_message(m, :task, _me), do: not is_nil(m.task_key)
  defp filter_message(m, {:sender, key}, _me), do: m.sender_key == key
  defp filter_message(_m, _other, _me), do: true

  def replay(run_id, from_seq, to_seq) do
    Repo.all(
      from m in Message,
        where: m.run_id == ^run_id and m.seq >= ^from_seq and m.seq <= ^to_seq,
        order_by: [asc: m.seq]
    )
  end

  def latest_seq(run_id) do
    Repo.one(from m in Message, where: m.run_id == ^run_id, select: max(m.seq)) || 0
  end

  def count(run_id) do
    Repo.one(from m in Message, where: m.run_id == ^run_id, select: count(m.id))
  end

  def load_payloads(run_id, limit \\ 200) do
    run_id
    |> Runs.list_messages(limit)
    |> Enum.map(&Apiary.Board.Server.to_payload/1)
  end

  def get_payload(run_id, seq) when is_integer(seq) do
    case Runs.get_message_by_seq(run_id, seq) do
      nil -> nil
      message -> Apiary.Board.Server.to_payload(message)
    end
  end

  defp via(public_id), do: Apiary.Swarm.Names.board(public_id)
end
