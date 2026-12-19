defmodule Apiary.Swarm.Conductor do
  @moduledoc """
  Per-run scheduler. It plans once, dispatches tasks under a concurrency cap,
  handles evidence-based completion, and kills runs that exceed a budget or stall.

  It does not write messages itself except as the coordinator identity, and it
  records verification separately from task completion.
  """

  use GenServer, restart: :temporary

  alias Apiary.{Board, Runs}
  alias Apiary.LLM
  alias Apiary.LLM.Request

  alias Apiary.Swarm.{
    Agent,
    Budget,
    Followup,
    Monitor,
    Names,
    Plan,
    Prompts,
    Scheduler,
    Synthesis,
    Verification
  }

  require Logger

  @colors ~w(#3B4C7A #5A3B7A #2F6B5E #7A5A2F #7A3B4C #2F5B7A #6B6B2F #4C7A3B)
  @names %{
    "scout" => "Scout",
    "maker" => "Maker",
    "critic" => "Critic",
    "verifier" => "Vera",
    "orchestra" => "Orion",
    "you" => "You"
  }
  @stall_warn_ms 180_000
  @stall_fail_ms 480_000
  @turn_nudge_threshold 4
  @max_turns_before_verify 6

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  def stop(public_id), do: GenServer.call(Names.conductor(public_id), :stop, 5_000)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    run = Keyword.fetch!(opts, :run)

    state = %{
      run: run,
      public_id: run.public_id,
      board: Keyword.fetch!(opts, :board),
      agent_supervisor: Keyword.fetch!(opts, :agent_supervisor),
      plan: nil,
      tasks: %{},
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
      turns_since_steer: 0,
      steers_used: 0,
      last_steer_at: nil,
      pending_steer_reason: nil,
      retry_counts: %{},
      seen_queries: %{},
      task_turns: %{},
      steer_ref: nil,
      verify_dispatched: false,
      verify_backoff_ref: nil,
      synthesizing: false,
      summary_posted: false,
      summary_ref: nil,
      reap_ref: nil,
      reap_token: nil,
      stall_ref: nil,
      status: :planning,
      last_activity: now(),
      last_progress: now(),
      stall_warned: false,
      plan_ref: nil,
      plan_retries: 0,
      followup_ref: nil,
      pending_followup_payload: nil,
      followup_backup: nil,
      task_pids: %{},
      resume: Keyword.get(opts, :resume, false)
    }

    {:ok, state, {:continue, :setup}}
  end

  @impl true
  def handle_continue(:setup, %{resume: true} = state) do
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(state.public_id))

    existing_agents = Runs.list_agents(state.run.id)
    agents_map = Map.new(existing_agents, &{&1.key, &1})

    with {:ok, coordinator} <- ensure_agent(state, "orchestra", :coordinator),
         {:ok, human} <- ensure_agent(state, "you", :human) do
      agents =
        agents_map
        |> Map.put("orchestra", coordinator)
        |> Map.put("you", human)

      Enum.each(agents, fn {_key, agent} -> board_register(state, agent) end)

      tasks = Runs.list_tasks(state.run.id)
      plan = Followup.reconstruct_plan(state.run, tasks)
      tasks_map = Map.new(tasks, &{&1.key, &1})

      {reap_ref, reap_token} = schedule_reap(state, :complete)

      {:noreply,
       Map.merge(state, %{
         agents: agents,
         tasks: tasks_map,
         plan: plan,
         status: :complete,
         summary_posted: true,
         reap_ref: reap_ref,
         reap_token: reap_token
       })}
    else
      {:error, reason} ->
        {:noreply, finish(state, :failed, "Could not resume run: #{reason}")}
    end
  end

  def handle_continue(:setup, state) do
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(state.public_id))
    Apiary.Swarm.RunMonitor.watch(self(), state.public_id)

    with {:ok, coordinator} <- ensure_agent(state, "orchestra", :coordinator),
         _ <-
           Runs.update_agent(coordinator, %{
             status: :working,
             current_activity: "Planning the split"
           }),
         coordinator <- Runs.get_agent(state.run.id, "orchestra") || coordinator,
         :ok <- board_register_ok(state, coordinator),
         {:ok, human} <- ensure_agent(state, "you", :human),
         :ok <- board_register_ok(state, human) do
      stall_ref = Process.send_after(self(), :stall_check, 15_000)
      send(self(), :plan)
      {:noreply, %{state | stall_ref: stall_ref} |> put_in([:agents, "orchestra"], coordinator)}
    else
      {:error, reason} ->
        {:noreply, finish(state, :failed, "Could not initialize run: #{reason}")}
    end
  end

  @impl true
  def handle_call(:stop, _from, state) do
    state = finish(state, :stopped, "Stopped by the user.")
    {:reply, :ok, state}
  end

  def handle_call(:state, _from, state), do: {:reply, state, state}

  @impl true
  def handle_info(:plan, %{status: :planning} = state) do
    request =
      Request.new(
        :plan,
        state.run.model,
        Prompts.plan_messages(state.run.prompt, Budget.get(:max_agents))
      )

    task =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        Budget.complete(state.run, request)
      end)

    {:noreply, track_task_pid(%{state | plan_ref: task.ref}, task)}
  end

  def handle_info({ref, result}, %{plan_ref: ref, status: :planning} = state) do
    Process.demonitor(ref, [:flush])
    handle_plan_result(drop_task_pid(%{state | plan_ref: nil}, ref), result)
  end

  def handle_info({ref, _result}, %{plan_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, drop_task_pid(%{state | plan_ref: nil}, ref)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{plan_ref: ref, status: :planning} = state
      ) do
    handle_plan_result(
      drop_task_pid(%{state | plan_ref: nil}, ref),
      {:error, {:planner_down, reason}}
    )
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{plan_ref: ref} = state) do
    {:noreply, drop_task_pid(%{state | plan_ref: nil}, ref)}
  end

  def handle_info({:draft, _key, _preview}, state) do
    {:noreply, %{state | last_activity: now()}}
  end

  def handle_info({:agent_status, key, _snapshot}, state) do
    if key == "orchestra" do
      {:noreply, state}
    else
      {:noreply, %{state | last_activity: now()}}
    end
  end

  def handle_info({:message, payload}, state) do
    ts = now()

    state =
      if payload.sender_key == "orchestra" do
        state
      else
        %{state | last_activity: ts}
      end
      |> Monitor.observe_message(payload, ts)

    state =
      if state.status == :running do
        unblock_on_answer(state, payload)
      else
        state
      end

    conversational =
      payload.sender_key != "orchestra" and
        payload.kind in [:answer, :critique, :proposal, :question]

    state =
      cond do
        payload.sender_key == "you" ->
          handle_human_message(state, payload)

        conversational and state.status == :running and payload.sender_key != "verifier" ->
          maybe_queue_wakes(state, payload)

        true ->
          state
      end

    {:noreply, maybe_start_steer(state)}
  end

  def handle_info({ref, result}, %{summary_ref: ref, status: :running} = state) do
    Process.demonitor(ref, [:flush])
    handle_summary_result(drop_task_pid(%{state | summary_ref: nil}, ref), result)
  end

  def handle_info({ref, _result}, %{summary_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, drop_task_pid(%{state | summary_ref: nil}, ref)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{summary_ref: ref, status: :running} = state
      ) do
    handle_summary_result(
      drop_task_pid(%{state | summary_ref: nil}, ref),
      {:error, {:summary_down, reason}}
    )
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{summary_ref: ref} = state) do
    {:noreply, drop_task_pid(%{state | summary_ref: nil}, ref)}
  end

  def handle_info({:turn_done, key, task_key, payload, turn, mode}, state)
      when is_binary(task_key) or is_nil(task_key) do
    if state.status == :running do
      handle_turn_done(state, key, task_key, payload, turn, mode)
    else
      {:noreply, state}
    end
  end

  def handle_info({:turn_done, key, payload, turn, mode}, state) do
    if state.status == :running do
      {task_key, state} = take_agent_task(state, key)
      handle_turn_done(state, key, task_key, payload, turn, mode)
    else
      {:noreply, state}
    end
  end

  def handle_info({:verify_done, _key, verdicts, payload}, state) do
    if state.status == :running do
      {_tk, state} = take_agent_task(state, "verifier")

      state =
        state
        |> Map.merge(%{
          active: MapSet.delete(state.active, "verifier"),
          wake_agents: MapSet.delete(Map.get(state, :wake_agents, MapSet.new()), "verifier"),
          verifier_wake_agents: MapSet.new(),
          last_activity: now(),
          stall_warned: false,
          wakes: %{}
        })

      state = apply_verdicts(state, verdicts, payload)
      state = state |> check_caps() |> dispatch()
      {:noreply, check_completion(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:turn_failed, key, task_key, reason}, state) do
    if state.status == :running do
      handle_turn_failed(state, key, task_key, reason)
    else
      {:noreply, state}
    end
  end

  def handle_info({:turn_failed, key, reason}, state) do
    if state.status == :running do
      {task_key, state} = take_agent_task(state, key)
      handle_turn_failed(state, key, task_key, reason)
    else
      {:noreply, state}
    end
  end

  def handle_info({:agent_exhausted, key, reason}, state) do
    if state.status != :running do
      {:noreply, state}
    else
      state = %{
        state
        | active: MapSet.delete(state.active, key),
          wake_agents: MapSet.delete(Map.get(state, :wake_agents, MapSet.new()), key),
          last_activity: now()
      }

      {task_key, state} = take_agent_task(state, key)

      state =
        case task_by_key(state, task_key) || Scheduler.task_for_agent(state, key) do
          %{status: s} = task when s in [:running, :ready, :pending] ->
            next_status = if is_nil(task.result_seq), do: :blocked, else: :awaiting_verify
            state = put_task(state, task, %{status: next_status})
            if next_status == :awaiting_verify, do: rearm_verifier(state), else: state

          _ ->
            state
        end

      post_system(state, "#{handle(key)} reached soft limit (#{reason}); advancing.")
      {:noreply, state |> check_caps() |> dispatch() |> check_completion()}
    end
  end

  def handle_info({ref, result}, %{steer_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    state = drop_task_pid(%{state | steer_ref: nil}, ref)

    if state.status == :running do
      {:noreply, handle_steer_result(state, result) |> check_caps()}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{steer_ref: ref} = state) do
    {:noreply, drop_task_pid(%{state | steer_ref: nil}, ref)}
  end

  def handle_info({ref, result}, %{followup_ref: ref, status: :running} = state) do
    Process.demonitor(ref, [:flush])
    state = drop_task_pid(%{state | followup_ref: nil}, ref) |> check_caps()

    if state.status == :running,
      do: handle_followup_result(state, result),
      else: {:noreply, state}
  end

  def handle_info({ref, _result}, %{followup_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, drop_task_pid(%{state | followup_ref: nil, pending_followup_payload: nil}, ref)}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{followup_ref: ref, status: :running} = state
      ) do
    handle_followup_result(
      drop_task_pid(%{state | followup_ref: nil}, ref),
      {:error, {:followup_down, reason}}
    )
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{followup_ref: ref} = state) do
    {:noreply, drop_task_pid(%{state | followup_ref: nil, pending_followup_payload: nil}, ref)}
  end

  def handle_info({:redispatch, task_key}, state) do
    redispatch_refs = Map.delete(Map.get(state, :redispatch_refs, %{}), task_key)
    state = %{state | redispatch_refs: redispatch_refs}

    if state.status == :running do
      {:noreply, state |> check_caps() |> dispatch() |> check_completion()}
    else
      {:noreply, state}
    end
  end

  def handle_info(:dispatch_after_backoff, state) do
    state = Map.put(state, :verify_backoff_ref, nil)

    if state.status == :running do
      {:noreply, state |> check_caps() |> dispatch() |> check_completion()}
    else
      {:noreply, state}
    end
  end

  def handle_info({:reap, token}, %{reap_token: token} = state) when not is_nil(token) do
    if state.status in [:complete, :failed, :capped, :stopped] and state.board != nil do
      Apiary.Swarm.RunMonitor.unwatch(state.public_id)

      Task.Supervisor.start_child(Apiary.TaskSupervisor, fn ->
        Apiary.Runs.terminate_supervisor(state.public_id)
      end)
    end

    {:noreply, Map.merge(state, %{reap_ref: nil, reap_token: nil})}
  end

  def handle_info({:reap, _token}, state), do: {:noreply, state}

  def handle_info(:stall_check, state) do
    if state.status in [:complete, :failed, :capped, :stopped] do
      {:noreply, Map.put(state, :stall_ref, nil)}
    else
      ts = now()
      stall_ref = Process.send_after(self(), :stall_check, 15_000)
      state = Map.put(state, :stall_ref, stall_ref)
      idle = ts - state.last_activity
      progress_idle = Monitor.progress_idle_ms(state, ts)

      coordinator_llm_active? =
        Map.get(state, :synthesizing, false) or
          Map.get(state, :plan_ref) != nil or
          Map.get(state, :followup_ref) != nil

      fail_ms = if coordinator_llm_active?, do: @stall_fail_ms * 2, else: @stall_fail_ms

      cond do
        idle >= fail_ms or progress_idle >= fail_ms ->
          stalled_for = max(idle, progress_idle)

          {:noreply,
           finish(state, :failed, "No progress for #{div(stalled_for, 1000)}s; run stopped.")}

        progress_idle >= @stall_warn_ms and not coordinator_llm_active? and
            not state.stall_warned ->
          post_system(
            state,
            "No substantive progress for #{div(progress_idle, 1000)}s. #{active_label(state)}"
          )

          state =
            state
            |> Map.put(:stall_warned, true)
            |> Monitor.check_progress_stall(coordinator_llm_active?, ts)
            |> maybe_start_steer()

          {:noreply, state}

        true ->
          state =
            state
            |> Monitor.check_progress_stall(coordinator_llm_active?, ts)
            |> maybe_start_steer()

          {:noreply, state}
      end
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(Map.get(state, :agent_monitors, %{}), ref) do
      {nil, _} ->
        {:noreply, state}

      {key, monitors} ->
        state = %{state | agent_monitors: monitors}

        if state.status == :running and MapSet.member?(state.active, key) do
          {task_key, state} = take_agent_task(state, key)
          handle_turn_failed(state, key, task_key, {:agent_down, reason})
        else
          {:noreply, state}
        end
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cancel_timer(Map.get(state, :stall_ref))
    cancel_timer(Map.get(state, :verify_backoff_ref))
    cancel_timer(Map.get(state, :reap_ref))
    cancel_redispatch_timers(state)
    kill_inflight_tasks(state)
    :ok
  end

  # After the agent's bounded format retries, an empty review is an omitted
  # verdict, not a worker turn which can make the verifier wait for itself.
  defp handle_turn_done(state, "verifier", _task_key, nil, _turn, :task) do
    handle_info({:verify_done, "verifier", %{}, nil}, state)
  end

  defp handle_turn_done(state, key, task_key, payload, turn, mode) do
    {assigned_key, state} = take_agent_task(state, key)
    task_key = task_key || assigned_key

    state = %{
      state
      | active: MapSet.delete(state.active, key),
        last_activity: now()
    }

    state =
      state
      |> Map.put(
        :wake_agents,
        MapSet.delete(Map.get(state, :wake_agents, MapSet.new()), key)
      )
      |> Map.put(
        :verifier_wake_agents,
        MapSet.delete(Map.get(state, :verifier_wake_agents, MapSet.new()), key)
      )

    state =
      if mode == :task and is_binary(task_key) do
        task_turns = Map.get(state, :task_turns, %{})
        task_turns = Map.update(task_turns, task_key, 1, &(&1 + 1))
        Map.put(state, :task_turns, task_turns)
      else
        state
      end

    state = Map.put(state, :turns_since_steer, Map.get(state, :turns_since_steer, 0) + 1)

    state =
      if payload == nil do
        counts = Map.get(state, :spin_counts, %{})
        count = Map.get(counts, key, 0) + 1
        state = Map.put(state, :spin_counts, Map.put(counts, key, count))

        if count >= 3 do
          post_system(
            state,
            "#{handle(key)} has produced no post 3 times in a row; focus on one concrete result and cite #seq."
          )

          Map.put(state, :spin_counts, Map.put(Map.get(state, :spin_counts, %{}), key, 0))
        else
          state
        end
      else
        Map.put(state, :spin_counts, Map.delete(Map.get(state, :spin_counts, %{}), key))
      end

    state =
      if payload != nil and mode == :task and is_binary(task_key) do
        Map.put(state, :fail_retries, Map.delete(Map.get(state, :fail_retries, %{}), task_key))
      else
        state
      end

    state =
      if mode == :verifier_question and not is_nil(payload) do
        state |> maybe_queue_wakes(payload) |> Map.update!(:verifier_questions, &(&1 + 1))
      else
        state
      end

    state = update_task_after_turn(state, key, task_key, payload, turn, mode)

    state =
      if mode == :verifier_question,
        do: state,
        else: preempt_wakes_for_verifier(state)

    state = state |> check_caps() |> dispatch() |> maybe_start_steer()
    {:noreply, check_completion(state)}
  end

  defp handle_turn_failed(state, key, task_key, reason) do
    Logger.warning("conductor saw failed turn from #{key}: #{inspect(reason)}")

    state =
      state
      |> Map.merge(%{
        active: MapSet.delete(state.active, key),
        wake_agents: MapSet.delete(Map.get(state, :wake_agents, MapSet.new()), key),
        verifier_wake_agents:
          MapSet.delete(Map.get(state, :verifier_wake_agents, MapSet.new()), key),
        last_activity: now()
      })

    {_, state} = take_agent_task(state, key)
    task = task_by_key(state, task_key)

    cond do
      LLM.Error.auth_error?(reason) ->
        detail = LLM.Error.describe(reason)
        {:noreply, finish(state, :failed, "LLM request failed: #{detail}")}

      match?(%{status: :running}, task) ->
        running_task = task
        retries_map = Map.get(state, :fail_retries, %{})
        retries = Map.get(retries_map, running_task.key, 0)

        state =
          if retries < 3 and (LLM.Error.retryable?(reason) or match?({:agent_down, _}, reason)) do
            state = put_task(state, running_task, %{status: :ready})
            broadcast(state, :tasks_changed)
            delay_base = Application.get_env(:apiary, :turn_retry_backoff_ms, 400)
            delay = max(1, delay_base * (retries + 1))

            detail = LLM.Error.describe(reason) || "agent interrupted"

            post_system(
              state,
              "#{handle(key)}: #{detail}. Retry #{retries + 1}/3 in #{delay} ms."
            )

            old_ref = Map.get(Map.get(state, :redispatch_refs, %{}), running_task.key)
            cancel_timer(old_ref)
            ref = Process.send_after(self(), {:redispatch, running_task.key}, delay)

            %{
              state
              | fail_retries: Map.put(retries_map, running_task.key, retries + 1),
                redispatch_refs:
                  Map.put(Map.get(state, :redispatch_refs, %{}), running_task.key, ref)
            }
            |> Monitor.note_retry(key, detail)
          else
            state = put_task(state, running_task, %{status: :blocked})
            broadcast(state, :tasks_changed)
            state
          end

        {:noreply,
         state |> check_caps() |> dispatch() |> maybe_start_steer() |> check_completion()}

      true ->
        {:noreply, state |> check_caps() |> dispatch() |> check_completion()}
    end
  end

  # -- planning ---------------------------------------------------------------

  defp handle_plan_result(state, {:error, :run_cap}), do: {:noreply, check_caps(state)}

  defp handle_plan_result(state, result) do
    case result do
      {:ok, %{text: text}} ->
        case Plan.parse(text, Budget.get(:max_agents)) do
          {:ok, plan, verify_task} ->
            case setup_plan(state, plan, verify_task) do
              {:ok, next_state} ->
                {:noreply, next_state |> check_caps() |> dispatch()}

              {:error, reason} ->
                {:noreply, finish(state, :failed, reason)}
            end

          {:error, reasons} ->
            {:noreply,
             finish(
               state,
               :failed,
               "The coordinator's plan was rejected: #{Enum.join(reasons, "; ")}"
             )}
        end

      {:ok, _} ->
        {:noreply, finish(state, :failed, "The coordinator returned no plan.")}

      {:error, reason} ->
        retries = Map.get(state, :plan_retries, 0)

        if LLM.Error.retryable?(reason) and retries < 1 do
          delay = Application.get_env(:apiary, :plan_retry_delay_ms, 1_000)

          post_system(
            state,
            "Planning failed: #{LLM.Error.describe(reason)}. Retry 1/1 in #{delay} ms."
          )

          Process.send_after(self(), :plan, delay)
          {:noreply, %{state | plan_retries: retries + 1}}
        else
          Logger.warning("planning failed: #{inspect(reason)}")
          detail = LLM.Error.describe(reason) || inspect(reason)
          {:noreply, finish(state, :failed, "Planning failed: #{detail}")}
        end
    end
  end

  defp setup_plan(state, plan, verify_task) do
    task_specs = plan.tasks ++ [verify_task]

    chips = Map.new(task_specs, fn spec -> {spec.agent, spec.role} end)

    agent_specs =
      [{"orchestra", :coordinator} | Enum.map(task_specs, &{&1.agent, role_for(&1)})]
      |> Enum.uniq_by(&elem(&1, 0))

    agent_setup =
      Enum.reduce_while(agent_specs, {:ok, {%{}, state}}, fn {key, role},
                                                             {:ok, {acc_agents, acc_state}} ->
        case ensure_agent(acc_state, key, role, role_chip: chips[key]) do
          {:ok, agent} ->
            next_agents = Map.put(acc_agents, key, agent)
            next_state = %{acc_state | agents: Map.merge(acc_state.agents, next_agents)}
            {:cont, {:ok, {next_agents, next_state}}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)

    case agent_setup do
      {:error, reason} ->
        {:error, reason}

      {:ok, {agents, _state_acc}} ->
        do_setup_plan(state, plan, task_specs, agents)
    end
  end

  defp do_setup_plan(state, plan, task_specs, agents) do
    Enum.each(agents, fn {_key, agent} -> board_register(state, agent) end)
    broadcast(state, :agents_changed)

    task_insert =
      Enum.reduce_while(task_specs, {:ok, []}, fn spec, {:ok, acc} ->
        attrs = %{
          key: spec.key,
          title: spec.title,
          brief: brief_text(spec),
          owns: spec.owns,
          must_not_touch: spec.must_not_touch,
          done_criteria: spec.done,
          depends_on: spec.depends_on,
          status: :ready,
          assignee_key: spec.agent
        }

        case Runs.create_task(state.run.id, attrs) do
          {:ok, task} ->
            {:cont, {:ok, [task | acc]}}

          {:error, changeset} ->
            {:halt, {:error, "task #{spec.key} insert failed: #{inspect(changeset.errors)}"}}
        end
      end)

    case task_insert do
      {:error, reason} ->
        {:error, reason}

      {:ok, inserted} ->
        tasks = Map.new(inserted, &{&1.key, &1})

        Enum.each(task_specs, fn spec ->
          coordinator_post(state, %{kind: :task, body: task_brief_post(spec), to: [spec.agent]})
        end)

        with {:ok, running_run} <- Runs.set_status(state.run, :running),
             {:ok, run} <-
               Runs.update_run(running_run, %{
                 title: plan.swarm_name,
                 meta: %{
                   "goal" => plan.goal,
                   "done_looks_like" => plan.done_looks_like,
                   "team" => Enum.map(task_specs, & &1.agent),
                   "tasks" =>
                     Enum.map(
                       task_specs,
                       &%{"key" => &1.key, "title" => &1.title, "done" => &1.done}
                     )
                 }
               }) do
          Runs.update_agent_by_key(state.run.id, "orchestra", %{
            status: :working,
            current_activity: "Coordinating #{length(task_specs)} tasks"
          })

          broadcast(
            state,
            {:run_status,
             %{
               status: :running,
               title: plan.swarm_name,
               goal: plan.goal,
               done_looks_like: plan.done_looks_like,
               tasks: Enum.map(task_specs, & &1.key)
             }}
          )

          pending_human = Map.get(state, :pending_human_messages, [])

          next_state =
            %{
              state
              | plan: plan,
                tasks: tasks,
                agents: agents,
                status: :running,
                run: run,
                pending_human_messages: []
            }
            |> Monitor.reset_wave(now())
            |> tap(&broadcast(&1, :tasks_changed))

          next_state =
            Enum.reduce(pending_human, next_state, fn payload, acc ->
              handle_human_message(acc, payload)
            end)

          {:ok, next_state}
        else
          {:error, err} ->
            {:error, "plan status update failed: #{inspect(err)}"}
        end
    end
  end

  # -- dispatch ---------------------------------------------------------------

  defp dispatch(%{status: status} = state) when status != :running, do: state

  defp dispatch(state) do
    if Map.get(state, :synthesizing, false) do
      state
    else
      state = drain_wakes(state)

      if MapSet.size(state.active) >= Budget.get(:max_concurrency) do
        state
      else
        case Scheduler.next_ready(state) do
          nil ->
            state

          task ->
            before = MapSet.size(state.active)
            next = dispatch_task(state, task)

            if MapSet.size(next.active) > before, do: dispatch(next), else: next
        end
      end
    end
  end

  defp drain_wakes(state) do
    case state.queue do
      [{:wake, _key} | _] ->
        before = MapSet.size(state.active)
        next = dispatch_wake(state)

        if MapSet.size(next.active) > before, do: drain_wakes(next), else: next

      _ ->
        state
    end
  end

  defp dispatch_task(state, task) do
    {agent_ok?, state} = ensure_agent_process(state, task.assignee_key)

    case {agent_ok?, Map.get(state.agents, task.assignee_key)} do
      {false, _} ->
        state

      {true, nil} ->
        state

      {true, _agent} ->
        case Runs.claim_task(state.run.id, task.key, task.assignee_key) do
          :ok ->
            task = %{task | status: :running}

            Agent.turn(
              state.public_id,
              task.assignee_key,
              Verification.for_dispatch(task, Map.get(state, :verifier_questions, 0))
            )

            broadcast(state, :tasks_changed)

            %{
              state
              | tasks: Map.put(state.tasks, task.key, task),
                active: MapSet.put(state.active, task.assignee_key),
                agent_tasks: Map.put(state.agent_tasks, task.assignee_key, task.key)
            }

          {:error, :taken} ->
            state
        end
    end
  end

  defp ensure_agent_process(state, key) when key in ["you", "orchestra"], do: {false, state}

  defp ensure_agent_process(state, key) do
    case Registry.lookup(Apiary.AgentRegistry, {state.public_id, key}) do
      [{pid, _}] ->
        {true, monitor_agent(state, key, pid)}

      [] ->
        spec =
          {Agent, run: state.run, public_id: state.public_id, key: key, conductor: self()}

        case DynamicSupervisor.start_child(state.agent_supervisor, spec) do
          {:ok, pid} -> {true, monitor_agent(state, key, pid)}
          {:error, {:already_started, pid}} -> {true, monitor_agent(state, key, pid)}
          _ -> {false, state}
        end
    end
  end

  defp monitor_agent(state, key, pid) when is_pid(pid) do
    monitors = Map.get(state, :agent_monitors, %{})

    if Enum.any?(monitors, fn {_ref, k} -> k == key end) do
      state
    else
      ref = Process.monitor(pid)
      %{state | agent_monitors: Map.put(monitors, ref, key)}
    end
  end

  # -- messages and wakes ----------------------------------------------------

  defp maybe_queue_wakes(state, payload) do
    verifier_question? =
      payload.sender_key == "verifier" and
        payload.kind in [:question, :critique] and
        Verification.questions_left?(Map.get(state, :verifier_questions, 0))

    cond do
      payload.kind not in [:critique, :question] ->
        state

      Scheduler.all_workers_awaiting_verify?(state) and not verifier_question? ->
        %{state | queue: []}

      true ->
        blockers = ["orchestra", payload.sender_key]
        explicit_to = get_in(payload.meta || %{}, ["explicit_to"]) || []

        candidates =
          if explicit_to != [],
            do: List.wrap(explicit_to),
            else: List.wrap(payload.recipients)

        recipients =
          candidates
          |> Enum.reject(&(&1 in blockers))
          |> Enum.filter(fn key ->
            case Map.get(state.agents, key) do
              nil -> false
              agent -> agent.role == :worker
            end
          end)

        {next_state, queued_verifier_keys} =
          Enum.reduce(recipients, {state, []}, fn key, {acc, vkeys} ->
            task = Scheduler.task_for_agent(acc, key)
            wakes_used = Map.get(acc.wakes, key, 0)

            allow_completed_wake? =
              payload.kind in [:critique, :question] and
                (key in explicit_to or payload.kind == :critique)

            cond do
              wakes_used >= 2 and not verifier_question? ->
                {acc, vkeys}

              MapSet.member?(acc.active, key) ->
                {acc, vkeys}

              task && task.status in [:ready, :running] ->
                {acc, vkeys}

              task && task.status in [:awaiting_verify, :done] && not allow_completed_wake? ->
                {acc, vkeys}

              Enum.any?(acc.queue, &(&1 == {:wake, key})) ->
                {acc, vkeys}

              true ->
                updated_acc = %{
                  acc
                  | queue: acc.queue ++ [{:wake, key}],
                    wakes: Map.put(acc.wakes, key, wakes_used + 1)
                }

                vkeys = if verifier_question?, do: [key | vkeys], else: vkeys
                {updated_acc, vkeys}
            end
          end)

        next_state =
          if verifier_question? and queued_verifier_keys != [] do
            next_v_wakes =
              Enum.reduce(
                queued_verifier_keys,
                Map.get(next_state, :verifier_wake_agents, MapSet.new()),
                &MapSet.put(&2, &1)
              )

            next_state
            |> Map.put(:verifier_wake_agents, next_v_wakes)
          else
            next_state
          end

        dispatch_wake(next_state)
    end
  end

  defp preempt_wakes_for_verifier(state) do
    verifier_wakes = Map.get(state, :verifier_wake_agents, MapSet.new())

    if not Map.get(state, :summary_posted, false) and
         Scheduler.all_workers_awaiting_verify?(state) and MapSet.size(verifier_wakes) == 0 do
      Enum.each(Map.get(state, :wake_agents, MapSet.new()), fn key ->
        Agent.cancel(state.public_id, key)
      end)

      %{
        state
        | active: MapSet.difference(state.active, Map.get(state, :wake_agents, MapSet.new())),
          wake_agents: MapSet.new(),
          queue: []
      }
    else
      state
    end
  end

  defp unblock_on_answer(state, payload) do
    if payload.kind != :answer do
      state
    else
      sender_keys =
        state.tasks
        |> Map.values()
        |> Enum.filter(&(&1.assignee_key == payload.sender_key))
        |> MapSet.new(& &1.key)

      if MapSet.size(sender_keys) == 0 do
        state
      else
        Enum.reduce(Map.values(state.tasks), state, fn task, acc ->
          blocked? = task.status == :blocked
          depends_on_sender? = Enum.any?(task.depends_on, &MapSet.member?(sender_keys, &1))

          if blocked? and depends_on_sender? do
            case Runs.update_task(task, %{status: :ready}) do
              {:ok, updated} ->
                broadcast(acc, :tasks_changed)
                put_in(acc.tasks[updated.key], updated)

              _ ->
                acc
            end
          else
            acc
          end
        end)
      end
    end
  end

  defp handle_human_message(%{synthesizing: true} = state, payload) do
    post_system(
      state,
      "Guidance ##{payload.seq} queued. Orion will revise the report before publishing."
    )

    %{state | pending_human_messages: state.pending_human_messages ++ [payload]}
  end

  defp handle_human_message(%{status: :planning} = state, payload) do
    pending = Map.get(state, :pending_human_messages, []) ++ [payload]
    %{state | pending_human_messages: pending}
  end

  defp handle_human_message(%{status: status} = state, _payload)
       when status in [:failed, :capped, :stopped],
       do: state

  defp handle_human_message(state, payload) do
    was_complete? = state.status == :complete

    state =
      if was_complete? do
        cancel_timer(Map.get(state, :reap_ref))
        cancel_timer(Map.get(state, :stall_ref))
        Apiary.Swarm.RunMonitor.watch(self(), state.public_id)

        fresh_run = Runs.get_run!(state.run.id)

        run =
          case Runs.set_status(fresh_run, :running, %{error: nil, completed_at: nil}) do
            {:ok, updated} -> updated
            _ -> fresh_run
          end

        stall_ref = Process.send_after(self(), :stall_check, 15_000)
        broadcast(state, {:run_status, %{status: :running}})

        Map.merge(state, %{
          status: :running,
          run: run,
          reap_ref: nil,
          reap_token: nil,
          stall_ref: stall_ref,
          wakes: %{},
          verifier_questions: 0,
          verifier_wake_agents: MapSet.new()
        })
        |> Monitor.reset_wave(now())
      else
        Map.put(state, :wakes, %{})
      end

    raw_recipients =
      (payload.recipients || [])
      |> List.wrap()
      |> Enum.reject(&(&1 == "you"))

    mentions = Enum.reject(raw_recipients, &(&1 == "orchestra"))

    if was_complete? and (mentions == [] or "orchestra" in raw_recipients) and
         is_nil(Map.get(state, :followup_ref)) do
      start_followup_plan(state, payload)
    else
      wake_human_targets(state, mentions)
    end
  end

  defp wake_human_targets(state, mentions) do
    targets =
      if mentions == [] do
        case Scheduler.lead_agent(state) do
          nil -> []
          key -> [key]
        end
      else
        mentions
      end

    recipients =
      Enum.filter(targets, fn key ->
        case Map.get(state.agents, key) do
          nil -> false
          agent -> agent.role in [:worker, :verifier]
        end
      end)

    Enum.reduce(recipients, state, fn key, acc ->
      cond do
        MapSet.member?(acc.active, key) -> acc
        Enum.any?(acc.queue, &(&1 == {:wake, key})) -> acc
        true -> %{acc | queue: acc.queue ++ [{:wake, key}]}
      end
    end)
    |> dispatch_wake()
    |> dispatch()
  end

  defp start_followup_plan(state, payload) do
    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: :working,
      current_activity: "Planning follow-up updates"
    })

    broadcast(state, :agents_changed)

    tasks = Map.values(state.tasks)
    board = Runs.list_messages(state.run.id, 40)

    request =
      Request.new(
        :followup,
        state.run.model,
        Prompts.followup_messages(state.run, tasks, board, payload, Budget.get(:max_agents))
      )

    polled =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        Budget.complete(state.run, request)
      end)

    Map.merge(state, %{
      followup_ref: polled.ref,
      pending_followup_payload: payload,
      last_activity: now()
    })
    |> track_task_pid(polled)
  end

  defp handle_followup_result(state, {:ok, %{text: text}}) do
    payload = state.pending_followup_payload
    state = Map.put(state, :pending_followup_payload, nil)

    case Plan.extract_json_object(text) do
      {:ok, %{"action" => "rework"} = map} ->
        apply_followup_rework(state, map, payload)

      _ ->
        restore_orchestra_idle(state)
        mentions = followup_mentions(payload)
        {:noreply, wake_human_targets(state, mentions)}
    end
  end

  defp handle_followup_result(state, _reason) do
    payload = state.pending_followup_payload
    state = Map.put(state, :pending_followup_payload, nil)
    restore_orchestra_idle(state)
    mentions = followup_mentions(payload)
    {:noreply, wake_human_targets(state, mentions)}
  end

  defp followup_mentions(nil), do: []

  defp followup_mentions(payload) do
    (payload.recipients || [])
    |> List.wrap()
    |> Enum.reject(&(&1 in ["orchestra", "you"]))
  end

  defp restore_orchestra_idle(state) do
    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: :working,
      current_activity: "Coordinating"
    })

    broadcast(state, :agents_changed)
  end

  defp apply_followup_rework(state, map, payload) do
    followup_body = (payload && payload.body) || ""
    directive = safe_string(map["directive"], followup_body)
    say = safe_string(map["say"], "")
    task_updates = if is_map(map["task_updates"]), do: map["task_updates"], else: %{}
    backup_tasks = state.tasks

    {reopen_set, new_specs} =
      Followup.rework_plan(Map.values(state.tasks), map, Budget.get(:max_agents))

    state = create_followup_tasks(state, new_specs)

    new_research_keys =
      new_specs
      |> Enum.filter(&(&1.depends_on == []))
      |> Enum.map(& &1.key)

    state =
      reopen_tasks_for_followup(state, reopen_set, task_updates, directive, new_research_keys)

    updated_plan = Followup.update_plan_for_followup(state.plan, state.tasks, new_specs)
    state = %{state | plan: updated_plan}
    state = rearm_verifier_for_followup(state, updated_plan.verifier_covers)

    meta =
      (state.run.meta || %{})
      |> Map.delete("stage")
      |> Map.put("followup_request", followup_body)
      |> Map.put("coordinator_directive", directive)
      |> Map.put(
        "team",
        state.tasks |> Map.values() |> Enum.map(& &1.assignee_key) |> Enum.uniq()
      )
      |> Map.put(
        "tasks",
        state.tasks
        |> Map.values()
        |> Enum.sort_by(& &1.id)
        |> Enum.map(&%{"key" => &1.key, "title" => &1.title, "done" => &1.done_criteria})
      )

    state =
      case Runs.update_run(state.run, %{meta: meta}) do
        {:ok, updated_run} -> %{state | run: updated_run}
        _ -> state
      end

    reopened_assignees =
      reopen_set
      |> MapSet.to_list()
      |> Enum.map(&state.tasks[&1])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(& &1.assignee_key)

    target_agents = Enum.uniq(reopened_assignees ++ Enum.map(new_specs, & &1.agent))

    notice =
      if say != "",
        do: say,
        else:
          "Updating #{Enum.map_join(target_agents, ", ", &handle/1)} to address your follow-up."

    coordinator_post(state, %{kind: :status, body: notice, to: target_agents})

    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: :working,
      current_activity: "Coordinating follow-up updates"
    })

    broadcast(state, :agents_changed)
    broadcast(state, :tasks_changed)

    state =
      Map.merge(state, %{
        summary_posted: false,
        verify_dispatched: false,
        wakes: %{},
        verifier_questions: 0,
        verifier_wake_agents: MapSet.new(),
        followup_backup: backup_tasks
      })
      |> Monitor.reset_wave(now())
      |> check_caps()
      |> dispatch()

    {:noreply, check_completion(state)}
  end

  defp create_followup_tasks(state, []), do: state

  defp create_followup_tasks(state, specs) do
    Enum.reduce(specs, state, fn spec, acc ->
      with {:ok, agent} <- ensure_agent(acc, spec.agent, role_for(spec), role_chip: spec.role),
           :ok <- board_register_ok(acc, agent),
           {:ok, task} <-
             Runs.create_task(acc.run.id, %{
               key: spec.key,
               title: spec.title,
               brief: brief_text(spec),
               owns: spec.owns,
               must_not_touch: spec.must_not_touch,
               done_criteria: spec.done,
               depends_on: spec.depends_on,
               status: :ready,
               assignee_key: spec.agent
             }) do
        body = task_brief_post(spec)
        coordinator_post(acc, %{kind: :task, body: body, to: [spec.agent]})

        %{
          acc
          | agents: Map.put(acc.agents, agent.key, agent),
            tasks: Map.put(acc.tasks, task.key, task)
        }
      else
        _ -> acc
      end
    end)
  end

  defp task_brief_post(spec) do
    """
    **Brief — #{spec.title}** — #{handle(spec.agent)}

    - You own: #{join(spec.owns, "the work described")}
    - Do not touch: #{join(spec.must_not_touch, "other agents' work")}
    - Done looks like: #{spec.done || "a complete answer"}

    Post your result here and mention the next agent. Search iteratively
    if current facts matter.
    """
  end

  defp reopen_tasks_for_followup(state, reopen_set, task_updates, directive, new_research_keys) do
    Enum.reduce(reopen_set, state, fn key, acc ->
      case Map.get(acc.tasks, key) do
        nil ->
          acc

        task ->
          brief_update = safe_string(Map.get(task_updates, key), directive)

          clean_meta =
            (task.meta || %{})
            |> Map.drop([
              "verification",
              "verifier_feedback",
              "turn_nudge",
              "verified_with_caveats",
              "verifier_caveat"
            ])
            |> Map.put("followup_brief", brief_update)

          # Ensure a reopened downstream synthesis task waits for any newly spawned researchers
          deps =
            if List.wrap(task.depends_on) != [] and new_research_keys != [] do
              Enum.uniq(task.depends_on ++ Enum.reject(new_research_keys, &(&1 == key)))
            else
              List.wrap(task.depends_on)
            end

          acc =
            put_task(acc, task, %{
              status: :ready,
              verify_attempts: 0,
              result_seq: nil,
              depends_on: deps,
              meta: clean_meta
            })

          Runs.update_agent_by_key(acc.run.id, task.assignee_key, %{
            status: :queued,
            current_activity: "Queued for follow-up"
          })

          %{
            acc
            | task_turns: Map.put(Map.get(acc, :task_turns, %{}), key, 0),
              fail_retries: Map.put(Map.get(acc, :fail_retries, %{}), key, 0),
              spin_counts: Map.delete(Map.get(acc, :spin_counts, %{}), task.assignee_key)
          }
      end
    end)
  end

  defp rearm_verifier_for_followup(state, covers) do
    case Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier")) do
      nil ->
        state

      task ->
        Runs.update_agent_by_key(state.run.id, "verifier", %{
          status: :queued,
          current_activity: "Waiting for updates"
        })

        put_task(state, task, %{status: :ready, depends_on: covers})
    end
  end

  defp dispatch_wake(state) do
    case state.queue do
      [{:wake, key} | rest] ->
        if MapSet.size(state.active) >= Budget.get(:max_concurrency) do
          state
        else
          {agent_ok?, state} = ensure_agent_process(state, key)

          case {agent_ok?, Map.get(state.agents, key)} do
            {true, _agent} ->
              Agent.turn(state.public_id, key, nil, :wake)

              %{
                state
                | queue: rest,
                  active: MapSet.put(state.active, key),
                  wake_agents: MapSet.put(Map.get(state, :wake_agents, MapSet.new()), key)
              }

            _ ->
              %{state | queue: rest}
          end
        end

      _ ->
        state
    end
  end

  # -- task state -------------------------------------------------------------

  defp update_task_after_turn(state, _key, task_key, _payload, _turn, :verifier_question) do
    task =
      task_by_key(state, task_key) ||
        Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier"))

    if task do
      state = put_task(state, task, %{status: :ready})
      broadcast(state, :tasks_changed)

      if MapSet.size(state.verifier_wake_agents) > 0,
        do: state,
        else: schedule_verify_backoff(state)
    else
      state
    end
  end

  defp update_task_after_turn(state, key, task_key, payload, turn, :wake) do
    task =
      case task_by_key(state, task_key) do
        %{assignee_key: ^key} = own_task -> own_task
        _ -> Scheduler.task_for_agent(state, key)
      end

    body_len =
      if payload, do: String.length(String.trim(to_string(Map.get(payload, :body, "")))), else: 0

    substantive_reply? =
      Verification.deliverable?(payload, turn) and payload.kind in [:proposal, :answer] and
        body_len >= 50

    cond do
      task && task.status == :blocked && turn.status == :done &&
          Verification.deliverable?(payload, turn) ->
        state =
          put_task(state, task, %{status: :awaiting_verify, result_seq: payload.seq})
          |> rearm_verifier()

        broadcast(state, :tasks_changed)
        state

      task && task.status == :awaiting_verify && substantive_reply? ->
        state = put_task(state, task, %{result_seq: payload.seq})
        broadcast(state, :tasks_changed)
        state

      true ->
        state
    end
  end

  defp update_task_after_turn(state, key, task_key, payload, turn, _mode) do
    case task_by_key(state, task_key) || Scheduler.task_for_agent(state, key) do
      nil ->
        state

      task ->
        new_status =
          case turn.status do
            :done -> :awaiting_verify
            :blocked -> :blocked
            _ -> if task.status == :running, do: :ready, else: task.status
          end

        body_len =
          if payload,
            do: String.length(String.trim(to_string(Map.get(payload, :body, "")))),
            else: 0

        substantive? =
          Verification.deliverable?(payload, turn) and
            (turn.status == :done or body_len >= 200)

        result_seq = if substantive?, do: payload.seq, else: task.result_seq

        turns = Map.get(Map.get(state, :task_turns, %{}), task.key, 0)

        {new_status, meta, stalled_no_deliverable?} =
          cond do
            new_status == :ready and result_seq != nil and turns >= @max_turns_before_verify ->
              {:awaiting_verify, Map.delete(task.meta || %{}, "turn_nudge"), false}

            new_status == :ready and result_seq == nil and turns >= @max_turns_before_verify ->
              {:blocked, Map.delete(task.meta || %{}, "turn_nudge"), true}

            new_status == :ready and turns >= @turn_nudge_threshold ->
              {new_status,
               Map.put(
                 task.meta || %{},
                 "turn_nudge",
                 "Wrap up your findings now and set \"status\": \"done\" on your next turn with your complete deliverable."
               ), false}

            new_status in [:awaiting_verify, :done] ->
              {new_status, Map.delete(task.meta || %{}, "turn_nudge"), false}

            true ->
              {new_status, task.meta || %{}, false}
          end

        case Runs.update_task(task, %{status: new_status, result_seq: result_seq, meta: meta}) do
          {:ok, updated} ->
            state = put_in(state.tasks[updated.key], updated)

            state =
              if task_progressed?(task, updated) do
                state
                |> Monitor.mark_progress(now())
                |> Monitor.clear_retries(updated.assignee_key)
              else
                state
              end

            state = Monitor.observe_task_turn(state, updated, turns)

            state =
              if new_status == :awaiting_verify do
                rearm_verifier(state)
              else
                state
              end

            if stalled_no_deliverable? and state.board != nil do
              post_system(
                state,
                "Task `#{task.key}` produced no substantive deliverable after #{turns} turns; marking blocked."
              )
            end

            broadcast(state, :tasks_changed)
            state

          _ ->
            state
        end
    end
  end

  defp maybe_start_steer(state) do
    ts = now()

    case Monitor.steer_decision(state, ts) do
      :skip ->
        state

      {:steer, reason} ->
        board = Runs.list_messages(state.run.id, 20)
        tasks = Map.values(state.tasks)

        request =
          Request.new(
            :steer,
            state.run.model,
            Prompts.steer_messages(state.run, tasks, board, reason)
          )

        polled =
          Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
            Budget.complete(state.run, request)
          end)

        state
        |> Monitor.mark_steered(polled.ref, ts)
        |> track_task_pid(polled)
    end
  end

  defp handle_steer_result(state, {:ok, %{text: text}}) do
    case Plan.extract_json_object(text) do
      {:ok, map} ->
        action = safe_string(map["action"], "continue")
        say = safe_string(map["say"], "")
        to = map["to"] |> List.wrap() |> Enum.filter(&is_binary/1)

        advance_keys =
          case action do
            "advance_to_verify" ->
              state.tasks
              |> Map.values()
              |> Enum.filter(&(&1.assignee_key != "verifier" and &1.result_seq != nil))
              |> Enum.map(& &1.key)

            _ ->
              List.wrap(map["advance_tasks"] || [])
          end

        state =
          if say != "" and action in ["redirect", "advance_to_verify"] do
            coordinator_post(state, %{kind: :status, body: say, to: to})
            meta = Map.put(state.run.meta || %{}, "coordinator_directive", say)

            case Runs.update_run(state.run, %{meta: meta}) do
              {:ok, run} -> %{state | run: run}
              _ -> state
            end
          else
            state
          end

        state =
          Enum.reduce(advance_keys, state, fn key, acc ->
            case Map.get(acc.tasks, key) do
              %{
                assignee_key: assignee,
                status: status,
                result_seq: result_seq
              } = task
              when assignee != "verifier" and status in [:ready, :running, :blocked] and
                     not is_nil(result_seq) ->
                acc = put_task(acc, task, %{status: :awaiting_verify}) |> rearm_verifier()
                broadcast(acc, :tasks_changed)
                acc

              _ ->
                acc
            end
          end)

        state
        |> Map.put(:wakes, %{})
        |> preempt_wakes_for_verifier()
        |> dispatch()

      {:error, reason} ->
        Logger.warning("ignoring unparsable steer output (#{inspect(reason)})")
        state
    end
  end

  defp handle_steer_result(state, _), do: state

  defp apply_verdicts(state, verdicts, payload) do
    covers = state.plan.verifier_covers
    feedback = payload && payload.body

    {state, needs_backoff?} =
      Enum.reduce(covers, {state, false}, fn key, {acc, backoff?} ->
        task = Map.fetch!(acc.tasks, key)

        case Verification.review(task, Map.get(verdicts, key), feedback) do
          :keep ->
            {acc, backoff?}

          {action, attrs} ->
            acc = put_task(acc, task, attrs)

            acc =
              if action == :rework do
                Map.put(acc, :task_turns, Map.put(Map.get(acc, :task_turns, %{}), key, 0))
              else
                acc
              end

            if action == :retry do
              post_system(
                acc,
                "Verifier omitted a verdict for #{key}. Retry #{attrs.verify_attempts}/2: requesting an explicit decision."
              )
            end

            if action == :resolve and Verification.outcome(acc.tasks[key]) != :verified do
              post_system(
                acc,
                "Task #{key} ended review without a verified result after #{attrs.verify_attempts} rounds."
              )
            end

            {acc, backoff? or action == :retry}
        end
      end)

    state =
      case Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier")) do
        nil ->
          broadcast(state, :tasks_changed)
          state

        task ->
          # Re-open the verifier only when a covered task returned to worker remediation or still awaits verify.
          all_resolved =
            Enum.all?(covers, fn key ->
              case Map.get(state.tasks, key) do
                nil -> false
                t -> t.status in [:done, :failed, :blocked]
              end
            end)

          status = if all_resolved, do: :done, else: :ready
          state = put_task(state, task, %{status: status})
          broadcast(state, :tasks_changed)
          state
      end

    if needs_backoff?, do: schedule_verify_backoff(state), else: state
  end

  defp schedule_verify_backoff(state) do
    cancel_timer(Map.get(state, :verify_backoff_ref))
    ms = Application.get_env(:apiary, :verify_backoff_ms, 1_000)

    if ms > 0 do
      ref = Process.send_after(self(), :dispatch_after_backoff, ms)
      Map.put(state, :verify_backoff_ref, ref)
    else
      Map.put(state, :verify_backoff_ref, nil)
    end
  end

  defp rearm_verifier(state) do
    case Enum.find(
           Map.values(state.tasks),
           &(&1.assignee_key == "verifier" and &1.status == :done)
         ) do
      nil ->
        state

      task ->
        put_task(state, task, %{status: :ready})
    end
  end

  defp put_task(state, task, attrs) do
    case Runs.update_task(task, attrs) do
      {:ok, updated} ->
        state = put_in(state.tasks[updated.key], updated)

        if task_progressed?(task, updated) do
          state
          |> Monitor.mark_progress(now())
          |> Monitor.clear_retries(updated.assignee_key)
        else
          state
        end

      {:error, reason} ->
        Logger.warning("failed updating task #{task.key}: #{inspect(reason)}")
        state
    end
  end

  defp task_progressed?(before, updated) do
    (updated.result_seq != before.result_seq and not is_nil(updated.result_seq)) or
      (updated.status in [:awaiting_verify, :done] and updated.status != before.status)
  end

  defp take_agent_task(state, key) do
    {task_key, agent_tasks} = Map.pop(state.agent_tasks, key)
    {task_key, %{state | agent_tasks: agent_tasks}}
  end

  defp task_by_key(_state, nil), do: nil
  defp task_by_key(state, key), do: Map.get(state.tasks, key)

  # -- caps, completion, finish ----------------------------------------------

  defp check_caps(%{status: status} = state) when status not in [:planning, :running], do: state

  defp check_caps(state) do
    run = Runs.get_run!(state.run.id)

    cond do
      Budget.run_exhausted?(run) ->
        finish(
          state,
          :capped,
          "Run token budget exhausted (#{run.tokens_in + run.tokens_out} tokens)."
        )

      Budget.messages_exhausted?(run) ->
        finish(state, :capped, "Message cap reached (#{run.message_count}).")

      true ->
        %{state | run: run}
    end
  end

  defp check_completion(%{status: status} = state)
       when status in [:complete, :failed, :capped, :stopped],
       do: state

  defp check_completion(state) do
    if Map.get(state, :synthesizing, false) or Map.get(state, :followup_ref) != nil do
      state
    else
      all_tasks = Map.values(state.tasks)
      worker_tasks = Enum.reject(all_tasks, &(&1.assignee_key == "verifier"))
      terminal = [:done, :failed, :blocked]

      cond do
        worker_tasks != [] and Enum.all?(worker_tasks, &(&1.status in terminal)) and
            MapSet.size(state.active) == 0 ->
          any_deliverable? = Enum.any?(worker_tasks, &(not is_nil(&1.result_seq)))
          all_done? = Enum.all?(worker_tasks, &(&1.status == :done))

          cond do
            Map.get(state, :summary_posted, false) and (all_done? or any_deliverable?) ->
              finish(state, :complete, nil)

            (all_done? or any_deliverable?) and state.board == nil ->
              finish(state, :complete, nil)

            Followup.failed_rework?(state, worker_tasks) ->
              state = Followup.restore_followup_backup(state)

              if state.board != nil do
                coordinator_post(state, %{
                  kind: :status,
                  body: "Follow-up rework could not be completed; keeping the previous report.",
                  to: []
                })
              end

              state
              |> Map.put(:summary_posted, true)
              |> Map.put(:followup_backup, nil)
              |> finish(:complete, nil, Map.put(state.run.meta, "report_retained", true))

            all_done? or any_deliverable? ->
              start_synthesis(state)

            true ->
              failed = Enum.count(worker_tasks, &(&1.status != :done))
              finish(state, :failed, "#{failed} task(s) could not be completed.")
          end

        MapSet.size(state.active) == 0 and state.queue == [] and
          Map.get(state, :verify_backoff_ref) == nil and
          map_size(Map.get(state, :redispatch_refs, %{})) == 0 and
          Budget.get(:max_concurrency) > 0 and
          state.board != nil and Scheduler.next_ready(state) == nil and
            Enum.any?(
              all_tasks,
              &(&1.status in [:awaiting_verify, :blocked, :failed, :pending, :ready])
            ) ->
          reason =
            if Enum.any?(
                 all_tasks,
                 &(&1.assignee_key == "verifier" and &1.status in [:blocked, :failed])
               ) do
              "Verification could not finish. Check the verifier's last signal, model configuration and limits."
            else
              Scheduler.deadlock_reason(all_tasks)
            end

          finish(state, :failed, reason)

        true ->
          state
      end
    end
  end

  defp start_synthesis(state) do
    state =
      case Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier")) do
        nil ->
          state

        task ->
          state = put_task(state, task, %{status: :done})
          broadcast(state, :tasks_changed)
          state
      end

    meta = Map.put(state.run.meta || %{}, "stage", "synthesizing")

    state =
      case Runs.update_run(state.run, %{meta: meta}) do
        {:ok, updated_run} -> %{state | run: updated_run}
        _ -> state
      end

    run = state.run

    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: :working,
      current_activity: "Synthesizing final deliverable"
    })

    broadcast(state, :agents_changed)
    broadcast(state, {:run_status, %{status: :running, stage: :synthesizing}})

    tasks = Map.values(state.tasks)

    task =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        Synthesis.generate(run, tasks)
      end)

    Map.merge(state, %{synthesizing: true, summary_ref: task.ref, last_activity: now()})
    |> track_task_pid(task)
  end

  defp handle_summary_result(state, result) do
    state = check_caps(state)

    cond do
      state.status != :running ->
        {:noreply, state}

      state.pending_human_messages != [] ->
        # Coalesce guidance received while this immutable request was in flight.
        meta = state.run.meta || %{}

        guidance =
          [meta["followup_request"] | Enum.map(state.pending_human_messages, & &1.body)]
          |> Enum.reject(&is_nil/1)
          |> Enum.join("\n\n")

        {:ok, run} =
          Runs.update_run(state.run, %{meta: Map.put(meta, "followup_request", guidance)})

        {:noreply, start_synthesis(%{state | run: run, pending_human_messages: []})}

      true ->
        case Synthesis.publish(state.run, Map.values(state.tasks), result) do
          {:ok, meta} ->
            {:noreply, finish(%{state | summary_posted: true}, :complete, nil, meta)}

          {:error, reason} ->
            {:noreply, finish(state, :failed, reason)}
        end
    end
  end

  defp finish(%{status: status} = state, _new_status, _reason)
       when status in [:complete, :failed, :capped, :stopped],
       do: state

  defp finish(state, status, reason), do: finish(state, status, reason, state.run.meta || %{})

  defp finish(state, status, reason, meta) do
    cancel_timer(Map.get(state, :stall_ref))
    cancel_timer(Map.get(state, :verify_backoff_ref))
    cancel_timer(Map.get(state, :reap_ref))
    cancel_redispatch_timers(state)
    kill_inflight_tasks(state)

    state.agents
    |> Map.keys()
    |> Task.async_stream(
      fn key -> Agent.cancel(state.public_id, key) end,
      max_concurrency: 6,
      timeout: 2_000,
      on_timeout: :kill_task
    )
    |> Stream.run()

    cleaned_meta = Map.delete(meta, "stage")

    cleaned_meta =
      if Enum.any?(Runs.list_agents(state.run.id), &get_in(&1.meta || %{}, ["usage_estimated"])) do
        Map.put(cleaned_meta, "usage_estimated", true)
      else
        cleaned_meta
      end

    if reason, do: post_system(state, reason, :status)

    tasks =
      if status != :complete do
        Enum.reduce(Map.values(state.tasks), state.tasks, fn task, acc ->
          if task.status in [:pending, :ready, :running, :awaiting_verify] do
            case Runs.update_task(task, %{status: :blocked}) do
              {:ok, updated} -> Map.put(acc, updated.key, updated)
              _ -> acc
            end
          else
            acc
          end
        end)
      else
        state.tasks
      end

    worker_tasks = Map.values(tasks)

    Enum.each(state.agents, fn {key, agent} ->
      own_tasks = Enum.filter(worker_tasks, &(&1.assignee_key == key))

      {next_status, next_activity} =
        cond do
          key in ["orchestra", "you"] ->
            if status == :complete,
              do: {:done, "Run complete"},
              else: {agent_status(status), "Run ended"}

          own_tasks != [] and Enum.all?(own_tasks, &(&1.status == :done)) ->
            {:done, if(status == :complete, do: "Run complete", else: "Tasks resolved")}

          agent.role == :verifier and status == :complete ->
            {:done, "Run complete"}

          true ->
            {agent_status(status), "Run ended"}
        end

      Runs.update_agent_by_key(state.run.id, key, %{
        status: next_status,
        current_activity: next_activity
      })
    end)

    run =
      case Runs.set_status(state.run, status, %{error: reason, meta: cleaned_meta}) do
        {:ok, updated_run} -> updated_run
        _ -> state.run
      end

    broadcast(state, :tasks_changed)
    broadcast(state, :agents_changed)
    broadcast(state, {:run_status, %{status: status, error: reason}})

    {reap_ref, reap_token} = schedule_reap(state, status)

    Map.merge(state, %{
      run: run,
      tasks: tasks,
      status: status,
      active: MapSet.new(),
      queue: [],
      wake_agents: MapSet.new(),
      verifier_wake_agents: MapSet.new(),
      agent_tasks: %{},
      synthesizing: false,
      plan_ref: nil,
      steer_ref: nil,
      summary_ref: nil,
      followup_ref: nil,
      pending_followup_payload: nil,
      followup_backup: nil,
      redispatch_refs: %{},
      task_pids: %{},
      stall_ref: nil,
      verify_backoff_ref: nil,
      reap_ref: reap_ref,
      reap_token: reap_token
    })
  end

  defp schedule_reap(%{board: nil}, _status), do: {nil, nil}

  defp schedule_reap(_state, status) do
    delay =
      if status in [:failed, :capped, :stopped] do
        0
      else
        Application.get_env(:apiary, :run_reap_ms, 300_000)
      end

    if is_integer(delay) and delay >= 0 do
      token = make_ref()
      ref = Process.send_after(self(), {:reap, token}, delay)
      {ref, token}
    else
      {nil, nil}
    end
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp agent_status(:complete), do: :done
  defp agent_status(:stopped), do: :stopped
  defp agent_status(:capped), do: :stopped
  defp agent_status(_), do: :failed

  # -- agents ----------------------------------------------------------------

  defp ensure_agent(state, key, role, opts \\ []) do
    case Runs.get_agent(state.run.id, key) do
      nil ->
        model =
          LLM.model_for(role, state.run)

        attrs = %{
          key: key,
          name: display_name(key),
          role: role,
          model: model,
          color: color_for(key, state),
          status: :queued,
          current_activity: "Waiting",
          meta: %{"role_chip" => opts[:role_chip]}
        }

        case Runs.create_agent(state.run.id, attrs) do
          {:ok, agent} -> {:ok, agent}
          {:error, changeset} -> {:error, "agent #{key} invalid: #{inspect(changeset.errors)}"}
        end

      agent ->
        {:ok, agent}
    end
  end

  defp board_register_ok(state, agent) do
    case board_register(state, agent) do
      :ok -> :ok
      {:error, reason} -> {:error, "board registration failed: #{inspect(reason)}"}
    end
  end

  defp board_register(state, agent) do
    Apiary.Board.register_agent(state.public_id, agent)
  end

  defp track_task_pid(state, %Task{ref: ref, pid: pid}) do
    task_pids = Map.get(state, :task_pids, %{}) |> Map.put(ref, pid)
    %{state | task_pids: task_pids}
  end

  defp drop_task_pid(state, ref) do
    task_pids = Map.get(state, :task_pids, %{}) |> Map.delete(ref)
    %{state | task_pids: task_pids}
  end

  defp kill_inflight_tasks(state) do
    state
    |> Map.get(:task_pids, %{})
    |> Map.values()
    |> Enum.each(fn pid ->
      if is_pid(pid), do: Process.exit(pid, :kill)
    end)
  end

  defp cancel_redispatch_timers(state) do
    state
    |> Map.get(:redispatch_refs, %{})
    |> Map.values()
    |> Enum.each(&cancel_timer/1)
  end

  defp safe_string(val, _default) when is_binary(val), do: String.trim(val)
  defp safe_string(_other, default), do: default

  defp display_name(key) do
    Map.get(@names, key) ||
      key |> String.split("-") |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp color_for(key, state) do
    used =
      state.agents
      |> Map.values()
      |> Enum.map(& &1.color)
      |> MapSet.new()

    case Enum.find(@colors, &(not MapSet.member?(used, &1))) do
      nil ->
        index = :erlang.phash2({state.public_id, key}, length(@colors))
        Enum.at(@colors, index)

      color ->
        color
    end
  end

  defp role_for(%{agent: "verifier"}), do: :verifier
  defp role_for(_), do: :worker

  defp post_system(state, body, kind \\ :status) do
    case Map.get(state.agents, "orchestra") do
      nil ->
        :ok

      _agent ->
        coordinator_post(state, %{kind: kind, body: body, to: []})
    end
  end

  defp coordinator_post(state, attrs) do
    Board.append(state.public_id, "orchestra", attrs)
  end

  defp brief_text(spec) do
    """
    #{spec.title}
    owns: #{Enum.join(spec.owns, "; ")}
    must not touch: #{Enum.join(spec.must_not_touch, "; ")}
    done: #{spec.done}
    """
  end

  defp join([], default), do: default
  defp join(list, _), do: Enum.join(list, "; ")

  defp handle(key), do: "@" <> key

  defp active_label(state) do
    keys = MapSet.to_list(state.active)

    if keys == [],
      do: "No agent is active.",
      else: "Active: #{Enum.map_join(keys, ", ", &handle/1)}"
  end

  defp broadcast(state, event) do
    Phoenix.PubSub.broadcast(Apiary.PubSub, Board.topic(state.public_id), event)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
