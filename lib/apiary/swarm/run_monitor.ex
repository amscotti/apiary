defmodule Apiary.Swarm.RunMonitor do
  @moduledoc """
  Watches active `Apiary.Swarm.Conductor` processes outside each run's own
  supervision tree so an unexpected coordinator crash or `RunSupervisor` death
  marks the run `failed` instead of leaving a zombie row stuck in `planning`
  or `running`.
  """

  use GenServer

  alias Apiary.Runs

  require Logger

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @spec watch(pid(), String.t()) :: :ok
  def watch(pid, public_id) when is_pid(pid) and is_binary(public_id) do
    if Process.whereis(__MODULE__) do
      GenServer.cast(__MODULE__, {:watch, pid, public_id})
    end

    :ok
  end

  @spec unwatch(String.t()) :: :ok
  def unwatch(public_id) when is_binary(public_id) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, {:unwatch, public_id}, 2_000)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_opts) do
    {:ok, %{monitors: %{}, by_run: %{}}, {:continue, :reconcile}}
  end

  @impl true
  def handle_continue(:reconcile, state) do
    if Application.get_env(:apiary, :reconcile_on_boot, true) do
      try do
        count = Runs.reconcile_abandoned_runs()

        if count > 0 do
          Logger.warning("reconciled #{count} abandoned run(s) from an earlier shutdown")
        end
      rescue
        e ->
          Logger.warning("boot run reconciliation skipped: #{Exception.message(e)}")
      end
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:unwatch, public_id}, _from, state) do
    case Map.pop(state.by_run, public_id) do
      {nil, _} ->
        {:reply, :ok, state}

      {ref, by_run} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | monitors: Map.delete(state.monitors, ref), by_run: by_run}}
    end
  end

  @impl true
  def handle_cast({:watch, pid, public_id}, state) do
    state =
      case Map.get(state.by_run, public_id) do
        nil ->
          state

        old_ref ->
          Process.demonitor(old_ref, [:flush])
          %{state | monitors: Map.delete(state.monitors, old_ref)}
      end

    ref = Process.monitor(pid)

    {:noreply,
     %{
       state
       | monitors: Map.put(state.monitors, ref, public_id),
         by_run: Map.put(state.by_run, public_id, ref)
     }}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        {:noreply, state}

      {public_id, monitors} ->
        by_run = Map.delete(state.by_run, public_id)
        handle_conductor_down(public_id, reason)
        {:noreply, %{state | monitors: monitors, by_run: by_run}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp handle_conductor_down(public_id, reason) do
    case Runs.get_run_by_public_id(public_id) do
      %{status: status} = run when status in [:planning, :running] ->
        Logger.warning(
          "run #{public_id} coordinator exited unexpectedly (#{inspect(reason)}); marking failed"
        )

        Runs.fail_abandoned_run(run, "The run coordinator exited unexpectedly.")

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.debug("run monitor cleanup skipped for #{public_id}: #{Exception.message(e)}")
      :ok
  end
end
