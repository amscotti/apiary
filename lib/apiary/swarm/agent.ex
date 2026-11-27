defmodule Apiary.Swarm.Agent do
  @moduledoc """
  One process per agent. It executes a single turn at a time, may run web
  search rounds when search is enabled, posts to the board, then reports back
  to the conductor.

  Blocking LLM HTTP calls run in tasks under `Apiary.TaskSupervisor` so the
  GenServer stays responsive to synchronous cancellation.
  """

  use GenServer, restart: :temporary

  alias Apiary.{Board, Runs, Search}
  alias Apiary.Board.Envelope
  alias Apiary.Swarm.{Budget, Names, Prompts, Turn}

  require Logger

  @disallowed_worker_kinds [:verify, :summary, :task, :approval, :system]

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
      [{pid, _}] ->
        try do
          GenServer.call(pid, :cancel, 2_000)
        catch
          :exit, _ -> :ok
        end

      [] ->
        :ok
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
           deadline_ref: nil,
           retry_ref: nil,
           retry_token: nil,
           phase: :idle,
           search_results: nil,
           input_taints: [],
           turn_searches: 0,
           empty_retries: 0,
           retries: 0,
           reminder: nil,
           searched: false
         }}
    end
  end

  @impl true
  def handle_cast({:turn, task, mode}, state) do
    if state.active do
      {:noreply, state}
    else
      {:noreply, start_turn(state, task, mode, nil, true)}
    end
  end

  def handle_cast(:cancel, state) do
    {:noreply, do_cancel(state)}
  end

  @impl true
  def handle_call(:cancel, _from, state) do
    {:reply, :ok, do_cancel(state)}
  end

  @impl true
  def handle_info({:turn_deadline, ref}, %{ref: ref, active: true} = state) do
    if state.pid, do: Process.exit(state.pid, :kill)
    Process.demonitor(ref, [:flush])

    if state.retries < 3 do
      retries = state.retries + 1
      token = make_ref()
      retry_ref = Process.send_after(self(), {:retry_turn, token}, 1_000 * retries)

      {:noreply,
       %{
         state
         | retries: retries,
           active: false,
           ref: nil,
           pid: nil,
           deadline_ref: nil,
           retry_ref: retry_ref,
           retry_token: token,
           phase: :idle
       }}
    else
      {:noreply, fail_turn(state, :timeout)}
    end
  end

  def handle_info({:retry_turn, token}, %{retry_token: token, active: false} = state)
      when is_reference(token) do
    {:noreply,
     start_turn(
       %{state | retry_ref: nil, retry_token: nil},
       state.task,
       state.mode,
       state.search_results
     )}
  end

  def handle_info({ref, result}, %{ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    cancel_timer(state.deadline_ref)
    state = %{state | deadline_ref: nil}

    case result do
      {:ok, completion} ->
        {:noreply, handle_completion(state, completion)}

      {:error, reason} ->
        {:noreply, fail_turn(state, reason)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{ref: ref} = state) do
    cancel_timer(state.deadline_ref)
    {:noreply, fail_turn(%{state | deadline_ref: nil}, {:task_down, reason})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp do_cancel(state) do
    cancel_timer(state.deadline_ref)
    cancel_timer(state.retry_ref)
    if state.pid, do: Process.exit(state.pid, :kill)
    if state.ref, do: Process.demonitor(state.ref, [:flush])

    %{
      state
      | active: false,
        task: nil,
        ref: nil,
        pid: nil,
        deadline_ref: nil,
        retry_ref: nil,
        retry_token: nil,
        search_results: nil,
        input_taints: [],
        phase: :idle
    }
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  # -- turn lifecycle ---------------------------------------------------------

  defp start_turn(state, task, mode, search_results, reset \\ false) do
    cancel_timer(state.retry_ref)
    cancel_timer(state.deadline_ref)

    state =
      if reset do
        %{
          state
          | turn_searches: 0,
            empty_retries: 0,
            retries: 0,
            reminder: nil,
            retry_ref: nil,
            retry_token: nil,
            deadline_ref: nil
        }
      else
        %{state | retry_ref: nil, retry_token: nil, deadline_ref: nil}
      end

    agent = refresh_agent(state.agent)

    cond do
      Budget.agent_exhausted?(agent) ->
        exhaust_agent(
          state,
          agent,
          "token budget exhausted (#{agent.tokens_in + agent.tokens_out})"
        )

      Budget.turns_exhausted?(agent) ->
        exhaust_agent(state, agent, "turn limit reached (#{agent.turns_used})")

      true ->
        do_start_turn(state, agent, task, mode, search_results)
    end
  end

  defp exhaust_agent(state, agent, reason) do
    updated =
      agent
      |> Ecto.Changeset.change(%{status: :waiting, current_activity: "Limit reached: #{reason}"})
      |> Apiary.Repo.update!()

    notify(state.conductor, {:agent_exhausted, updated.key, reason})
    broadcast(state, {:agent_status, updated.key, agent_snapshot(updated)})

    %{
      state
      | agent: updated,
        active: false,
        ref: nil,
        pid: nil,
        task: nil,
        phase: :idle,
        search_results: nil,
        input_taints: []
    }
  end

  defp do_start_turn(state, agent, task, mode, search_results) do
    run = Runs.get_run!(state.run.id)

    pinned_seqs =
      run.id
      |> Runs.list_tasks()
      |> Enum.map(& &1.result_seq)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    pinned = Runs.get_messages_by_seqs(run.id, pinned_seqs)
    recent = Runs.list_messages(run.id, 20)
    board = (pinned ++ recent) |> Enum.uniq_by(& &1.seq) |> Enum.sort_by(& &1.seq)
    input_taints = Enum.map(board, & &1.taint)

    messages =
      if agent.role == :verifier do
        Prompts.verifier_messages(agent, task || verify_stub(), run, board)
      else
        Prompts.turn_messages(agent, task || wake_stub(), run, board, search_results)
      end

    messages =
      if state.reminder do
        messages ++ [%{role: "user", content: "Format correction note: #{state.reminder}"}]
      else
        messages
      end

    request = %{
      model: agent.model,
      messages: messages,
      purpose: :turn,
      agent: %{key: agent.key, name: agent.name, role: agent.role},
      task: task,
      turn: agent.turns_used + 1,
      temperature: 0.5,
      max_tokens: 16_384
    }

    task_ref =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        Apiary.LLM.client_for(state.run).stream(request, fn _delta -> :ok end)
      end)

    deadline_ref = Process.send_after(self(), {:turn_deadline, task_ref.ref}, 300_000)

    activity =
      cond do
        agent.role == :verifier -> "Auditing deliverables"
        search_results != nil -> "Synthesizing retrieved sources"
        true -> "Analyzing brief & context"
      end

    update_status(state, :thinking, activity)

    broadcast(
      state,
      {:agent_status, agent.key,
       %{
         status: :thinking,
         activity: activity,
         turns_used: agent.turns_used,
         searches_used: agent.searches_used,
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
        deadline_ref: deadline_ref,
        phase: :working,
        search_results: search_results,
        input_taints: input_taints,
        searched: state.searched or search_results != nil
    }
  end

  defp handle_completion(state, %{text: text} = completion) do
    turn = Turn.parse(text)

    queries =
      if Search.enabled?() do
        case turn.searches do
          [] ->
            case auto_search_query(state, turn) do
              nil -> []
              query -> [query]
            end

          list ->
            list
        end
      else
        []
      end

    say_text = to_string(turn.say)
    has_deliverable? = turn.status == :done and String.length(String.trim(say_text)) >= 600

    cond do
      queries != [] and not has_deliverable? and
        Search.enabled?() and
        not Budget.turn_searches_exhausted?(state.turn_searches) and
          not Budget.searches_exhausted?(state.agent) ->
        start_search(state, %{turn | searches: queries}, completion)

      state.agent.role == :verifier ->
        finish_verifier(state, turn, completion)

      true ->
        finish_worker(state, turn, completion)
    end
  end

  defp auto_search_query(state, turn) do
    chip = get_in(state.agent.meta || %{}, ["role_chip"])

    if Search.enabled?() and chip in ["RESEARCH", "ANALYST", "ANALYSIS"] and state.task != nil and
         state.agent.searches_used == 0 and turn.status == :done and turn.search == nil and
         state.mode == :task do
      title =
        (Map.get(state.task, :title) || Map.get(state.task, :key) || "")
        |> to_string()
        |> String.slice(0, 120)

      String.slice("#{title} #{state.run.prompt}", 0, 120)
    end
  end

  defp start_search(state, turn, completion) do
    agent = record_usage(state.agent, completion)
    state = %{state | agent: agent}

    remaining = Budget.max_searches_per_turn() - state.turn_searches
    queries = Enum.take(turn.searches, max(remaining, 0))

    activity =
      "Searching #{length(queries)} web source#{if length(queries) == 1, do: "", else: "s"}"

    update_status(state, :working, activity)

    broadcast(
      state,
      {:agent_status, state.agent.key,
       %{
         status: :working,
         activity: activity,
         turns_used: state.agent.turns_used,
         searches_used: state.agent.searches_used,
         tokens_in: state.agent.tokens_in,
         tokens_out: state.agent.tokens_out
       }}
    )

    outcomes =
      Task.async_stream(queries, fn query -> Search.search(query, count: 8) end,
        max_concurrency: 3,
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Enum.to_list()

    successes =
      outcomes
      |> Enum.zip(queries)
      |> Enum.flat_map(fn
        {{:ok, {:ok, results}}, query} when results != [] -> [{query, results}]
        _ -> []
      end)

    if successes == [] do
      reason_text = format_search_failure(outcomes)
      Logger.warning("search failed: #{inspect(outcomes)}")

      Board.append(state.public_id, state.agent.key, %{
        kind: :status,
        task_key: state.task && state.task.key,
        body: "Search unavailable (#{reason_text}); answering from existing knowledge.",
        taint: derive_post_taint(state, false)
      })

      start_turn(
        %{
          state
          | active: false,
            turn_searches: Budget.max_searches_per_turn(),
            searched: true
        },
        state.task,
        state.mode,
        state.search_results
      )
    else
      body =
        Enum.map_join(successes, "\n", fn {query, results} ->
          lines =
            Enum.map_join(results, "\n", fn r -> "- [#{r.title}](#{r.url}) — #{r.snippet}" end)

          "Query: #{query}\n#{lines}"
        end)

      Board.append(state.public_id, state.agent.key, %{
        kind: :search,
        task_key: state.task && state.task.key,
        body: body,
        taint: :untrusted,
        meta: %{
          "queries" => Enum.map(successes, &elem(&1, 0)),
          "results" => Enum.flat_map(successes, &elem(&1, 1))
        }
      })

      used = length(successes)

      agent =
        state.agent
        |> Ecto.Changeset.change(%{searches_used: state.agent.searches_used + used})
        |> Apiary.Repo.update!()

      accumulated =
        ((state.search_results || []) ++ Enum.flat_map(successes, &elem(&1, 1)))
        |> Enum.uniq_by(& &1.url)

      start_turn(
        %{
          state
          | agent: agent,
            active: false,
            task: state.task,
            turn_searches: state.turn_searches + used,
            input_taints: [:untrusted | state.input_taints],
            searched: true
        },
        state.task,
        state.mode,
        accumulated
      )
    end
  end

  defp finish_worker(state, turn, completion) do
    if String.trim(turn.say) == "" do
      finish_empty(state, turn, completion)
    else
      kind = if turn.kind in @disallowed_worker_kinds, do: :proposal, else: turn.kind

      attrs = %{
        kind: kind,
        task_key: (state.task && state.task.key) || turn.task,
        in_reply_to: nil,
        to: turn.to,
        body: turn.say,
        taint: derive_post_taint(state, state.search_results != nil),
        tokens_in: completion.usage.tokens_in,
        tokens_out: completion.usage.tokens_out,
        meta: %{
          "model" => state.agent.model,
          "parsed" => turn.parsed,
          "searched" => state.turn_searches > 0 or state.agent.searches_used > 0,
          "searches_this_turn" => state.turn_searches,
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

          task_key = (state.task && state.task.key) || turn.task

          notify(
            state.conductor,
            {:turn_done, state.agent.key, task_key, payload, %{turn | kind: kind}, state.mode}
          )

          broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

          %{
            state
            | agent: agent,
              active: false,
              ref: nil,
              pid: nil,
              task: nil,
              phase: :idle,
              search_results: nil,
              input_taints: [],
              turn_searches: 0,
              empty_retries: 0,
              retries: 0,
              reminder: nil
          }

        {:error, reason} ->
          fail_turn(state, {:board_rejected, reason})
      end
    end
  end

  # An empty turn is a retry, not a post. The board stays free of "no post" noise.
  defp finish_empty(state, turn, completion) do
    Logger.warning(
      "agent #{state.agent.key} produced no post (finish=#{inspect(completion.finish_reason)}); " <>
        "retry #{state.empty_retries + 1}/3"
    )

    agent = record_usage(state.agent, completion)

    if state.empty_retries < 2 do
      hint =
        "Your previous response had an empty 'say' field; please provide your findings in the JSON 'say' field."

      start_turn(
        %{
          state
          | agent: agent,
            active: false,
            empty_retries: state.empty_retries + 1,
            reminder: hint
        },
        state.task,
        state.mode,
        state.search_results
      )
    else
      agent =
        agent
        |> Ecto.Changeset.change(%{
          status: :waiting,
          current_activity: "Turn produced no post (#{completion.finish_reason || "empty"})",
          turns_used: agent.turns_used + 1
        })
        |> Apiary.Repo.update!()

      task_key = (state.task && state.task.key) || turn.task

      notify(
        state.conductor,
        {:turn_done, state.agent.key, task_key, nil, %{turn | status: :in_progress}, state.mode}
      )

      broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

      %{
        state
        | agent: agent,
          active: false,
          ref: nil,
          pid: nil,
          task: nil,
          phase: :idle,
          search_results: nil,
          input_taints: [],
          turn_searches: 0,
          empty_retries: 0,
          retries: 0,
          reminder: nil
      }
    end
  end

  defp finish_verifier(state, turn, completion) do
    verdicts = turn.verdicts

    attrs = %{
      kind: :verify,
      task_key: "verify",
      to: turn.to,
      body: turn.say,
      taint: derive_post_taint(state, state.search_results != nil),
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

        %{
          state
          | agent: agent,
            active: false,
            ref: nil,
            pid: nil,
            task: nil,
            input_taints: [],
            phase: :idle
        }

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

    task_key = state.task && state.task.key
    notify(state.conductor, {:turn_failed, state.agent.key, task_key, reason})
    broadcast(state, {:agent_status, agent.key, agent_snapshot(agent)})

    %{
      state
      | agent: agent,
        active: false,
        ref: nil,
        pid: nil,
        task: nil,
        deadline_ref: nil,
        retry_ref: nil,
        retry_token: nil,
        input_taints: [],
        phase: :idle
    }
  end

  defp derive_post_taint(state, searched?) do
    inputs = if searched?, do: [:untrusted | state.input_taints], else: state.input_taints

    case Envelope.derive_taint(inputs) do
      :trusted -> :trusted
      _ -> :derived
    end
  end

  defp format_search_failure(outcomes) do
    cond do
      Enum.any?(outcomes, &match?({:ok, {:ok, []}}, &1)) ->
        "no matching results returned"

      Enum.any?(outcomes, &match?({:ok, {:error, :search_disabled}}, &1)) ->
        "web search disabled"

      Enum.any?(outcomes, &match?({:ok, {:error, :missing_api_key}}, &1)) ->
        "missing search API key"

      Enum.any?(outcomes, &match?({:exit, :timeout}, &1)) ->
        "search request timed out"

      true ->
        "search service unavailable"
    end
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

  defp broadcast(state, event) do
    Phoenix.PubSub.broadcast(Apiary.PubSub, Board.topic(state.public_id), event)
  end

  def agent_snapshot(agent) do
    %{
      status: agent.status,
      activity: agent.current_activity,
      turns_used: agent.turns_used,
      searches_used: agent.searches_used,
      tokens_in: agent.tokens_in,
      tokens_out: agent.tokens_out
    }
  end

  defp format_reason(:timeout), do: "turn timed out"
  defp format_reason(:empty_stream), do: "provider returned an empty stream"
  defp format_reason({:stream_error, _}), do: "provider returned a stream error"
  defp format_reason({:http, status, _}), do: "provider returned HTTP #{status}"
  defp format_reason({:transport, _}), do: "network error"
  defp format_reason({:task_down, _}), do: "worker task exited unexpectedly"
  defp format_reason({:board_rejected, :empty_body}), do: "post was empty"
  defp format_reason({:board_rejected, :body_too_long}), do: "post exceeded 64,000 characters"
  defp format_reason({:board_rejected, :no_board}), do: "board is closed"

  defp format_reason({:board_rejected, {:disallowed_kind, kind, _role}}),
    do: "disallowed message kind #{kind}"

  defp format_reason({:board_rejected, _reason}), do: "board rejected the post"

  defp format_reason(atom) when is_atom(atom),
    do: atom |> Atom.to_string() |> String.replace("_", " ")

  defp format_reason(_other), do: "unexpected turn error"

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
