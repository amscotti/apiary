defmodule Apiary.Swarm.MonitorTest do
  use Apiary.DataCase, async: false

  alias Apiary.{Board, Repo, Runs}
  alias Apiary.Runs.{Run, Task}
  alias Apiary.Swarm.{Conductor, Monitor, Prompts}

  defp base_state(overrides \\ %{}) do
    now_ms = 1_000_000

    Map.merge(
      %{
        status: :running,
        board: self(),
        active: MapSet.new(["scout"]),
        tasks: %{
          "research" => %{
            key: "research",
            assignee_key: "scout",
            status: :running,
            result_seq: nil
          }
        },
        steer_ref: nil,
        synthesizing: false,
        followup_ref: nil,
        turns_since_steer: 0,
        steers_used: 0,
        last_steer_at: nil,
        pending_steer_reason: nil,
        retry_counts: %{},
        seen_queries: %{},
        last_activity: now_ms,
        last_progress: now_ms,
        stall_warned: false
      },
      overrides
    )
  end

  describe "Monitor progress and resets" do
    test "mark_progress advances both timestamps and clears stall_warned" do
      state = base_state(%{last_activity: 100, last_progress: 100, stall_warned: true})
      updated = Monitor.mark_progress(state, 500)

      assert updated.last_activity == 500
      assert updated.last_progress == 500
      refute updated.stall_warned
    end

    test "reset_wave clears counters, retries, seen queries, and pending triggers" do
      state =
        base_state(%{
          turns_since_steer: 5,
          steers_used: 4,
          last_steer_at: 999,
          pending_steer_reason: "stuck",
          retry_counts: %{"scout" => 2},
          seen_queries: %{"scout" => MapSet.new(["q1"])},
          stall_warned: true
        })

      reset = Monitor.reset_wave(state, 2_000)

      assert reset.last_activity == 2_000
      assert reset.last_progress == 2_000
      assert reset.turns_since_steer == 0
      assert reset.steers_used == 0
      assert reset.last_steer_at == nil
      assert reset.pending_steer_reason == nil
      assert reset.retry_counts == %{}
      assert reset.seen_queries == %{}
      refute reset.stall_warned
    end
  end

  describe "Monitor anomaly detection" do
    test "observe_message tracks search progress and detects normalized duplicate queries" do
      state = base_state(%{last_progress: 100})

      first =
        Monitor.observe_message(
          state,
          %{
            kind: :search,
            sender_key: "scout",
            body: "Searched",
            meta: %{
              "queries" => ["Durable  Workflows"],
              "results" => [%{"url" => "https://example.com"}]
            }
          },
          200
        )

      assert first.last_progress == 200
      assert first.pending_steer_reason == nil

      dup =
        Monitor.observe_message(
          first,
          %{
            kind: :search,
            sender_key: "scout",
            body: "Searched again",
            meta: %{
              "queries" => ["  durable workflows "],
              "results" => [%{"url" => "https://example.com"}]
            }
          },
          300
        )

      assert dup.last_progress == 200
      assert dup.pending_steer_reason =~ "duplicate search by @scout: durable workflows"
    end

    test "observe_message ignores empty search results and coordinator/human senders" do
      state = base_state(%{last_progress: 100})

      empty_search =
        Monitor.observe_message(
          state,
          %{
            kind: :search,
            sender_key: "scout",
            body: "No hits",
            meta: %{"queries" => ["x"], "results" => []}
          },
          200
        )

      assert empty_search.last_progress == 100

      from_coord =
        Monitor.observe_message(
          state,
          %{kind: :status, sender_key: "orchestra", body: "Retry 1/3", meta: %{}},
          200
        )

      assert from_coord.retry_counts == %{}
    end

    test "repeated retries queue a steer reason and clear_retries resets count" do
      state = base_state()

      state = Monitor.note_retry(state, "scout", "timeout")
      assert state.retry_counts == %{"scout" => 1}
      assert state.pending_steer_reason == nil

      state = Monitor.note_retry(state, "scout", "timeout")
      assert state.retry_counts == %{"scout" => 2}
      assert state.pending_steer_reason =~ "repeated retries by @scout (2)"

      cleared = Monitor.clear_retries(state, "scout")
      assert cleared.retry_counts == %{}
    end

    test "status retry messages increment retry pressure" do
      msg = %{kind: :status, sender_key: "maker", body: "Retry 1/3 in 400 ms.", meta: %{}}

      state =
        base_state()
        |> Monitor.observe_message(msg, 1_000)
        |> Monitor.observe_message(msg, 2_000)

      assert state.retry_counts["maker"] == 2
      assert state.pending_steer_reason =~ "repeated retries by @maker (2)"
    end

    test "observe_task_turn triggers only for non-verifier tasks lacking a deliverable" do
      task = %{key: "draft", assignee_key: "maker", status: :running, result_seq: nil}
      assert Monitor.observe_task_turn(base_state(), task, 2).pending_steer_reason == nil

      triggered = Monitor.observe_task_turn(base_state(), task, 3)
      assert triggered.pending_steer_reason =~ "task `draft` has no deliverable after 3 turns"

      with_result = %{task | result_seq: 4}
      assert Monitor.observe_task_turn(base_state(), with_result, 4).pending_steer_reason == nil

      verifier = %{task | assignee_key: "verifier"}
      assert Monitor.observe_task_turn(base_state(), verifier, 4).pending_steer_reason == nil
    end

    test "check_progress_stall triggers on stale last_progress only when active and idle" do
      now_ms = 1_000_000
      stale = base_state(%{last_activity: now_ms, last_progress: now_ms - 125_000})

      assert Monitor.progress_idle_ms(stale, now_ms) == 125_000

      assert Monitor.check_progress_stall(stale, false, now_ms).pending_steer_reason =~
               "no substantive progress for 125s"

      assert Monitor.check_progress_stall(stale, true, now_ms).pending_steer_reason == nil

      idle = %{stale | active: MapSet.new()}
      assert Monitor.check_progress_stall(idle, false, now_ms).pending_steer_reason == nil
    end
  end

  describe "Monitor steer gating" do
    test "enforces cooldown, max steers, and busy guards" do
      now_ms = 1_000_000

      assert {:steer, "duplicate search"} =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "duplicate search"}),
                 now_ms
               )

      assert {:steer, "periodic check after 6 turns"} =
               Monitor.steer_decision(base_state(%{turns_since_steer: 6}), now_ms)

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "x", status: :planning}),
                 now_ms
               )

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "x", board: nil}),
                 now_ms
               )

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "x", steer_ref: make_ref()}),
                 now_ms
               )

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "x", synthesizing: true}),
                 now_ms
               )

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "x", followup_ref: make_ref()}),
                 now_ms
               )

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{
                   pending_steer_reason: "x",
                   steers_used: Monitor.max_steers_per_run()
                 }),
                 now_ms
               )

      assert :skip =
               Monitor.steer_decision(
                 base_state(%{pending_steer_reason: "x", last_steer_at: now_ms - 5_000}),
                 now_ms
               )

      awaiting_only =
        base_state(%{
          pending_steer_reason: "x",
          tasks: %{
            "t1" => %{key: "t1", assignee_key: "scout", status: :awaiting_verify, result_seq: 1}
          }
        })

      assert :skip = Monitor.steer_decision(awaiting_only, now_ms)
    end

    test "mark_steered increments steers_used and clears pending reason" do
      ref = make_ref()

      steered =
        base_state(%{turns_since_steer: 4, pending_steer_reason: "stalled"})
        |> Monitor.mark_steered(ref, 5_000)

      assert steered.steer_ref == ref
      assert steered.turns_since_steer == 0
      assert steered.steers_used == 1
      assert steered.last_steer_at == 5_000
      assert steered.pending_steer_reason == nil
    end
  end

  describe "Prompts and Conductor integration" do
    test "Prompts.steer_messages includes monitor trigger only when provided" do
      run = %{prompt: "Compare options", meta: %{}}
      tasks = []
      board = []

      without_trigger = Prompts.steer_messages(run, tasks, board)
      refute Enum.any?(without_trigger, &String.contains?(&1.content, "<monitor_trigger>"))

      with_trigger =
        Prompts.steer_messages(run, tasks, board, "duplicate search by @scout: foo")

      assert Enum.any?(with_trigger, fn msg ->
               String.contains?(msg.content, "<monitor_trigger>") and
                 String.contains?(msg.content, "duplicate search by @scout: foo")
             end)
    end

    test "Conductor stall_check warns and fails based on last_progress even with recent activity" do
      run =
        %Run{
          public_id: "monitor-stall-test",
          prompt: "Stall progress test",
          model: "deepseek-flash",
          status: :running
        }
        |> Repo.insert!()

      {:ok, task} =
        Runs.create_task(run.id, %{
          key: "research",
          title: "Research options",
          assignee_key: "scout",
          status: :running,
          result_seq: nil
        })

      now_ms = System.monotonic_time(:millisecond)

      state =
        base_state(%{
          run: run,
          public_id: run.public_id,
          board: nil,
          tasks: %{"research" => task},
          agents: %{},
          agent_monitors: %{},
          agent_tasks: %{},
          queue: [],
          wakes: %{},
          wake_agents: MapSet.new(),
          verifier_wake_agents: MapSet.new(),
          redispatch_refs: %{},
          task_pids: %{},
          verify_backoff_ref: nil,
          reap_ref: nil,
          reap_token: nil,
          stall_ref: nil,
          last_activity: now_ms,
          last_progress: now_ms - 190_000
        })

      {:noreply, warned} = Conductor.handle_info(:stall_check, state)
      assert warned.stall_warned
      assert warned.status == :running
      Process.cancel_timer(warned.stall_ref)

      expired_state = %{warned | last_activity: now_ms, last_progress: now_ms - 490_000}
      {:noreply, failed} = Conductor.handle_info(:stall_check, expired_state)
      assert failed.status == :failed
      assert Runs.get_run!(run.id).error =~ "No progress for"
      if failed.stall_ref, do: Process.cancel_timer(failed.stall_ref)
    end

    test "Conductor steer result does not advance tasks without a recorded deliverable" do
      run =
        %Run{
          public_id: "monitor-advance-test",
          prompt: "Advance guard test",
          model: "deepseek-flash",
          status: :running
        }
        |> Repo.insert!()

      {:ok, task} =
        Runs.create_task(run.id, %{
          key: "draft",
          title: "Draft memo",
          assignee_key: "maker",
          status: :running,
          result_seq: nil
        })

      {:ok, _} =
        Runs.create_agent(run.id, %{
          key: "maker",
          name: "Maker",
          role: :worker,
          model: "deepseek-flash",
          color: "#2F6B5E",
          status: :waiting
        })

      board =
        start_supervised!({Board.Server, run: run, name: Apiary.Swarm.Names.board(run.public_id)})

      ref = make_ref()

      state = %{
        run: run,
        public_id: run.public_id,
        board: board,
        agent_supervisor: nil,
        plan: %{verifier_covers: ["draft"]},
        tasks: %{"draft" => task},
        agents: %{},
        agent_monitors: %{},
        active: MapSet.new(),
        agent_tasks: %{},
        queue: [],
        wakes: %{},
        wake_agents: MapSet.new(),
        verifier_questions: 0,
        verifier_wake_agents: MapSet.new(),
        pending_human_messages: [],
        spin_counts: %{},
        fail_retries: %{},
        redispatch_refs: %{},
        task_pids: %{},
        steer_ref: ref,
        verify_backoff_ref: nil,
        synthesizing: false,
        followup_ref: nil,
        status: :running
      }

      reply = {:ok, %{text: Jason.encode!(%{action: "continue", advance_tasks: ["draft"]})}}
      {:noreply, next_state} = Conductor.handle_info({ref, reply}, state)

      assert next_state.tasks["draft"].status == :running
      assert Repo.get!(Task, task.id).status == :running
    end
  end
end
