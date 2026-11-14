defmodule Apiary.Swarm.Names do
  @moduledoc "Registry names for the per-run supervision tree."

  def run_supervisor(public_id), do: {:via, Registry, {Apiary.RunRegistry, {:sup, public_id}}}
  def conductor(public_id), do: {:via, Registry, {Apiary.RunRegistry, public_id}}
  def board(public_id), do: {:via, Registry, {Apiary.RunRegistry, {:board, public_id}}}

  def agent_supervisor(public_id),
    do: {:via, Registry, {Apiary.RunRegistry, {:agents, public_id}}}

  def agent(public_id, key),
    do: {:via, Registry, {Apiary.AgentRegistry, {public_id, key}}}
end
