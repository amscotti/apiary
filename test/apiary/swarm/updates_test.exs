defmodule Apiary.Swarm.UpdatesTest do
  use Apiary.DataCase

  alias Apiary.Repo
  alias Apiary.Runs
  alias Apiary.Runs.{Run, Task}
  alias Apiary.Swarm.{Budget, Prompts, Turn}

  test "token, turn, search and message budgets are unlimited by default" do
    assert Budget.get(:max_tokens_per_run) == :infinity
    assert Budget.get(:max_tokens_per_agent) == :infinity
    assert Budget.get(:max_turns_per_agent) == :infinity
    assert Budget.get(:max_searches_per_agent) == :infinity
    assert Budget.get(:max_messages) == :infinity
    assert Budget.get(:max_agents) == 6
  end

  test "multi-query search returns every query" do
    turn =
      Turn.parse(
        ~s({"say":"evidence","search":["first query","second query"],"status":"in_progress"})
      )

    assert turn.searches == ["first query", "second query"]
    assert turn.search == "first query"
  end

  test "dsml tool syntax extracts queries" do
    text =
      ~s|<｜DSML｜invoke name="search">jeep wrangler snowy alternatives</｜DSML｜invoke> And the answer|

    turn = Turn.parse(text)
    assert turn.search == "jeep wrangler snowy alternatives"
    assert "jeep wrangler snowy alternatives" in turn.searches
  end

  test "truncated json salvages say, search and status" do
    text =
      ~s({"say":"my findings here","search":"used 4wd pricing","status":"done","to":["@maker"],"kind":"answer")

    turn = Turn.parse(text)
    assert turn.say == "my findings here"
    assert turn.search == "used 4wd pricing"
    assert turn.status == :done
    assert turn.parsed
  end

  test "board context keeps full deliverables but summarizes searches" do
    answer = "ANSWER:" <> String.duplicate("a", 5_000)
    search = "SEARCH:" <> String.duplicate("b", 5_000)

    [message] =
      Prompts.turn_messages(
        %{name: "Maker", key: "maker", role: :worker, meta: %{}},
        %{title: "Task", owns: [], must_not_touch: [], done_criteria: "done", key: "draft"},
        %{prompt: "job", meta: %{"team" => ["maker"]}},
        [
          %{seq: 1, sender_key: "scout", recipients: [], kind: :answer, body: answer},
          %{seq: 2, sender_key: "scout", recipients: [], kind: :search, body: search}
        ]
      )
      |> Enum.filter(&(&1.role == "user" and String.contains?(&1.content, "<board ")))

    assert String.contains?(message.content, answer)
    assert String.contains?(message.content, String.slice(search, 0, 500))
    refute String.contains?(message.content, String.slice(search, 0, 600))
  end

  test "empty verifier map does not pass tasks" do
    run =
      %Run{public_id: "verdict-test", prompt: "Prompt", model: "deepseek-v4-flash"}
      |> Repo.insert!()

    {:ok, task} =
      Runs.create_task(run.id, %{
        key: "draft-task",
        title: "Draft",
        status: :awaiting_verify,
        assignee_key: "maker"
      })

    {:ok, verifier} =
      Runs.create_agent(run.id, %{
        key: "verifier",
        name: "Vera",
        role: :verifier,
        model: "deepseek-v4-flash",
        status: :waiting
      })

    state = %{
      run: run,
      public_id: run.public_id,
      board: nil,
      agent_supervisor: nil,
      plan: %{verifier_covers: ["draft-task"]},
      tasks: %{"draft-task" => task},
      agents: %{"verifier" => verifier},
      active: MapSet.new(),
      agent_tasks: %{},
      queue: [],
      wakes: %{},
      spin_counts: %{},
      fail_retries: %{},
      verify_dispatched: false,
      status: :running,
      last_activity: 0,
      stall_warned: false,
      plan_ref: nil
    }

    assert {:noreply, _state} =
             Apiary.Swarm.Conductor.handle_info(
               {:verify_done, "verifier", %{}, %{body: "no verdict"}},
               state
             )

    assert Repo.get_by!(Task, run_id: run.id, key: "draft-task").status == :awaiting_verify
  end

  test "fail verdict reopens the task with verifier feedback" do
    previous = Application.get_env(:apiary, :limits)
    Application.put_env(:apiary, :limits, Keyword.put(Budget.limits(), :max_concurrency, 0))
    on_exit(fn -> Application.put_env(:apiary, :limits, previous) end)

    run =
      %Run{public_id: "verdict-feedback-test", prompt: "Prompt", model: "deepseek-v4-flash"}
      |> Repo.insert!()

    {:ok, task} =
      Runs.create_task(run.id, %{
        key: "draft-task",
        title: "Draft",
        status: :awaiting_verify,
        assignee_key: "maker"
      })

    {:ok, verifier} =
      Runs.create_agent(run.id, %{
        key: "verifier",
        name: "Vera",
        role: :verifier,
        model: "deepseek-v4-flash",
        status: :waiting
      })

    state = %{
      run: run,
      public_id: run.public_id,
      board: nil,
      agent_supervisor: nil,
      plan: %{verifier_covers: ["draft-task"]},
      tasks: %{"draft-task" => task},
      agents: %{"verifier" => verifier},
      active: MapSet.new(),
      agent_tasks: %{},
      queue: [],
      wakes: %{},
      spin_counts: %{},
      fail_retries: %{},
      verify_dispatched: false,
      status: :running,
      last_activity: 0,
      stall_warned: false,
      plan_ref: nil
    }

    assert {:noreply, _state} =
             Apiary.Swarm.Conductor.handle_info(
               {:verify_done, "verifier", %{"draft-task" => "fail"},
                %{body: "missing price evidence"}},
               state
             )

    updated = Repo.get_by!(Task, run_id: run.id, key: "draft-task")
    assert updated.status == :ready
    assert updated.verify_attempts == 1
    assert updated.meta["verifier_feedback"] == "missing price evidence"
  end

  test "fail verdict after max remediation rounds converges task with caveats when result_seq exists" do
    previous = Application.get_env(:apiary, :limits)
    Application.put_env(:apiary, :limits, Keyword.put(Budget.limits(), :max_concurrency, 0))
    on_exit(fn -> Application.put_env(:apiary, :limits, previous) end)

    run =
      %Run{public_id: "verdict-caveat-test", prompt: "Prompt", model: "deepseek-v4-flash"}
      |> Repo.insert!()

    {:ok, task} =
      Runs.create_task(run.id, %{
        key: "draft-task",
        title: "Draft",
        status: :awaiting_verify,
        verify_attempts: 2,
        result_seq: 12,
        assignee_key: "maker"
      })

    {:ok, verifier} =
      Runs.create_agent(run.id, %{
        key: "verifier",
        name: "Vera",
        role: :verifier,
        model: "deepseek-v4-flash",
        status: :waiting
      })

    state = %{
      run: run,
      public_id: run.public_id,
      board: nil,
      agent_supervisor: nil,
      plan: %{verifier_covers: ["draft-task"]},
      tasks: %{"draft-task" => task},
      agents: %{"verifier" => verifier},
      active: MapSet.new(),
      agent_tasks: %{},
      queue: [],
      wakes: %{},
      spin_counts: %{},
      fail_retries: %{},
      verify_dispatched: false,
      status: :running,
      last_activity: 0,
      stall_warned: false,
      plan_ref: nil
    }

    assert {:noreply, _state} =
             Apiary.Swarm.Conductor.handle_info(
               {:verify_done, "verifier", %{"draft-task" => "fail"},
                %{body: "Secondary benchmark metric labeled estimated"}},
               state
             )

    updated = Repo.get_by!(Task, run_id: run.id, key: "draft-task")
    assert updated.status == :done
    assert updated.verify_attempts == 3
    assert updated.meta["verified_with_caveats"] == true
    assert updated.meta["verifier_caveat"] == "Secondary benchmark metric labeled estimated"
  end

  test "mentioned agents can be woken more than once" do
    previous = Application.get_env(:apiary, :limits)
    Application.put_env(:apiary, :limits, Keyword.put(Budget.limits(), :max_concurrency, 0))
    on_exit(fn -> Application.put_env(:apiary, :limits, previous) end)

    run =
      %Run{public_id: "wake-test", prompt: "Prompt", model: "deepseek-v4-flash"}
      |> Repo.insert!()

    {:ok, maker} =
      Runs.create_agent(run.id, %{
        key: "maker",
        name: "Maker",
        role: :worker,
        model: "deepseek-v4-flash",
        status: :waiting
      })

    {:ok, critic} =
      Runs.create_agent(run.id, %{
        key: "critic",
        name: "Critic",
        role: :worker,
        model: "deepseek-v4-flash",
        status: :waiting
      })

    state = %{
      run: run,
      public_id: run.public_id,
      board: nil,
      agent_supervisor: nil,
      plan: nil,
      tasks: %{},
      agents: %{"maker" => maker, "critic" => critic},
      active: MapSet.new(),
      agent_tasks: %{},
      queue: [],
      wakes: %{},
      spin_counts: %{},
      fail_retries: %{},
      verify_dispatched: false,
      status: :running,
      last_activity: 0,
      stall_warned: false,
      plan_ref: nil
    }

    payload = %{
      sender_key: "maker",
      kind: :critique,
      task_key: "risk",
      recipients: ["critic"],
      meta: %{"explicit_to" => ["critic"]}
    }

    assert {:noreply, first} = Apiary.Swarm.Conductor.handle_info({:message, payload}, state)
    assert first.queue == [{:wake, "critic"}]

    cleared = %{first | queue: [], active: MapSet.new()}

    assert {:noreply, second} = Apiary.Swarm.Conductor.handle_info({:message, payload}, cleared)
    assert second.queue == [{:wake, "critic"}]
  end
end
