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
  Returns up to `limit` messages after `cursor`. Filters are applied in memory
  because a run is capped at a few hundred posts; the DB index still bounds the scan.
  """
  def fetch_since(run_id, cursor, opts \\ []) do
    limit = Keyword.get(opts, :limit, 30)
    filter = Keyword.get(opts, :filter, :all)
    kinds = Keyword.get(opts, :kinds)
    me = Keyword.get(opts, :me)

    query =
      from m in Message,
        where: m.run_id == ^run_id and m.seq > ^cursor,
        order_by: [asc: m.seq],
        limit: ^(limit * 3)

    messages = Repo.all(query)

    messages =
      Enum.filter(messages, fn m ->
        kind_ok = is_nil(kinds) or m.kind in kinds
        filter_ok = filter_message(m, filter, me)
        kind_ok and filter_ok
      end)

    selected = Enum.take(messages, limit)
    new_cursor = selected |> List.last() |> then(&if(&1, do: &1.seq, else: cursor))
    {selected, new_cursor}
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
