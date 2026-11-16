defmodule Apiary.Swarm.ConductorTest do
  use Apiary.DataCase

  alias Apiary.Repo
  alias Apiary.Runs
  alias Apiary.Runs.Task
  alias Apiary.Swarm.Conductor

  test "a turn updates the task the agent ran, not another task it owns" do
    run =
      %Apiary.Runs.Run{
        public_id: "conductor-test",
        prompt: "Test prompt",
        model: "deepseek-v4-flash"
      }
      |> Repo.insert!()

    {:ok, running} =
      Runs.create_task(run.id, %{
        key: "first-task",
        title: "First task",
        status: :running,
        assignee_key: "scout"
      })

    {:ok, other} =
      Runs.create_task(run.id, %{
        key: "second-task",
        title: "Second task",
        status: :blocked,
        assignee_key: "scout"
      })

    {:ok, agent} =
      Runs.create_agent(run.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "deepseek-v4-flash",
        status: :thinking
      })

    state = %{
      run: run,
      public_id: run.public_id,
      board: nil,
      agent_supervisor: nil,
      plan: nil,
      tasks: Map.new([running, other], &{&1.key, &1}),
      agents: %{"scout" => agent},
      active: MapSet.new(["scout"]),
      agent_tasks: %{"scout" => running.key},
      queue: [],
      wakes: %{},
      verify_dispatched: false,
      status: :running,
      last_activity: 0,
      stall_warned: false,
      plan_ref: nil
    }

    turn = %{status: :done, say: "The answer"}

    assert {:noreply, _state} =
             Conductor.handle_info({:turn_done, "scout", nil, turn, :task}, state)

    assert Repo.get_by!(Task, run_id: run.id, key: running.key).status == :awaiting_verify
    assert Repo.get_by!(Task, run_id: run.id, key: other.key).status == :blocked
  end
end
