defmodule Apiary.Runs do
  @moduledoc """
  Run lifecycle and read models. The only module the web layer talks to for
  starting a swarm or loading a board.
  """

  import Ecto.Query, warn: false

  alias Apiary.Repo
  alias Apiary.Runs.{Agent, Message, Run, Task}

  @terminal [:complete, :failed, :capped, :stopped]
  @history_size 20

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
        model: Keyword.get(opts, :model) || Apiary.LLM.default_model(),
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

  defp start_conductor(run, opts \\ []) do
    spec = {Apiary.Swarm.RunSupervisor, Keyword.put(opts, :run, run)}

    DynamicSupervisor.start_child(Apiary.RunSupervisor, spec)
  end

  @doc """
  Restarts the per-run supervision tree for a completed run whose processes
  were reaped (or stopped at server restart) so follow-up messages can run.
  """
  def resume_run(%Run{public_id: public_id}), do: resume_run(public_id)

  def resume_run(public_id) when is_binary(public_id) do
    Registry.lock(Apiary.RunRegistry, public_id, fn -> resume_locked(public_id) end)
  end

  defp resume_locked(public_id) do
    case get_run_by_public_id(public_id) do
      nil ->
        {:error, :not_found}

      fresh ->
        cond do
          Registry.lookup(Apiary.RunRegistry, fresh.public_id) != [] and
              Apiary.Board.alive?(fresh.public_id) ->
            {:ok, fresh}

          fresh.status == :complete ->
            case start_conductor(fresh, resume: true) do
              {:ok, _pid} ->
                await_conductor_ready(fresh.public_id)
                {:ok, fresh}

              {:error, {:already_started, _pid}} ->
                await_conductor_ready(fresh.public_id)
                {:ok, fresh}

              {:error, reason} ->
                {:error, reason}
            end

          true ->
            {:error, {:not_resumable, fresh.status}}
        end
    end
  end

  defp await_conductor_ready(public_id) do
    try do
      _ = GenServer.call(Apiary.Swarm.Names.conductor(public_id), :state, 5_000)
      :ok
    catch
      :exit, _ -> :ok
    end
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

  @doc """
  Marks any `:planning` or `:running` runs with no live coordinator process
  as `:failed`. Called once on server boot so runs interrupted by an unexpected
  shutdown do not remain stuck active.
  """
  def reconcile_abandoned_runs do
    runs =
      Repo.all(from r in Run, where: r.status in [:planning, :running])
      |> Enum.filter(&(Registry.lookup(Apiary.RunRegistry, &1.public_id) == []))

    Enum.each(runs, fn run ->
      finalize_abandoned_run(run, :failed, "Run was interrupted when the server stopped.")
    end)

    length(runs)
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
      where: t.run_id == ^run.id and t.status in [:pending, :ready, :running, :awaiting_verify]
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
    Repo.all(from r in Run, order_by: [desc: r.inserted_at, desc: r.id], limit: ^limit)
  end

  @doc "One page of recent runs, matching literal text in the title, prompt or public id."
  def history(search, page) do
    query =
      case String.trim(search) do
        "" ->
          Run

        term ->
          from r in Run,
            where:
              fragment("instr(lower(?), lower(?)) > 0", r.title, ^term) or
                fragment("instr(lower(?), lower(?)) > 0", r.prompt, ^term) or
                fragment("instr(lower(?), lower(?)) > 0", r.public_id, ^term)
      end

    total = Repo.aggregate(query, :count)
    pages = max(1, ceil(total / @history_size))
    page = page |> max(1) |> min(pages)

    runs =
      Repo.all(
        from r in query,
          order_by: [desc: r.inserted_at, desc: r.id],
          limit: @history_size,
          offset: ^((page - 1) * @history_size)
      )

    %{runs: runs, page: page, pages: pages, total: total}
  end

  def deletable?(%Run{public_id: id, status: status}) do
    status in @terminal and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id) and
      Enum.all?([{:sup, id}, id, {:board, id}, {:agents, id}], fn key ->
        Registry.lookup(Apiary.RunRegistry, key) == []
      end)
  end

  @doc "Delete only an unchanged, terminal run whose supervision tree has shut down."
  def delete_run(%Run{} = run) do
    # A completed run can be resumed before its status changes. Serialize the
    # registry check and conditional delete with the entire resume operation.
    Registry.lock(Apiary.RunRegistry, run.public_id, fn ->
      if deletable?(run) do
        Repo.transact(fn ->
          query =
            from r in Run,
              where: r.id == ^run.id and r.public_id == ^run.public_id,
              where: r.status in @terminal and r.updated_at == ^run.updated_at

          # Foreign keys cascade to agents, checkpoints, messages and tasks.
          case Repo.delete_all(query) do
            {1, _} -> delete_artifacts(run)
            {0, _} -> {:error, :stale}
          end
        end)
      else
        {:error, :active}
      end
    end)
  end

  defp delete_artifacts(run) do
    path = Apiary.Artifacts.dir(run.public_id)

    # Refuse unexpected files and links in place of the run directory.
    with {:ok, %{type: :directory}} <- File.lstat(path),
         {:ok, _} <- File.rm_rf(path) do
      {:ok, run}
    else
      {:error, :enoent} -> {:ok, run}
      _ -> {:error, :artifacts}
    end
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

  def add_agent_tokens(agent, usage, estimated?) do
    # Steering and synthesis can both charge the coordinator. Don't overwrite
    # a newer total with the snapshot from before the request.
    Repo.update_all(
      from(a in Agent, where: a.id == ^agent.id),
      inc: [tokens_in: usage.tokens_in, tokens_out: usage.tokens_out]
    )

    if estimated? && agent.meta["usage_estimated"] != true do
      update_agent(agent, %{meta: Map.put(agent.meta || %{}, "usage_estimated", true)})
    end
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
end
