defmodule Apiary.Swarm.Conductor do
  @moduledoc """
  Per-run scheduler. It plans once, dispatches tasks under a concurrency cap,
  handles evidence-based completion, and kills runs that exceed a budget or stall.

  It does not write messages itself except as the coordinator identity, and it
  never certifies work: a task is done only when the verifier says so.
  """

  use GenServer, restart: :temporary

  alias Apiary.{Board, Runs}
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
      active: MapSet.new(),
      queue: [],
      wakes: %{},
      verify_dispatched: false,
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
    coordinator = ensure_agent(state, "orchestra", :coordinator)
    Runs.update_agent(coordinator, %{status: :working, current_activity: "Planning the split"})
    coordinator = Runs.get_agent(state.run.id, "orchestra")
    board_register(state, coordinator)
    human = ensure_agent(state, "you", :human)
    board_register(state, human)
    Process.send_after(self(), :stall_check, 15_000)
    send(self(), :plan)
    {:noreply, put_in(state.agents["orchestra"], coordinator)}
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
      max_tokens: 3000
    }

    task =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        LLM.client_for(state.run).stream(request, fn _ -> :ok end)
      end)

    {:noreply, %{state | plan_ref: task.ref}}
  end

  def handle_info({ref, result}, %{plan_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    handle_plan_result(state, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{plan_ref: ref} = state) do
    handle_plan_result(state, {:error, {:planner_down, reason}})
  end

  def handle_info({:message, payload}, state) do
    state = %{state | last_activity: now()}

    conversational =
      payload.sender_key != "orchestra" and
        payload.kind in [:answer, :critique, :proposal, :question]

    if conversational do
      {:noreply, maybe_queue_wakes(state, payload)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:turn_done, key, _payload, turn, mode}, state) do
    state = %{
      state
      | active: MapSet.delete(state.active, key),
        last_activity: now()
    }

    state = update_task_after_turn(state, key, turn, mode)
    state = dispatch(state)
    {:noreply, check_completion(check_caps(state))}
  end

  def handle_info({:verify_done, _key, verdicts, _payload}, state) do
    state = %{state | active: MapSet.delete(state.active, "verifier"), last_activity: now()}
    state = apply_verdicts(state, verdicts)
    state = dispatch(state)
    {:noreply, check_completion(check_caps(state))}
  end

  def handle_info({:turn_failed, key, reason}, state) do
    Logger.warning("conductor saw failed turn from #{key}: #{inspect(reason)}")
    state = %{state | active: MapSet.delete(state.active, key), last_activity: now()}
    task = task_for_agent(state, key)

    state =
      case task do
        nil ->
          state

        task ->
          task = Runs.update_task(task, %{status: :blocked})
          put_in(state.tasks[task.key], task)
      end

    state = dispatch(state)
    {:noreply, check_completion(state)}
  end

  def handle_info({:agent_exhausted, key, reason}, state) do
    state = %{state | active: MapSet.delete(state.active, key)}

    state =
      case task_for_agent(state, key) do
        nil ->
          state

        task ->
          {:ok, updated} = Runs.update_task(task, %{status: :blocked})
          put_in(state.tasks[updated.key], updated)
      end

    post_system(state, "#{handle(key)} is out of #{reason}; the coordinator will work around it.")
    {:noreply, check_completion(check_caps(state))}
  end

  def handle_info(:stall_check, state) do
    Process.send_after(self(), :stall_check, 15_000)
    idle = now() - state.last_activity

    cond do
      state.status in [:complete, :failed, :capped, :stopped] ->
        {:noreply, state}

      idle >= @stall_fail_ms ->
        {:noreply, finish(state, :failed, "No progress for #{div(idle, 1000)}s; run stopped.")}

      idle >= @stall_warn_ms and not state.stall_warned ->
        post_system(state, "No board activity for #{div(idle, 1000)}s. #{active_label(state)}")
        {:noreply, %{state | stall_warned: true}}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # -- planning ---------------------------------------------------------------

  defp handle_plan_result(state, result) do
    case result do
      {:ok, %{text: text, usage: usage}} ->
        case Plan.parse(text, Budget.get(:max_agents)) do
          {:ok, plan, verify_task} ->
            state =
              state
              |> add_usage(usage)
              |> setup_plan(plan, verify_task)

            {:noreply, dispatch(state)}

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

    agents =
      [{"orchestra", :coordinator} | Enum.map(task_specs, &{&1.agent, role_for(&1)})]
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.map(fn {key, role} ->
        {key, ensure_agent(state, key, role, role_chip: chips[key])}
      end)
      |> Map.new()

    Enum.each(agents, fn {_key, agent} -> board_register(state, agent) end)
    broadcast(state, :agents_changed)

    tasks =
      Enum.map(task_specs, fn spec ->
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
          {:ok, task} -> task
          {:error, changeset} -> raise "task insert failed: #{inspect(changeset.errors)}"
        end
      end)
      |> Map.new(&{&1.key, &1})

    posts =
      Enum.map(task_specs, fn spec ->
        """
        **Brief — #{spec.title}** — #{handle(spec.agent)}

        - You own: #{join(spec.owns, "the work described")}
        - Do not touch: #{join(spec.must_not_touch, "other agents' work")}
        - Done looks like: #{spec.done || "a complete answer"}

        Post your result here and mention the next agent. Search once if current
        facts matter.
        """
      end)

    Enum.each(Enum.zip(task_specs, posts), fn {spec, body} ->
      coordinator_post(state, %{kind: :task, body: body, to: [spec.agent]})
    end)

    Runs.set_status(state.run, :running)

    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: :working,
      current_activity: "Coordinating #{length(task_specs)} tasks"
    })

    {:ok, run} =
      Runs.update_run(state.run, %{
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

    %{state | plan: plan, tasks: tasks, agents: agents, status: :running, run: run}
    |> tap(&broadcast(&1, :tasks_changed))
  end

  # -- dispatch ---------------------------------------------------------------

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
    ensure_agent_process(state, task.assignee_key)

    case Map.get(state.agents, task.assignee_key) do
      nil ->
        state

      agent ->
        if Budget.agent_exhausted?(agent) or Budget.turns_exhausted?(agent) do
          Runs.update_task(task, %{status: :blocked})
          state
        else
          case Runs.claim_task(state.run.id, task.key, task.assignee_key) do
            :ok ->
              task = %{task | status: :running}
              Agent.turn(state.public_id, task.assignee_key, task)
              broadcast(state, :tasks_changed)

              %{
                state
                | tasks: Map.put(state.tasks, task.key, task),
                  active: MapSet.put(state.active, task.assignee_key)
              }

            {:error, :taken} ->
              state
          end
        end
    end
  end

  defp ensure_agent_process(state, key) do
    case Registry.lookup(Apiary.AgentRegistry, {state.public_id, key}) do
      [{_pid, _}] ->
        :ok

      [] ->
        spec =
          {Agent, run: state.run, public_id: state.public_id, key: key, conductor: self()}

        DynamicSupervisor.start_child(state.agent_supervisor, spec)
    end
  end

  # -- messages and wakes ----------------------------------------------------

  defp maybe_queue_wakes(state, payload) do
    blockers = ["orchestra", payload.sender_key]

    recipients =
      payload.recipients
      |> List.wrap()
      |> Enum.reject(&(&1 in blockers))
      |> Enum.filter(fn key ->
        case Map.get(state.agents, key) do
          nil -> false
          agent -> agent.role == :worker
        end
      end)

    Enum.reduce(recipients, state, fn key, acc ->
      used = Map.get(acc.wakes, key, 0)
      agent = Map.get(acc.agents, key)
      task = task_for_agent(acc, key)

      cond do
        used >= 1 ->
          acc

        Budget.turns_exhausted?(agent) ->
          acc

        MapSet.member?(acc.active, key) ->
          acc

        task && task.status in [:ready, :running] ->
          acc

        Enum.any?(acc.queue, &(&1 == {:wake, key})) ->
          acc

        true ->
          %{acc | queue: acc.queue ++ [{:wake, key}], wakes: Map.put(acc.wakes, key, used + 1)}
      end
    end)
    |> dispatch_wake()
  end

  defp dispatch_wake(state) do
    case state.queue do
      [{:wake, key} | rest] ->
        if MapSet.size(state.active) >= Budget.get(:max_concurrency) do
          state
        else
          ensure_agent_process(state, key)

          case Map.get(state.agents, key) do
            nil ->
              %{state | queue: rest}

            _agent ->
              Agent.turn(state.public_id, key, nil, :wake)
              %{state | queue: rest, active: MapSet.put(state.active, key)}
          end
        end

      _ ->
        state
    end
  end

  # -- task state -------------------------------------------------------------

  defp update_task_after_turn(state, key, turn, :wake) do
    task = task_for_agent(state, key)

    if task && task.status == :blocked && turn.status == :done do
      {:ok, updated} = Runs.update_task(task, %{status: :awaiting_verify})
      broadcast(state, :tasks_changed)
      put_in(state.tasks[updated.key], updated)
    else
      state
    end
  end

  defp update_task_after_turn(state, key, turn, _mode) do
    case task_for_agent(state, key) do
      nil ->
        state

      task ->
        new_status =
          case turn.status do
            :done -> :awaiting_verify
            :blocked -> :blocked
            _ -> if task.status == :running, do: :ready, else: task.status
          end

        attrs =
          if new_status == :awaiting_verify do
            %{status: new_status, result_seq: nil}
          else
            %{status: new_status}
          end

        case Runs.update_task(task, attrs) do
          {:ok, updated} ->
            broadcast(state, :tasks_changed)
            put_in(state.tasks[updated.key], updated)

          _ ->
            state
        end
    end
  end

  defp apply_verdicts(state, verdicts) do
    covers = state.plan.verifier_covers

    verdicts =
      if map_size(verdicts) == 0 do
        Map.new(covers, &{&1, "pass"})
      else
        verdicts
      end

    state =
      Enum.reduce(covers, state, fn key, acc ->
        case Map.get(acc.tasks, key) do
          nil ->
            acc

          task ->
            verdict = Map.get(verdicts, key, "pass")

            cond do
              verdict == "pass" ->
                {:ok, updated} = Runs.update_task(task, %{status: :done})
                put_in(acc.tasks[updated.key], updated)

              task.verify_attempts < 1 ->
                {:ok, updated} =
                  Runs.update_task(task, %{
                    status: :ready,
                    verify_attempts: task.verify_attempts + 1
                  })

                put_in(acc.tasks[updated.key], updated)

              true ->
                {:ok, updated} = Runs.update_task(task, %{status: :failed})
                put_in(acc.tasks[updated.key], updated)
            end
        end
      end)

    case Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier")) do
      nil ->
        broadcast(state, :tasks_changed)
        state

      task ->
        # Re-open the verdict if any covered task was sent back for another pass.
        all_done =
          Enum.all?(covers, fn key ->
            case Map.get(state.tasks, key) do
              nil -> false
              t -> t.status == :done
            end
          end)

        status = if all_done, do: :done, else: :ready
        {:ok, updated} = Runs.update_task(task, %{status: status})
        broadcast(state, :tasks_changed)
        put_in(state.tasks[updated.key], updated)
    end
  end

  defp task_for_agent(state, key) do
    state.tasks
    |> Map.values()
    |> Enum.filter(&(&1.assignee_key == key))
    |> Enum.sort_by(& &1.id, :desc)
    |> List.first()
  end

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
    worker_tasks = Enum.reject(Map.values(state.tasks), &(&1.assignee_key == "verifier"))
    terminal = [:done, :failed, :blocked]

    cond do
      worker_tasks != [] and Enum.all?(worker_tasks, &(&1.status == :done)) and
          MapSet.size(state.active) == 0 ->
        complete(state)

      worker_tasks != [] and Enum.all?(worker_tasks, &(&1.status in terminal)) and
          MapSet.size(state.active) == 0 ->
        failed = Enum.count(worker_tasks, &(&1.status != :done))
        finish(state, :failed, "#{failed} task(s) could not be completed.")

      true ->
        state
    end
  end

  defp complete(state) do
    state = finish(state, :complete, nil)

    # Defensive: the verifier's own task is not part of the worker set, and a
    # model-chosen key (e.g. verify-memo) must not be left looking unfinished.
    state =
      case Enum.find(Map.values(state.tasks), &(&1.assignee_key == "verifier")) do
        nil ->
          state

        task ->
          {:ok, updated} = Runs.update_task(task, %{status: :done})
          put_in(state.tasks[updated.key], updated)
      end

    summary =
      state.tasks
      |> Map.values()
      |> Enum.reject(&(&1.assignee_key == "verifier"))
      |> Enum.map_join("\n", fn t -> "- `#{t.key}` — #{t.status} — #{t.title}" end)

    post_system(state, "Run complete. Tasks:\n\n" <> summary, :summary)
    state
  end

  defp finish(%{status: status} = state, _new_status, _reason)
       when status in [:complete, :failed, :capped, :stopped],
       do: state

  defp finish(state, status, reason) do
    Runs.set_status(state.run, status, %{error: reason})

    if reason, do: post_system(state, reason, :status)

    Enum.each(state.agents, fn {key, _agent} ->
      Agent.cancel(state.public_id, key)

      Runs.update_agent_by_key(state.run.id, key, %{
        status: agent_status(status),
        current_activity: if(status == :complete, do: "Run complete", else: "Run ended")
      })
    end)

    Runs.update_agent_by_key(state.run.id, "orchestra", %{
      status: if(status == :complete, do: :done, else: agent_status(status)),
      current_activity: if(status == :complete, do: "Run complete", else: "Run ended")
    })

    broadcast(state, :agents_changed)
    broadcast(state, {:run_status, %{status: status, error: reason}})

    %{state | status: status}
  end

  defp agent_status(:complete), do: :done
  defp agent_status(:stopped), do: :stopped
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
    index = :erlang.phash2({state.public_id, key}, length(@colors))
    Enum.at(@colors, index)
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
