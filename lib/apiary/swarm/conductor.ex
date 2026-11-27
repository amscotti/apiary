defmodule Apiary.Swarm.Conductor do
  @moduledoc """
  Per-run scheduler. It plans once, dispatches tasks under a concurrency cap,
  handles evidence-based completion, and kills runs that exceed a budget or stall.

  It does not write messages itself except as the coordinator identity, and it
  never certifies work: a task is done only when the verifier says so.
  """

  use GenServer, restart: :temporary

  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.LLM
  alias Apiary.Swarm.{Agent, Budget, Names, Plan, Prompts}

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
  @max_remediation_rounds 2

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  def stop(public_id), do: GenServer.call(Names.conductor(public_id), :stop, 5_000)

  @impl true
  def init(opts) do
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
      pending_human_messages: [],
      spin_counts: %{},
      fail_retries: %{},
      turns_since_steer: 0,
      task_turns: %{},
      steer_ref: nil,
      verify_dispatched: false,
      verify_backoff_ref: nil,
      synthesizing: false,
      summary_posted: false,
      summary_ref: nil,
      reap_ref: nil,
      stall_ref: nil,
      status: :planning,
      last_activity: now(),
      stall_warned: false,
      plan_ref: nil
    }

    {:ok, state, {:continue, :setup}}
  end

  @impl true
  def handle_continue(:setup, state) do
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(state.public_id))
    Apiary.Swarm.RunMonitor.watch(self(), state.public_id)
    coordinator = ensure_agent(state, "orchestra", :coordinator)
    Runs.update_agent(coordinator, %{status: :working, current_activity: "Planning the split"})
    coordinator = Runs.get_agent(state.run.id, "orchestra")
    board_register(state, coordinator)
    human = ensure_agent(state, "you", :human)
    board_register(state, human)
    stall_ref = Process.send_after(self(), :stall_check, 15_000)
    send(self(), :plan)
    {:noreply, %{state | stall_ref: stall_ref} |> put_in([:agents, "orchestra"], coordinator)}
  end

  @impl true
  def handle_call(:stop, _from, state) do
    state = finish(state, :stopped, "Stopped by the user.")
    {:reply, :ok, state}
  end

  def handle_call(:state, _from, state), do: {:reply, state, state}

  @impl true
  def handle_info(:plan, %{status: :planning} = state) do
    request = %{
      model: state.run.model,
      messages: Prompts.plan_messages(state.run.prompt),
      purpose: :plan,
      temperature: 0.2,
      max_tokens: 4096
    }

    task =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        LLM.client_for(state.run).stream(request, fn _ -> :ok end)
      end)

    {:noreply, %{state | plan_ref: task.ref}}
  end

  def handle_info({ref, result}, %{plan_ref: ref, status: :planning} = state) do
    Process.demonitor(ref, [:flush])
    handle_plan_result(%{state | plan_ref: nil}, result)
  end

  def handle_info({ref, _result}, %{plan_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | plan_ref: nil}}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{plan_ref: ref, status: :planning} = state
      ) do
    handle_plan_result(%{state | plan_ref: nil}, {:error, {:planner_down, reason}})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{plan_ref: ref} = state) do
    {:noreply, %{state | plan_ref: nil}}
  end

  def handle_info({:draft, _key, _preview}, state) do
    {:noreply, %{state | last_activity: now()}}
  end

  def handle_info({:agent_status, _key, _snapshot}, state) do
    {:noreply, %{state | last_activity: now()}}
  end

  def handle_info({:message, payload}, state) do
    state = %{state | last_activity: now()}
    state = unblock_on_answer(state, payload)

    conversational =
      payload.sender_key != "orchestra" and
        payload.kind in [:answer, :critique, :proposal, :question]

    cond do
      payload.sender_key == "you" ->
        {:noreply, handle_human_message(state, payload)}

      conversational and state.status == :running ->
        {:noreply, maybe_queue_wakes(state, payload)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, %{summary_ref: ref, status: :running} = state) do
    Process.demonitor(ref, [:flush])
    handle_summary_result(%{state | summary_ref: nil}, result)
  end

  def handle_info({ref, _result}, %{summary_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | summary_ref: nil}}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{summary_ref: ref, status: :running} = state
      ) do
    handle_summary_result(%{state | summary_ref: nil}, {:error, {:summary_down, reason}})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{summary_ref: ref} = state) do
    {:noreply, %{state | summary_ref: nil}}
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

      state = %{
        state
        | active: MapSet.delete(state.active, "verifier"),
          last_activity: now(),
          wakes: %{}
      }

      state = apply_verdicts(state, verdicts, payload)
      state = dispatch(state)
      {:noreply, check_completion(check_caps(state))}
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
        case task_by_key(state, task_key) || task_for_agent(state, key) do
          %{status: s} = task when s in [:running, :ready, :pending] ->
            next_status = if is_nil(task.result_seq), do: :blocked, else: :awaiting_verify
            {:ok, updated} = Runs.update_task(task, %{status: next_status})
            state = put_in(state.tasks[updated.key], updated)
            if next_status == :awaiting_verify, do: rearm_verifier(state), else: state

          _ ->
            state
        end

      post_system(state, "#{handle(key)} reached soft limit (#{reason}); advancing.")
      state = dispatch(state)
      {:noreply, check_completion(check_caps(state))}
    end
  end

  def handle_info({ref, result}, %{steer_ref: ref} = state) do
    Process.demonitor(ref, [:flush])

    if state.status == :running do
      {:noreply, handle_steer_result(%{state | steer_ref: nil}, result)}
    else
      {:noreply, %{state | steer_ref: nil}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{steer_ref: ref} = state) do
    {:noreply, %{state | steer_ref: nil}}
  end

  def handle_info(:dispatch_after_backoff, state) do
    state = Map.put(state, :verify_backoff_ref, nil)

    if state.status == :running do
      state = dispatch(state)
      {:noreply, check_completion(check_caps(state))}
    else
      {:noreply, state}
    end
  end

  def handle_info({:reap, ref}, %{reap_ref: ref} = state) do
    if state.status in [:complete, :failed, :capped, :stopped] and state.board != nil do
      Apiary.Swarm.RunMonitor.unwatch(state.public_id)

      Task.Supervisor.start_child(Apiary.TaskSupervisor, fn ->
        Apiary.Runs.terminate_supervisor(state.public_id)
      end)
    end

    {:noreply, Map.put(state, :reap_ref, nil)}
  end

  def handle_info(:stall_check, state) do
    if state.status in [:complete, :failed, :capped, :stopped] do
      {:noreply, Map.put(state, :stall_ref, nil)}
    else
      stall_ref = Process.send_after(self(), :stall_check, 15_000)
      state = Map.put(state, :stall_ref, stall_ref)
      idle = now() - state.last_activity

      cond do
        idle >= @stall_fail_ms ->
          {:noreply, finish(state, :failed, "No progress for #{div(idle, 1000)}s; run stopped.")}

        idle >= @stall_warn_ms and not state.stall_warned ->
          post_system(state, "No board activity for #{div(idle, 1000)}s. #{active_label(state)}")
          {:noreply, %{state | stall_warned: true}}

        true ->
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

  defp handle_turn_done(state, key, task_key, payload, turn, mode) do
    {task_key, state} = if task_key, do: {task_key, state}, else: take_agent_task(state, key)

    state = %{
      state
      | active: MapSet.delete(state.active, key),
        last_activity: now()
    }

    state =
      Map.put(
        state,
        :wake_agents,
        MapSet.delete(Map.get(state, :wake_agents, MapSet.new()), key)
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

    state = update_task_after_turn(state, key, task_key, payload, turn, mode)
    state = preempt_wakes_for_verifier(state)
    state = dispatch(state)
    state = maybe_start_steer(state)
    {:noreply, check_completion(check_caps(state))}
  end

  defp handle_turn_failed(state, key, task_key, reason) do
    Logger.warning("conductor saw failed turn from #{key}: #{inspect(reason)}")

    state = %{
      state
      | active: MapSet.delete(state.active, key),
        wake_agents: MapSet.delete(Map.get(state, :wake_agents, MapSet.new()), key),
        last_activity: now()
    }

    task = task_by_key(state, task_key)

    state =
      case task do
        %{status: :running} = running_task ->
          retries_map = Map.get(state, :fail_retries, %{})
          retries = Map.get(retries_map, running_task.key, 0)

          if retries < 3 do
            {:ok, updated} = Runs.update_task(running_task, %{status: :ready})
            broadcast(state, :tasks_changed)
            state = put_in(state.tasks[updated.key], updated)
            Map.put(state, :fail_retries, Map.put(retries_map, running_task.key, retries + 1))
          else
            {:ok, updated} = Runs.update_task(running_task, %{status: :blocked})
            broadcast(state, :tasks_changed)
            put_in(state.tasks[updated.key], updated)
          end

        _ ->
          state
      end

    state = dispatch(state)
    {:noreply, check_completion(check_caps(state))}
  end

  # -- planning ---------------------------------------------------------------

  defp handle_plan_result(state, result) do
    case result do
      {:ok, %{text: text, usage: usage}} ->
        case Plan.parse(text, Budget.get(:max_agents)) do
          {:ok, plan, verify_task} ->
            state = add_usage(state, usage)

            case setup_plan(state, plan, verify_task) do
              {:ok, next_state} ->
                {:noreply, dispatch(next_state)}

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
        {:noreply, finish(state, :failed, "Planning failed: #{inspect(reason)}")}
    end
  end

  defp setup_plan(state, plan, verify_task) do
    task_specs = plan.tasks ++ [verify_task]

    chips = Map.new(task_specs, fn spec -> {spec.agent, spec.role} end)

    agent_specs =
      [{"orchestra", :coordinator} | Enum.map(task_specs, &{&1.agent, role_for(&1)})]
      |> Enum.uniq_by(&elem(&1, 0))

    {agents, _state_acc} =
      Enum.reduce(agent_specs, {%{}, state}, fn {key, role}, {acc_agents, acc_state} ->
        agent = ensure_agent(acc_state, key, role, role_chip: chips[key])
        next_agents = Map.put(acc_agents, key, agent)
        next_state = %{acc_state | agents: Map.merge(acc_state.agents, next_agents)}
        {next_agents, next_state}
      end)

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

        posts =
          Enum.map(task_specs, fn spec ->
            """
            **Brief — #{spec.title}** — #{handle(spec.agent)}

            - You own: #{join(spec.owns, "the work described")}
            - Do not touch: #{join(spec.must_not_touch, "other agents' work")}
            - Done looks like: #{spec.done || "a complete answer"}

            Post your result here and mention the next agent. Search iteratively
            if current facts matter.
            """
          end)

        Enum.each(Enum.zip(task_specs, posts), fn {spec, body} ->
          coordinator_post(state, %{kind: :task, body: body, to: [spec.agent]})
        end)

        {:ok, running_run} = Runs.set_status(state.run, :running)

        Runs.update_agent_by_key(state.run.id, "orchestra", %{
          status: :working,
          current_activity: "Coordinating #{length(task_specs)} tasks"
        })

        {:ok, run} =
          Runs.update_run(running_run, %{
            title: plan.swarm_name,
            meta: %{
              "goal" => plan.goal,
              "done_looks_like" => plan.done_looks_like,
              "team" => Enum.map(task_specs, & &1.agent),
              "tasks" =>
                Enum.map(task_specs, &%{"key" => &1.key, "title" => &1.title, "done" => &1.done})
            }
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
          |> tap(&broadcast(&1, :tasks_changed))

        next_state =
          Enum.reduce(pending_human, next_state, fn payload, acc ->
            handle_human_message(acc, payload)
          end)

        {:ok, next_state}
    end
  end

  # -- dispatch ---------------------------------------------------------------

  defp dispatch(%{status: status} = state) when status != :running, do: state

  defp dispatch(state) do
    state = drain_wakes(state)

    if MapSet.size(state.active) >= Budget.get(:max_concurrency) do
      state
    else
      case next_ready(state) do
        nil ->
          state

        task ->
          before = MapSet.size(state.active)
          next = dispatch_task(state, task)

          if MapSet.size(next.active) > before, do: dispatch(next), else: next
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

  defp next_ready(state) do
    state.tasks
    |> Map.values()
    |> Enum.sort_by(& &1.id)
    |> Enum.find(fn task -> dispatchable?(task, state) end)
  end

  defp dispatchable?(task, state) do
    verifier? = task.assignee_key == "verifier"

    deps_done =
      Enum.all?(task.depends_on, fn dep ->
        case Map.get(state.tasks, dep) do
          nil -> false
          t -> t.status in [:done, :awaiting_verify]
        end
      end)

    verify_ready =
      if verifier? do
        Map.get(state, :verify_backoff_ref) == nil and
          Enum.any?(task.depends_on, fn dep ->
            case Map.get(state.tasks, dep) do
              %{status: :awaiting_verify} -> true
              _ -> false
            end
          end)
      else
        true
      end

    task.status in [:pending, :ready] and deps_done and verify_ready and
      not MapSet.member?(state.active, task.assignee_key) and
      (not verifier? or (MapSet.size(state.active) == 0 and state.queue == []))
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
            Agent.turn(state.public_id, task.assignee_key, task)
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
    cond do
      payload.kind not in [:critique, :question] ->
        state

      all_workers_awaiting_verify?(state) ->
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

        Enum.reduce(recipients, state, fn key, acc ->
          task = task_for_agent(acc, key)
          wakes_used = Map.get(acc.wakes, key, 0)

          allow_completed_wake? =
            payload.kind in [:critique, :question] and
              (key in explicit_to or payload.kind == :critique)

          cond do
            wakes_used >= 2 ->
              acc

            MapSet.member?(acc.active, key) ->
              acc

            task && task.status in [:ready, :running] ->
              acc

            task && task.status in [:awaiting_verify, :done] && not allow_completed_wake? ->
              acc

            Enum.any?(acc.queue, &(&1 == {:wake, key})) ->
              acc

            true ->
              %{
                acc
                | queue: acc.queue ++ [{:wake, key}],
                  wakes: Map.put(acc.wakes, key, wakes_used + 1)
              }
          end
        end)
        |> dispatch_wake()
    end
  end

  defp all_workers_awaiting_verify?(state) do
    workers = Enum.reject(Map.values(state.tasks), &(&1.assignee_key == "verifier"))
    workers != [] and Enum.all?(workers, &(&1.status in [:awaiting_verify, :done]))
  end

  defp preempt_wakes_for_verifier(state) do
    if all_workers_awaiting_verify?(state) do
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

  defp handle_human_message(%{status: :planning} = state, payload) do
    pending = Map.get(state, :pending_human_messages, []) ++ [payload]
    %{state | pending_human_messages: pending}
  end

  defp handle_human_message(state, payload) do
    state =
      if state.status in [:complete, :failed, :capped, :stopped] do
        cancel_timer(Map.get(state, :reap_ref))
        cancel_timer(Map.get(state, :stall_ref))
        Apiary.Swarm.RunMonitor.watch(self(), state.public_id)

        fresh_run = Runs.get_run!(state.run.id)
        {:ok, run} = Runs.set_status(fresh_run, :running, %{error: nil, completed_at: nil})
        stall_ref = Process.send_after(self(), :stall_check, 15_000)
        broadcast(state, {:run_status, %{status: :running}})

        Map.merge(state, %{
          status: :running,
          run: run,
          reap_ref: nil,
          stall_ref: stall_ref,
          last_activity: now(),
          stall_warned: false,
          wakes: %{}
        })
      else
        Map.put(state, :wakes, %{})
      end

    mentions =
      (payload.recipients || [])
      |> List.wrap()
      |> Enum.reject(&(&1 in ["orchestra", "you"]))

    targets =
      if mentions == [] do
        case lead_agent(state) do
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

  defp lead_agent(state) do
    state.tasks
    |> Map.values()
    |> Enum.reject(&(&1.assignee_key == "verifier"))
    |> Enum.sort_by(& &1.id)
    |> List.first()
    |> case do
      nil -> nil
      task -> task.assignee_key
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

  defp update_task_after_turn(state, key, task_key, payload, turn, :wake) do
    task = task_by_key(state, task_key) || task_for_agent(state, key)

    if task && task.status == :blocked && turn.status == :done do
      result_seq =
        if payload && payload.kind in [:proposal, :answer],
          do: payload.seq,
          else: task.result_seq

      {:ok, updated} = Runs.update_task(task, %{status: :awaiting_verify, result_seq: result_seq})
      state = put_in(state.tasks[updated.key], updated) |> rearm_verifier()
      broadcast(state, :tasks_changed)
      state
    else
      state
    end
  end

  defp update_task_after_turn(state, key, task_key, payload, turn, _mode) do
    case task_by_key(state, task_key) || task_for_agent(state, key) do
      nil ->
        state

      task ->
        new_status =
          case turn.status do
            :done -> :awaiting_verify
            :blocked -> :blocked
            _ -> if task.status == :running, do: :ready, else: task.status
          end

        substantive? =
          payload != nil and payload.kind in [:proposal, :answer, :critique] and
            (turn.status == :done or
               String.length(String.trim(to_string(Map.get(payload, :body, "")))) >= 200)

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
    cond do
      state.status != :running ->
        state

      Map.get(state, :steer_ref) != nil ->
        state

      all_workers_awaiting_verify?(state) ->
        state

      Map.get(state, :turns_since_steer, 0) < 6 ->
        state

      true ->
        board = Runs.list_messages(state.run.id, 20)
        tasks = Map.values(state.tasks)

        request = %{
          model: state.run.model,
          messages: Prompts.steer_messages(state.run, tasks, board),
          purpose: :steer,
          temperature: 0.2,
          max_tokens: 1024
        }

        polled =
          Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
            LLM.client_for(state.run).stream(request, fn _ -> :ok end)
          end)

        Map.merge(state, %{steer_ref: polled.ref, turns_since_steer: 0})
    end
  end

  defp handle_steer_result(state, {:ok, %{text: text, usage: usage}}) do
    state = add_usage(state, usage)

    case Plan.extract_json_object(text) do
      {:ok, map} ->
        action = map["action"] || "continue"
        say = String.trim(to_string(map["say"] || ""))
        to = List.wrap(map["to"] || [])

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
            {:ok, run} = Runs.update_run(state.run, %{meta: meta})
            %{state | run: run}
          else
            state
          end

        state =
          Enum.reduce(advance_keys, state, fn key, acc ->
            case Map.get(acc.tasks, key) do
              %{
                assignee_key: assignee,
                status: status
              } = task
              when assignee != "verifier" and status in [:ready, :running, :blocked] ->
                {:ok, updated} = Runs.update_task(task, %{status: :awaiting_verify})
                acc = put_in(acc.tasks[updated.key], updated) |> rearm_verifier()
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
        case Map.get(acc.tasks, key) do
          nil ->
            {acc, backoff?}

          task ->
            case Map.fetch(verdicts, key) do
              :error ->
                next_attempts = (task.verify_attempts || 0) + 1

                cond do
                  next_attempts <= @max_remediation_rounds ->
                    case Runs.update_task(task, %{
                           status: :awaiting_verify,
                           verify_attempts: next_attempts
                         }) do
                      {:ok, updated} ->
                        {put_in(acc.tasks[updated.key], updated), true}

                      _ ->
                        {acc, true}
                    end

                  not is_nil(task.result_seq) ->
                    caveat =
                      "Verifier omitted an explicit verdict after #{next_attempts} review rounds."

                    meta =
                      (task.meta || %{})
                      |> Map.put("verified_with_caveats", true)
                      |> Map.put("verifier_caveat", caveat)
                      |> Map.delete("turn_nudge")

                    {:ok, updated} =
                      Runs.update_task(task, %{
                        status: :done,
                        verify_attempts: next_attempts,
                        meta: meta
                      })

                    if acc.board != nil do
                      coordinator_post(acc, %{
                        kind: :status,
                        body:
                          "Advancing `#{task.key}` to synthesis with noted caveats after incomplete verifier verdicts.",
                        to: []
                      })
                    end

                    {put_in(acc.tasks[updated.key], updated), backoff?}

                  true ->
                    {:ok, updated} =
                      Runs.update_task(task, %{
                        status: :failed,
                        verify_attempts: next_attempts
                      })

                    if acc.board != nil do
                      coordinator_post(acc, %{
                        kind: :status,
                        body:
                          "Task `#{task.key}` failed after verifier omitted verdicts for #{next_attempts} rounds with no deliverable.",
                        to: []
                      })
                    end

                    {put_in(acc.tasks[updated.key], updated), backoff?}
                end

              {:ok, "pass"} ->
                meta = Map.delete(task.meta || %{}, "turn_nudge")
                {:ok, updated} = Runs.update_task(task, %{status: :done, meta: meta})
                {put_in(acc.tasks[updated.key], updated), backoff?}

              {:ok, _fail} ->
                next_attempts = (task.verify_attempts || 0) + 1

                cond do
                  next_attempts <= @max_remediation_rounds ->
                    meta =
                      (task.meta || %{})
                      |> Map.put("verifier_feedback", feedback || "See the verifier verdict.")
                      |> Map.delete("turn_nudge")

                    {:ok, updated} =
                      Runs.update_task(task, %{
                        status: :ready,
                        verify_attempts: next_attempts,
                        meta: meta
                      })

                    task_turns = Map.get(acc, :task_turns, %{}) |> Map.put(key, 0)
                    acc = Map.put(acc, :task_turns, task_turns)
                    {put_in(acc.tasks[updated.key], updated), backoff?}

                  not is_nil(task.result_seq) ->
                    caveat =
                      String.slice(
                        to_string(feedback || "Completed with open verifier caveats."),
                        0,
                        600
                      )

                    meta =
                      (task.meta || %{})
                      |> Map.put("verified_with_caveats", true)
                      |> Map.put("verifier_caveat", caveat)
                      |> Map.delete("turn_nudge")

                    {:ok, updated} =
                      Runs.update_task(task, %{
                        status: :done,
                        verify_attempts: next_attempts,
                        meta: meta
                      })

                    if acc.board != nil do
                      coordinator_post(acc, %{
                        kind: :status,
                        body:
                          "Advancing `#{task.key}` to synthesis with noted verifier caveats after #{next_attempts} review rounds.",
                        to: []
                      })
                    end

                    {put_in(acc.tasks[updated.key], updated), backoff?}

                  true ->
                    {:ok, updated} =
                      Runs.update_task(task, %{
                        status: :failed,
                        verify_attempts: next_attempts
                      })

                    {put_in(acc.tasks[updated.key], updated), backoff?}
                end
            end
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
                t -> t.status in [:done, :failed]
              end
            end)

          status = if all_resolved, do: :done, else: :ready
          {:ok, updated} = Runs.update_task(task, %{status: status})
          broadcast(state, :tasks_changed)
          put_in(state.tasks[updated.key], updated)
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
        {:ok, updated} = Runs.update_task(task, %{status: :ready})
        put_in(state.tasks[updated.key], updated)
    end
  end

  defp take_agent_task(state, key) do
    {task_key, agent_tasks} = Map.pop(state.agent_tasks, key)
    {task_key, %{state | agent_tasks: agent_tasks}}
  end

  defp task_by_key(_state, nil), do: nil
  defp task_by_key(state, key), do: Map.get(state.tasks, key)

  defp task_for_agent(state, key) do
    state.tasks
    |> Map.values()
    |> Enum.filter(&(&1.assignee_key == key))
    |> Enum.min_by(fn task -> {task_priority(task.status), -task.id} end, fn -> nil end)
  end

  defp task_priority(:running), do: 0
  defp task_priority(:blocked), do: 1
  defp task_priority(status) when status in [:ready, :pending], do: 2
  defp task_priority(_), do: 3

  # -- caps, completion, finish ----------------------------------------------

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
    if Map.get(state, :synthesizing, false) do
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

            all_done? or any_deliverable? ->
              start_synthesis(state)

            true ->
              failed = Enum.count(worker_tasks, &(&1.status != :done))
              finish(state, :failed, "#{failed} task(s) could not be completed.")
          end

        MapSet.size(state.active) == 0 and state.queue == [] and
          Map.get(state, :verify_backoff_ref) == nil and
          Budget.get(:max_concurrency) > 0 and
          next_ready(state) == nil and
            Enum.any?(all_tasks, &(&1.status in [:blocked, :failed, :pending, :ready])) ->
          finish(state, :failed, deadlock_reason(all_tasks))

        true ->
          state
      end
    end
  end

  defp deadlock_reason(tasks) do
    blocked =
      tasks
      |> Enum.filter(&(&1.status in [:blocked, :failed]))
      |> Enum.map(&"`#{&1.key}`")

    waiting =
      tasks
      |> Enum.filter(&(&1.status in [:pending, :ready]))
      |> Enum.map(&"`#{&1.key}`")

    cond do
      blocked != [] and waiting != [] ->
        "Run deadlocked: #{Enum.join(waiting, ", ")} cannot proceed because #{Enum.join(blocked, ", ")} failed or blocked."

      blocked != [] ->
        "Run failed: #{Enum.join(blocked, ", ")} blocked with no deliverable."

      true ->
        "Run deadlocked: #{Enum.join(waiting, ", ")} have unsatisfiable dependencies."
    end
  end

  defp start_synthesis(state) do
    state =
      case Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier")) do
        nil ->
          state

        task ->
          {:ok, updated} = Runs.update_task(task, %{status: :done})
          broadcast(state, :tasks_changed)
          put_in(state.tasks[updated.key], updated)
      end

    meta = Map.put(state.run.meta || %{}, "stage", "synthesizing")
    {:ok, run} = Runs.update_run(state.run, %{meta: meta})
    state = %{state | run: run}

    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: :working,
      current_activity: "Synthesizing final deliverable"
    })

    broadcast(state, :agents_changed)
    broadcast(state, {:run_status, %{status: :running, stage: :synthesizing}})

    tasks = Map.values(state.tasks)

    pinned_seqs =
      tasks
      |> Enum.map(& &1.result_seq)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    task =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        pinned = Runs.get_messages_by_seqs(run.id, pinned_seqs)
        recent = Runs.list_messages(run.id, 60)
        board = (pinned ++ recent) |> Enum.uniq_by(& &1.seq) |> Enum.sort_by(& &1.seq)

        request = %{
          model: run.model,
          messages: Prompts.summary_messages(run, tasks, board),
          purpose: :summary,
          temperature: 0.2,
          max_tokens: 16_384
        }

        case LLM.client_for(run).stream(request, fn _ -> :ok end) do
          {:ok, %{text: text, usage: usage}} ->
            markdown = extract_summary_markdown(text)

            if markdown != "",
              do: {:ok, markdown, usage},
              else: {:error, :empty, usage}

          {:error, reason} ->
            {:error, reason}
        end
      end)

    Map.merge(state, %{synthesizing: true, summary_ref: task.ref, last_activity: now()})
  end

  defp handle_summary_result(state, {:ok, body, usage}) do
    state = add_usage(state, usage)
    {:noreply, finalize_synthesis(state, body)}
  end

  defp handle_summary_result(state, {:error, reason, usage}) do
    Logger.warning("summary generation fallback: #{inspect(reason)}")
    state = add_usage(state, usage)
    {:noreply, finalize_synthesis(state, fallback_report(state))}
  end

  defp handle_summary_result(state, {:error, reason}) do
    Logger.warning("summary generation fallback: #{inspect(reason)}")
    {:noreply, finalize_synthesis(state, fallback_report(state))}
  end

  defp finalize_synthesis(state, body) do
    coordinator_post(state, %{kind: :summary, body: body, to: []})

    try do
      Artifacts.write_report(state.run, body)
    rescue
      e ->
        Logger.warning("failed writing report.md for #{state.public_id}: #{Exception.message(e)}")
    end

    finish(
      Map.merge(state, %{synthesizing: false, summary_ref: nil, summary_posted: true}),
      :complete,
      nil
    )
  end

  defp fallback_report(state) do
    messages = Runs.list_messages(state.run.id, 100)
    Artifacts.compile_deliverables_report(state.run, Map.values(state.tasks), messages)
  end

  defp extract_summary_markdown(text) when is_binary(text) do
    trimmed =
      text
      |> String.trim()
      |> strip_outer_fence()

    if String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "```json") do
      parsed = Apiary.Swarm.Turn.parse(trimmed)

      body =
        if parsed.parsed and is_binary(parsed.say) and parsed.say != "",
          do: parsed.say,
          else: trimmed

      String.trim(body)
    else
      trimmed
    end
  end

  defp extract_summary_markdown(_), do: ""

  defp strip_outer_fence(text) do
    case Regex.run(~r/\A```[a-zA-Z0-9_-]*\r?\n(.*?)\r?\n```\z/s, text) do
      [_, inner] -> String.trim(inner)
      _ -> text
    end
  end

  defp finish(%{status: status} = state, _new_status, _reason)
       when status in [:complete, :failed, :capped, :stopped],
       do: state

  defp finish(state, status, reason) do
    cancel_timer(Map.get(state, :stall_ref))
    cancel_timer(Map.get(state, :verify_backoff_ref))

    Enum.each(state.agents, fn {key, _agent} ->
      Agent.cancel(state.public_id, key)
    end)

    cleaned_meta = Map.delete(state.run.meta || %{}, "stage")

    if reason, do: post_system(state, reason, :status)

    tasks =
      if status != :complete do
        Enum.reduce(Map.values(state.tasks), state.tasks, fn task, acc ->
          if task.status == :running do
            {:ok, updated} = Runs.update_task(task, %{status: :blocked})
            Map.put(acc, updated.key, updated)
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
          key == "orchestra" ->
            if status == :complete,
              do: {:done, "Run complete"},
              else: {agent_status(status), "Run ended"}

          own_tasks != [] and Enum.all?(own_tasks, &(&1.status == :done)) ->
            {:done, if(status == :complete, do: "Run complete", else: "Tasks verified")}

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

    reap_ref = schedule_reap(state, status)

    Map.merge(state, %{
      run: run,
      tasks: tasks,
      status: status,
      synthesizing: false,
      stall_ref: nil,
      verify_backoff_ref: nil,
      reap_ref: reap_ref
    })
  end

  defp schedule_reap(%{board: nil}, _status), do: nil

  defp schedule_reap(_state, status) do
    delay =
      if status in [:failed, :capped, :stopped] do
        0
      else
        Application.get_env(:apiary, :run_reap_ms, 300_000)
      end

    if is_integer(delay) and delay >= 0 do
      ref = make_ref()
      Process.send_after(self(), {:reap, ref}, delay)
      ref
    else
      nil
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
          if role == :verifier do
            Application.get_env(:apiary, :llm, []) |> Keyword.get(:verifier_model) ||
              state.run.model
          else
            state.run.model
          end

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

        {:ok, agent} = Runs.create_agent(state.run.id, attrs)
        agent

      agent ->
        agent
    end
  end

  defp board_register(state, agent) do
    Apiary.Board.register_agent(state.public_id, agent)
  end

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

  defp add_usage(state, usage) do
    Runs.add_tokens(state.run.id, usage.tokens_in, usage.tokens_out)
    %{state | run: Runs.get_run!(state.run.id)}
  end

  defp broadcast(state, event) do
    Phoenix.PubSub.broadcast(Apiary.PubSub, Board.topic(state.public_id), event)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
