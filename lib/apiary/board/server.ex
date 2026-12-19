defmodule Apiary.Board.Server do
  @moduledoc """
  One sequencer and writer per run. It stamps identity, assigns `seq`, inserts
  the row and broadcasts only after the commit. Nothing else may write messages.
  """

  use GenServer, restart: :permanent

  import Ecto.Query, warn: false

  alias Apiary.{Board, Repo}
  alias Apiary.Board.Envelope
  alias Apiary.Runs
  alias Apiary.Runs.{Agent, Message}

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @impl true
  def init(opts) do
    run = Keyword.fetch!(opts, :run)

    roster =
      run.id
      |> load_roster()
      |> Map.put_new("you", %{key: "you", name: "You", role: :human, color: nil})
      |> Map.put_new("orchestra", %{
        key: "orchestra",
        name: "Orion",
        role: :coordinator,
        color: nil
      })

    {:ok, %{run_id: run.id, public_id: run.public_id, roster: roster, seq: max_seq(run.id)}}
  end

  @impl true
  def handle_call({:register, %Agent{} = agent}, _from, state) do
    entry = to_entry(agent)
    {:reply, :ok, put_in(state.roster[agent.key], entry)}
  end

  def handle_call({:append, caller_key, attrs}, _from, state) do
    require Logger
    caller = Map.get(state.roster, caller_key)

    if is_nil(caller) do
      {:reply, {:error, {:unknown_sender, caller_key}}, state}
    else
      try do
        attrs = Map.put(attrs, :run_id, state.run_id)
        seq = state.seq + 1

        case Envelope.build(attrs, caller, state.roster, seq) do
          {:ok, envelope} ->
            case insert(envelope) do
              {:ok, message} ->
                Runs.increment_messages(state.run_id)
                payload = to_payload(message)

                Phoenix.PubSub.broadcast(
                  Apiary.PubSub,
                  Board.topic(state.public_id),
                  {:message, payload}
                )

                {:reply, {:ok, payload}, %{state | seq: seq}}

              {:error, reason} ->
                {:reply, {:error, reason}, state}
            end

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end
      rescue
        e ->
          Logger.warning(
            "board writer rejected invalid payload from #{caller_key}: #{Exception.message(e)}"
          )

          {:reply, {:error, {:invalid_payload, Exception.message(e)}}, state}
      end
    end
  end

  def handle_call({:fetch_since, cursor, opts}, _from, state) do
    {:reply, Board.fetch_since(state.run_id, cursor, opts), state}
  end

  def handle_call(:state, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_cast(_msg, state), do: {:noreply, state}

  defp insert(envelope) do
    attrs = %{
      run_id: envelope.run_id,
      seq: envelope.seq,
      sender_key: envelope.sender_key,
      sender_name: envelope.sender_name,
      kind: envelope.kind,
      task_key: envelope.task_key,
      in_reply_to: envelope.in_reply_to,
      recipients: envelope.recipients,
      body: envelope.body,
      taint: envelope.taint,
      tokens_in: envelope.tokens_in,
      tokens_out: envelope.tokens_out,
      meta: Map.put(envelope.meta || %{}, "sender_role", envelope.sender_role)
    }

    %Message{}
    |> Message.changeset(attrs)
    |> Repo.insert()
  end

  defp load_roster(run_id) do
    from(a in Agent, where: a.run_id == ^run_id)
    |> Repo.all()
    |> Map.new(&{&1.key, to_entry(&1)})
  end

  defp to_entry(agent) do
    %{key: agent.key, name: agent.name, role: agent.role, color: agent.color}
  end

  defp max_seq(run_id) do
    Repo.one(from m in Message, where: m.run_id == ^run_id, select: max(m.seq)) || 0
  end

  def to_payload(%Message{} = message) do
    %{
      id: message.id,
      seq: message.seq,
      sender_key: message.sender_key,
      sender_name: message.sender_name,
      sender_role: get_in(message.meta || %{}, ["sender_role"]),
      kind: message.kind,
      task_key: message.task_key,
      in_reply_to: message.in_reply_to,
      recipients: message.recipients || [],
      body: message.body,
      taint: message.taint,
      tokens_in: message.tokens_in,
      tokens_out: message.tokens_out,
      meta: message.meta || %{},
      inserted_at: message.inserted_at
    }
  end
end
