defmodule Apiary.Swarm.RunSupervisor do
  @moduledoc """
  One supervision tree per run: board writer first, agents in their own subtree,
  conductor last. The writer is deliberately outside the agent supervisor, so a
  crashing agent cannot take the log with it.
  """

  use Supervisor

  alias Apiary.Swarm.Names

  def child_spec(opts) do
    run = Keyword.fetch!(opts, :run)

    %{
      id: {__MODULE__, run.public_id},
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }
  end

  def start_link(opts) do
    run = Keyword.fetch!(opts, :run)
    Supervisor.start_link(__MODULE__, opts, name: Names.run_supervisor(run.public_id))
  end

  @impl true
  def init(opts) do
    run = Keyword.fetch!(opts, :run)
    resume? = Keyword.get(opts, :resume, false)

    children = [
      {Apiary.Board.Server, run: run, name: Names.board(run.public_id), restart: :permanent},
      {DynamicSupervisor, name: Names.agent_supervisor(run.public_id), strategy: :one_for_one},
      {Apiary.Swarm.Conductor,
       run: run,
       resume: resume?,
       name: Names.conductor(run.public_id),
       board: Names.board(run.public_id),
       agent_supervisor: Names.agent_supervisor(run.public_id)}
    ]

    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 2, max_seconds: 30)
  end
end
