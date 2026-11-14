defmodule Apiary.Swarm.Agent do
  @moduledoc """
  One process per agent. It streams a single turn at a time, may make one search
  before answering, posts exactly one message, then reports to the conductor.

  The blocking HTTP call lives in a Task under `Apiary.TaskSupervisor`, never in
  this GenServer, so a cancel is a `Task.shutdown/2` away.
  """

  use GenServer, restart: :temporary

  alias Apiary.{Board, Runs, Search}
  alias Apiary.Swarm.{Budget, Names, Prompts, Turn}

  require Logger

  def start_link(opts) do
    public_id = Keyword.fetch!(opts, :public_id)
    key = Keyword.fetch!(opts, :key)

    GenServer.start_link(__MODULE__, opts, name: Names.agent(public_id, key))
  end

  def turn(public_id, key, task, mode \\ :task) do
    case Registry.lookup(Apiary.AgentRegistry, {public_id, key}) do
      [{pid, _}] -> GenServer.cast(pid, {:turn, task, mode})
      [] -> {:error, :not_running}
    end
  end

  def cancel(public_id, key) do
    case Registry.lookup(Apiary.AgentRegistry, {public_id, key}) do
      [{pid, _}] -> GenServer.cast(pid, :cancel)
      [] -> :ok
    end
  end

  @impl true
  def init(opts) do
    run = Keyword.fetch!(opts, :run)
    key = Keyword.fetch!(opts, :key)
    conductor = Keyword.fetch!(opts, :conductor)

    case Runs.get_agent(run.id, key) do
      nil ->
        {:stop, :no_agent_row}

      agent ->
        {:ok,
         %{
           run: run,
           public_id: run.public_id,
           agent: agent,
           conductor: conductor,
           active: false,
           task: nil,
           mode: :task,
           ref: nil,
           pid: nil,
           phase: :idle,
           draft: "",
           pending: "",
           flush_timer: nil,
           search_results: nil,
           searched: false
         }}
    end
  end

  @impl true
  def handle_cast({:turn, task, mode}, state) do
    cond do
      state.active ->
        {:noreply, state}

      Budget.turns_exhausted?(state.agent) ->
        notify_exhausted(state, :turns)
        {:noreply, state}

      Budget.agent_exhausted?(state.agent) ->
        notify_exhausted(state, :tokens)
        {:noreply, state}

      true ->
        {:noreply, start_turn(state, task, mode, nil)}
    end
  end

  def handle_cast(:cancel, state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    {:noreply, %{state | active: false, ref: nil, pid: nil, task: nil, phase: :idle}}
  end

  @impl true
  def handle_info({:delta, text}, state) do
    state = %{state | pending: state.pending <> text}

    state =
      if state.flush_timer do
        state
      else
        %{state | flush_timer: Process.send_after(self(), :flush_draft, 90)}
      end

    {:noreply, state}
  end

  def handle_info(:flush_draft, state) do
    preview = Apiary.Swarm.Turn.preview_text(state.draft <> state.pending)

    if preview != "" do
      broadcast(state, {:draft, state.agent.key, preview})
    end

    {:noreply, %{state | draft: state.draft <> state.pending, pending: "", flush_timer: nil}}
  end

  def handle_info({:turn_deadline, ref}, %{ref: ref, active: true} = state) do
    if state.pid, do: Process.exit(state.pid, :kill)
    {:noreply, fail_turn(state, :timeout)}
  end

  def handle_info({ref, result}, %{ref: ref} = state) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, completion} ->
        {:noreply, handle_completion(state, completion)}

      {:error, reason} ->
        {:noreply, fail_turn(state, reason)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{ref: ref} = state) do
    {:noreply, fail_turn(state, {:task_down, reason})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # -- turn lifecycle ---------------------------------------------------------

  defp start_turn(state, task, mode, search_results) do
    agent = refresh_agent(state.agent)
    run = Runs.get_run!(state.run.id)
    board = Runs.list_messages(run.id, 24)

    messages =
      if agent.role == :verifier do
        Prompts.verifier_messages(agent, task || verify_stub(), run, board)
      else
        Prompts.turn_messages(agent, task || wake_stub(), run, board, search_results)
      end

    request = %{
      model: agent.model,
      messages: messages,
      purpose: :turn,
      agent: %{key: agent.key, name: agent.name, role: agent.role},
      task: task,
      turn: agent.turns_used + 1,
      temperature: 0.5,
      max_tokens: 2600
    }

    self_pid = self()

    task_ref =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        Apiary.LLM.client_for(state.run).stream(request, fn delta ->
          send(self_pid, {:delta, delta})
        end)
      end)

    Process.send_after(self(), {:turn_deadline, task_ref.ref}, 150_000)

    update_status(state, :thinking, "Reading the board")

    broadcast(
      state,
      {:agent_status, agent.key,
       %{
         status: :thinking,
         activity: "Reading the board",
         turns_used: agent.turns_used,
         tokens_in: agent.tokens_in,
         tokens_out: agent.tokens_out
       }}
    )

    %{
      state
      | agent: agent,
        active: true,
        task: task,
        mode: mode,
        ref: task_ref.ref,
        pid: task_ref.pid,
        phase: :streaming,
        draft: "",
        pending: "",
        flush_timer: nil,
        search_results: search_results,
        searched: state.searched or search_results != nil
    }
  end

  defp handle_completion(state, %{text: text} = completion) do
    turn = Turn.parse(text)
    query = turn.search || auto_search_query(state)

    cond do
      query && !state.searched && !Budget.searches_exhausted?(state.agent) ->
        start_search(state, %{turn | search: query})

      state.agent.role == :verifier ->
        finish_verifier(state, turn, completion)

      true ->
        finish_worker(state, turn, completion)
    end
  end

  # A research agent that forgets to search still gets one evidence pass; this is
  # a product guarantee, not a prompt hope.
  defp auto_search_query(state) do
    chip = get_in(state.agent.meta || %{}, ["role_chip"])

    if chip in ["RESEARCH", "ANALYST", "ANALYSIS"] and state.task do
      String.slice("#{state.task.title} #{state.run.prompt}", 0, 120)
    end
  end

  defp start_search(state, turn) do
    update_status(state, :working, "Searching: " <> turn.search)

    broadcast(
      state,
      {:agent_status, state.agent.key,
       %{
         status: :working,
         activity: "Searching: " <> turn.search,
         turns_used: state.agent.turns_used,
         tokens_in: state.agent.tokens_in,
         tokens_out: state.agent.tokens_out
       }}
    )

    case Search.search(turn.search, count: 5) do
      {:ok, results} ->
        body =
          Enum.map_join(results, "\n", fn r ->
            "- [#{r.title}](#{r.url}) — #{r.snippet}"
          end)

        Board.append(state.public_id, state.agent.key, %{
          kind: :search,
          task_key: state.task && state.task.key,
          body: body,
          taint: :untrusted,
          meta: %{"query" => turn.search, "results" => results}
        })

        agent =
          state.agent
          |> Ecto.Changeset.change(%{searches_used: state.agent.searches_used + 1})
          |> Apiary.Repo.update!()

        # A second call, now with the untrusted excerpts in context.
        start_turn(
          %{state | agent: agent, active: false, task: state.task},
          state.task,
          state.mode,
          results
        )

      {:error, reason} ->
        Logger.warning("search failed: #{inspect(reason)}")

        Board.append(state.public_id, state.agent.key, %{
          kind: :status,
          task_key: state.task && state.task.key,
          body: "Search failed (#{inspect(reason)}); answering from what I already have.",
          taint: :trusted
        })

        start_turn(%{state | active: false, searched: true}, state.task, state.mode, nil)
    end
  end

  defp finish_worker(state, turn, completion) do
    if String.trim(turn.say) == "" do
      finish_empty(state, turn, completion)
    else
      attrs = %{
        kind: turn.kind,
        task_key: (state.task && state.task.key) || turn.task,
        in_reply_to: nil,
        to: turn.to,
        body: turn.say,
        taint: if(state.search_results, do: :derived, else: :trusted),
        tokens_in: completion.usage.tokens_in,
        tokens_out: completion.usage.tokens_out,
        meta: %{
          "model" => state.agent.model,
          "parsed" => turn.parsed,
          "searched" => state.searched,
          "reasoning_chars" => String.length(completion.reasoning || "")
        }
      }

      case Board.append(state.public_id, state.agent.key, attrs) do
        {:ok, payload} ->
          agent = record_usage(state.agent, completion)

          agent =
            agent
            |> Ecto.Changeset.change(%{
              status: :waiting,
              current_activity:
                if(turn.status == :done, do: "Turn complete", else: "Waiting on the board"),
              turns_used: agent.turns_used + 1
            })
            |> Apiary.Repo.update!()

          notify(state.conductor, {:turn_done, state.agent.key, payload, turn, state.mode})

          broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

          %{state | agent: agent, active: false, ref: nil, pid: nil, task: nil, phase: :idle}

        {:error, reason} ->
          fail_turn(state, {:board_rejected, reason})
      end
    end
  end

  # An empty turn is a retry, not a post. The board stays free of "no post" noise.
  defp finish_empty(state, turn, completion) do
    agent = record_usage(state.agent, completion)

    agent =
      agent
      |> Ecto.Changeset.change(%{
        status: :waiting,
        current_activity: "Turn produced no post",
        turns_used: agent.turns_used + 1
      })
      |> Apiary.Repo.update!()

    notify(
      state.conductor,
      {:turn_done, state.agent.key, nil, %{turn | status: :in_progress}, state.mode}
    )

    broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

    %{state | agent: agent, active: false, ref: nil, pid: nil, task: nil, phase: :idle}
  end

  defp finish_verifier(state, turn, completion) do
    verdicts = turn.verdicts

    attrs = %{
      kind: :verify,
      task_key: "verify",
      to: turn.to,
      body: turn.say,
      taint: :trusted,
      tokens_in: completion.usage.tokens_in,
      tokens_out: completion.usage.tokens_out,
      meta: %{"verdicts" => verdicts, "model" => state.agent.model}
    }

    case Board.append(state.public_id, state.agent.key, attrs) do
      {:ok, payload} ->
        agent = record_usage(state.agent, completion)

        agent =
          agent
          |> Ecto.Changeset.change(%{
            status: :waiting,
            current_activity: "Verdict posted",
            turns_used: agent.turns_used + 1
          })
          |> Apiary.Repo.update!()

        notify(state.conductor, {:verify_done, state.agent.key, verdicts, payload})

        broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

        %{state | agent: agent, active: false, ref: nil, pid: nil, task: nil, phase: :idle}

      {:error, reason} ->
        fail_turn(state, {:board_rejected, reason})
    end
  end

  defp fail_turn(state, reason) do
    Logger.warning("agent #{state.agent.key} turn failed: #{inspect(reason)}")

    Board.append(state.public_id, state.agent.key, %{
      kind: :status,
      task_key: state.task && state.task.key,
      body: "My turn failed: #{format_reason(reason)}. Passing back to the coordinator.",
      taint: :trusted
    })

    agent =
      state.agent
      |> Ecto.Changeset.change(%{
        status: :failed,
        current_activity: "Turn failed",
        turns_used: state.agent.turns_used + 1
      })
      |> Apiary.Repo.update!()

    notify(state.conductor, {:turn_failed, state.agent.key, reason})
    broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

    %{state | agent: agent, active: false, ref: nil, pid: nil, task: nil, phase: :idle}
  end

  defp record_usage(agent, completion) do
    Runs.add_tokens(agent.run_id, completion.usage.tokens_in, completion.usage.tokens_out)

    agent
    |> Ecto.Changeset.change(%{
      tokens_in: agent.tokens_in + completion.usage.tokens_in,
      tokens_out: agent.tokens_out + completion.usage.tokens_out
    })
    |> Apiary.Repo.update!()
  end

  defp update_status(state, status, activity) do
    Runs.update_agent(state.agent, %{status: status, current_activity: activity})
  end

  defp refresh_agent(agent), do: Runs.get_agent(agent.run_id, agent.key) || agent

  defp notify(pid, message), do: send(pid, message)

  defp notify_exhausted(state, reason) do
    notify(state.conductor, {:agent_exhausted, state.agent.key, reason})

    state.agent
    |> Ecto.Changeset.change(%{status: :waiting, current_activity: "Budget exhausted"})
    |> Apiary.Repo.update!()
    |> then(&broadcast(state, {:agent_status, &1.key, agent_snapshot(&1)}))
  end

  defp broadcast(state, event) do
    Phoenix.PubSub.broadcast(Apiary.PubSub, Board.topic(state.public_id), event)
  end

  def agent_snapshot(agent) do
    %{
      status: agent.status,
      activity: agent.current_activity,
      turns_used: agent.turns_used,
      tokens_in: agent.tokens_in,
      tokens_out: agent.tokens_out
    }
  end

  defp format_reason({:http, status, _}), do: "provider returned #{status}"
  defp format_reason({:transport, _}), do: "network error"

  defp format_reason({:board_rejected, reason}),
    do: "board rejected the post (#{inspect(reason)})"

  defp format_reason(other), do: inspect(other)

  defp verify_stub do
    %{
      key: "verify",
      title: "Verify the work",
      owns: ["verdict"],
      must_not_touch: [],
      done_criteria: "one verdict per task",
      depends_on: []
    }
  end

  defp wake_stub do
    %{
      key: "conversation",
      title: "Reply to a mention",
      owns: ["a useful reply"],
      must_not_touch: ["other tasks"],
      done_criteria: "answer the mention or defer",
      depends_on: []
    }
  end
end
