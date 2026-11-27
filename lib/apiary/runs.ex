defmodule Apiary.Runs do
  @moduledoc """
  Run lifecycle and read models. The only module the web layer talks to for
  starting a swarm or loading a board.
  """

  import Ecto.Query, warn: false

  alias Apiary.Repo
  alias Apiary.Runs.{Agent, Message, Run, Task}

  @doc "Creates the run row and starts its Conductor under the dynamic supervisor."
  def start_run(prompt, opts \\ []) do
    prompt = String.trim(prompt)

    if prompt == "" do
      {:error, :empty_prompt}
    else
      attrs = %{
        public_id: short_id(),
        prompt: prompt,
        title: title_from(prompt),
        model: Keyword.get(opts, :model) || llm_config(:model, "deepseek-flash"),
        mode: Keyword.get(opts, :mode, :live)
      }

      case %Run{} |> Run.changeset(attrs) |> Repo.insert() do
        {:ok, run} ->
          case start_conductor(run) do
            {:ok, _pid} ->
              {:ok, run}

            {:error, reason} ->
              set_status(run, :failed, %{error: "Failed to start run: #{inspect(reason)}"})
              {:error, reason}
          end

        {:error, changeset} ->
          {:error, changeset}
      end
    end
  end

  defp start_conductor(run) do
    spec = {Apiary.Swarm.RunSupervisor, run: run}

    DynamicSupervisor.start_child(Apiary.RunSupervisor, spec)
  end

  def terminate_supervisor(public_id) when is_binary(public_id) do
    case Registry.lookup(Apiary.RunRegistry, {:sup, public_id}) do
      [{pid, _}] -> DynamicSupervisor.terminate_child(Apiary.RunSupervisor, pid)
      [] -> :ok
    end
  end

  def stop_run(%Run{} = run) do
    require Logger

    Logger.info("stopping run #{run.public_id}")
    Apiary.Swarm.RunMonitor.unwatch(run.public_id)

    fresh = get_run_by_public_id(run.public_id) || run

    if Registry.lookup(Apiary.RunRegistry, run.public_id) != [] do
      try do
        Apiary.Swarm.Conductor.stop(run.public_id)
      catch
        :exit, _ -> :ok
      end
    end

    result = terminate_supervisor(run.public_id)

    after_stop = get_run_by_public_id(run.public_id) || fresh

    if after_stop.status in [:planning, :running] do
      finalize_abandoned_run(after_stop, :stopped, "Stopped by the user.")
    end

    result
  end

  def stop_run(public_id) when is_binary(public_id) do
    case get_run_by_public_id(public_id) do
      nil ->
        Apiary.Swarm.RunMonitor.unwatch(public_id)
        terminate_supervisor(public_id)

      run ->
        stop_run(run)
    end
  end

  def fail_abandoned_run(%Run{} = run, reason) do
    terminate_supervisor(run.public_id)
    finalize_abandoned_run(run, :failed, reason)
  end

  defp finalize_abandoned_run(%Run{} = run, status, reason) do
    set_status(run, status, %{error: reason})

    agent_target = if status == :stopped, do: :stopped, else: :failed
    activity = if status == :stopped, do: "Stopped", else: "Run failed"

    from(a in Agent,
      where: a.run_id == ^run.id and a.status in [:queued, :thinking, :working, :waiting]
    )
    |> Repo.update_all(set: [status: agent_target, current_activity: activity])

    from(t in Task,
      where: t.run_id == ^run.id and t.status in [:pending, :ready, :running]
    )
    |> Repo.update_all(set: [status: :blocked])

    topic = "run:#{run.public_id}"
    Phoenix.PubSub.broadcast(Apiary.PubSub, topic, :agents_changed)
    Phoenix.PubSub.broadcast(Apiary.PubSub, topic, :tasks_changed)

    Phoenix.PubSub.broadcast(
      Apiary.PubSub,
      topic,
      {:run_status, %{status: status, error: reason}}
    )

    :ok
  end

  def via(public_id), do: {:via, Registry, {Apiary.RunRegistry, public_id}}

  def get_run!(id), do: Repo.get!(Run, id)

  def get_run_by_public_id(public_id) do
    Repo.get_by(Run, public_id: public_id)
  end

  def get_run_by_public_id!(public_id) do
    Repo.get_by!(Run, public_id: public_id)
  end

  def list_runs(limit \\ 20) do
    Repo.all(from r in Run, order_by: [desc: r.inserted_at], limit: ^limit)
  end

  def list_messages(run_id, limit \\ 200) do
    Repo.all(
      from m in Message,
        where: m.run_id == ^run_id,
        order_by: [desc: m.seq],
        limit: ^limit
    )
    |> Enum.reverse()
  end

  def get_messages_by_seqs(_run_id, []), do: []

  def get_messages_by_seqs(run_id, seqs) when is_list(seqs) do
    Repo.all(
      from m in Message,
        where: m.run_id == ^run_id and m.seq in ^seqs,
        order_by: [asc: m.seq]
    )
  end

  def get_message_by_seq(run_id, seq) when is_integer(seq) do
    Repo.get_by(Message, run_id: run_id, seq: seq)
  end

  def list_agents(run_id) do
    Repo.all(from a in Agent, where: a.run_id == ^run_id, order_by: [asc: a.id])
  end

  def list_tasks(run_id) do
    Repo.all(from t in Task, where: t.run_id == ^run_id, order_by: [asc: t.id])
  end

  def get_agent(run_id, key) do
    Repo.get_by(Agent, run_id: run_id, key: key)
  end

  def update_run(%Run{} = run, attrs) do
    run |> Run.changeset(attrs) |> Repo.update()
  end

  def set_status(%Run{} = run, status, attrs \\ %{}) do
    run |> Run.status_changeset(status, attrs) |> Repo.update()
  end

  def add_tokens(run_id, tokens_in, tokens_out) do
    Repo.update_all(
      from(r in Run, where: r.id == ^run_id),
      inc: [tokens_in: tokens_in, tokens_out: tokens_out]
    )
  end

  def increment_messages(run_id) do
    Repo.update_all(
      from(r in Run, where: r.id == ^run_id),
      inc: [message_count: 1]
    )
  end

  def update_agent(%Agent{} = agent, attrs) do
    agent |> Agent.changeset(attrs) |> Repo.update()
  end

  def update_agent_by_key(run_id, key, attrs) do
    case get_agent(run_id, key) do
      nil -> {:error, :not_found}
      agent -> update_agent(agent, attrs)
    end
  end

  def create_agent(run_id, attrs) do
    %Agent{run_id: run_id}
    |> Agent.changeset(attrs)
    |> Repo.insert()
  end

  def create_task(run_id, attrs) do
    %Task{run_id: run_id}
    |> Task.changeset(attrs)
    |> Repo.insert()
  end

  def update_task(%Task{} = task, attrs) do
    task |> Task.changeset(attrs) |> Repo.update()
  end

  @doc "Compare-and-swap claim: the cure for duplicated work."
  def claim_task(run_id, key, agent_key) do
    {count, _} =
      Repo.update_all(
        from(t in Task,
          where: t.run_id == ^run_id and t.key == ^key and t.status in [:ready, :pending],
          where: t.assignee_key == ^agent_key or is_nil(t.assignee_key)
        ),
        set: [status: :running, assignee_key: agent_key]
      )

    if count == 1, do: :ok, else: {:error, :taken}
  end

  def run_totals(run_id) do
    Repo.one(
      from r in Run,
        where: r.id == ^run_id,
        select: %{
          tokens_in: r.tokens_in,
          tokens_out: r.tokens_out,
          message_count: r.message_count
        }
    )
  end

  def short_id do
    Base.encode32(:crypto.strong_rand_bytes(5), case: :lower, padding: false)
  end

  def title_from(prompt) do
    prompt
    |> String.split(~r/(?<=[.!?])\s+/, parts: 2)
    |> List.first()
    |> String.replace(~r/\s+/, " ")
    |> String.slice(0, 72)
    |> String.trim()
  end

  defp llm_config(key, default) do
    Application.get_env(:apiary, :llm, []) |> Keyword.get(key, default)
  end
end
