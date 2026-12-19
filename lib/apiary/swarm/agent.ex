defmodule Apiary.Swarm.Agent do
  @moduledoc """
  One process per agent. It executes a single turn at a time, may run web
  search rounds when search is enabled, posts to the board, then reports back
  to the conductor.

  Blocking LLM HTTP calls run in tasks under `Apiary.TaskSupervisor` so the
  GenServer stays responsive to synchronous cancellation.
  """

  use GenServer, restart: :temporary

  alias Apiary.{Board, LLM, Runs, Search}
  alias Apiary.Board.Envelope
  alias Apiary.LLM.Request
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
    Process.flag(:trap_exit, true)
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

      Board.append(state.public_id, state.agent.key, %{
        kind: :status,
        body: "Turn timed out. Retry #{retries}/3 in #{retries}s."
      })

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
      {:search_done, queries, outcomes} ->
        {:noreply, finish_search(state, queries, outcomes)}

      {:ok, completion} ->
        state = %{state | agent: refresh_agent(state.agent)}

        if Budget.run_exhausted?(Runs.get_run!(state.run.id)) do
          {:noreply, exhaust_agent(state, state.agent, "run token budget exhausted")}
        else
          {:noreply, handle_completion(state, completion)}
        end

      {:error, reason} when reason in [:run_cap, :agent_cap] ->
        {:noreply, exhaust_agent(state, state.agent, "budget exhausted")}

      {:error, reason} ->
        {:noreply, fail_turn(state, reason)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{ref: ref} = state) do
    cancel_timer(state.deadline_ref)
    {:noreply, fail_turn(%{state | deadline_ref: nil}, {:task_down, reason})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cancel_timer(state.deadline_ref)
    cancel_timer(state.retry_ref)
    if state.pid, do: Process.exit(state.pid, :kill)
    :ok
  end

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
        Prompts.verifier_messages(agent, task || verify_stub(), run, board, search_results)
      else
        Prompts.turn_messages(agent, task || wake_stub(), run, board, search_results)
      end

    messages =
      if state.reminder do
        messages ++ [%{role: "user", content: "Format correction note: #{state.reminder}"}]
      else
        messages
      end

    request =
      Request.new(:turn, agent.model, messages,
        agent: %{key: agent.key, name: agent.name, role: agent.role},
        task: task,
        turn: agent.turns_used + 1
      )

    task_ref =
      Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
        Budget.complete(state.run, request)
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
    say_text = to_string(turn.say)
    truncated? = Map.get(completion, :finish_reason) == "length"
    verifier_missing_verdicts? = state.agent.role == :verifier and map_size(turn.verdicts) == 0

    cond do
      truncated? and state.agent.role == :verifier and verifier_missing_verdicts? and
          state.empty_retries < 2 ->
        finish_empty(
          state,
          turn,
          completion,
          "Your previous response was cut off before completing verdicts. Return a concise JSON object with \"verdicts\" first and a brief \"say\"."
        )

      truncated? and state.agent.role != :verifier and state.empty_retries < 2 ->
        finish_empty(
          state,
          turn,
          completion,
          "Your previous response was cut off at the output limit. Return a complete, concise JSON object with a shorter \"say\"."
        )

      truncated? and (state.agent.role != :verifier or verifier_missing_verdicts?) ->
        fail_turn(state, {:truncated, :length})

      true ->
        queries =
          if Search.enabled?(state.run) do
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

        has_deliverable? = turn.status == :done and String.length(String.trim(say_text)) >= 600

        if queries != [] and not has_deliverable? and
             Search.enabled?(state.run) and
             not Budget.turn_searches_exhausted?(state.turn_searches) and
             not Budget.searches_exhausted?(state.agent) do
          start_search(state, %{turn | searches: queries}, completion)
        else
          route_post_search(state, turn, completion)
        end
    end
  end

  defp route_post_search(state, turn, completion) do
    cond do
      state.agent.role == :verifier and state.mode == :wake ->
        finish_worker(state, turn, completion,
          allowed_kinds: [:answer, :question, :critique, :status],
          default_kind: :answer,
          notify_mode: :wake
        )

      state.agent.role == :verifier and state.task != nil and
        get_in(state.task.meta || %{}, ["require_verdict"]) == true and
          map_size(turn.verdicts) == 0 ->
        fail_turn(state, :missing_final_verdict)

      state.agent.role == :verifier and state.mode == :task and
        turn.kind in [:question, :critique] and turn.to != [] and map_size(turn.verdicts) == 0 ->
        finish_worker(state, turn, completion,
          allowed_kinds: [:question, :critique, :answer, :status],
          default_kind: :question,
          notify_mode: :verifier_question
        )

      state.agent.role == :verifier ->
        finish_verifier(state, turn, completion)

      true ->
        finish_worker(state, turn, completion)
    end
  end

  defp auto_search_query(state, turn) do
    chip = get_in(state.agent.meta || %{}, ["role_chip"])

    if Search.enabled?(state.run) and chip in ["RESEARCH", "ANALYST", "ANALYSIS"] and
         state.task != nil and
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
    turn_remaining = max(Budget.max_searches_per_turn() - state.turn_searches, 0)

    agent_remaining =
      case Budget.get(:max_searches_per_agent) do
        :infinity -> turn_remaining
        cap when is_integer(cap) -> max(cap - state.agent.searches_used, 0)
        _ -> turn_remaining
      end

    queries = Enum.take(turn.searches, min(turn_remaining, agent_remaining))

    if queries == [] do
      route_post_search(state, turn, completion)
    else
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

      run = state.run

      task_ref =
        Task.Supervisor.async_nolink(Apiary.TaskSupervisor, fn ->
          outcomes =
            Task.async_stream(
              queries,
              fn query -> Search.search_for(run, query, count: 8) end,
              max_concurrency: 4,
              timeout: 25_000,
              on_timeout: :kill_task
            )
            |> Enum.to_list()

          {:search_done, queries, outcomes}
        end)

      deadline_ref = Process.send_after(self(), {:turn_deadline, task_ref.ref}, 75_000)

      %{
        state
        | active: true,
          ref: task_ref.ref,
          pid: task_ref.pid,
          deadline_ref: deadline_ref,
          phase: :searching
      }
    end
  end

  defp finish_search(state, queries, outcomes) do
    state = %{state | active: false, ref: nil, pid: nil}

    successes =
      outcomes
      |> Enum.zip(queries)
      |> Enum.flat_map(fn
        {{:ok, {:ok, results}}, query} when results != [] -> [{query, results}]
        _ -> []
      end)

    # Failed and empty searches still consume the configured query budget.
    used = length(queries)

    {:ok, agent} =
      Runs.update_agent(state.agent, %{searches_used: state.agent.searches_used + used})

    state = %{state | agent: agent}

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
          | turn_searches: Budget.max_searches_per_turn(),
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
            Enum.map_join(results, "\n", fn r ->
              "- [#{Search.citation_id(r)}] [#{r.title}](#{r.url}) — #{r.snippet}"
            end)

          "Query: #{query}\n#{lines}"
        end)

      Board.append(state.public_id, state.agent.key, %{
        kind: :search,
        task_key: state.task && state.task.key,
        body: String.slice(body, 0, 64_000),
        taint: :untrusted,
        meta: %{
          "queries" => Enum.map(successes, &elem(&1, 0)),
          "results" => Enum.flat_map(successes, &elem(&1, 1))
        }
      })

      # Keep query boundaries until prompt selection, newest round first.
      accumulated = successes ++ (state.search_results || [])

      start_turn(
        %{
          state
          | turn_searches: state.turn_searches + used,
            input_taints: [:untrusted | state.input_taints],
            searched: true
        },
        state.task,
        state.mode,
        accumulated
      )
    end
  end

  defp finish_worker(state, turn, completion, opts \\ []) do
    if String.trim(to_string(turn.say || "")) == "" do
      finish_empty(state, turn, completion)
    else
      kind =
        case Keyword.get(opts, :allowed_kinds) do
          nil ->
            if turn.kind in @disallowed_worker_kinds, do: :proposal, else: turn.kind

          allowed ->
            default_kind = Keyword.get(opts, :default_kind, :answer)
            if turn.kind in allowed, do: turn.kind, else: default_kind
        end

      notify_mode = Keyword.get(opts, :notify_mode, state.mode)

      task_key =
        if notify_mode == :wake, do: nil, else: (state.task && state.task.key) || turn.task

      attrs = %{
        kind: kind,
        task_key: task_key,
        in_reply_to: nil,
        to: turn.to,
        body: turn.say,
        taint: derive_post_taint(state, state.search_results != nil),
        tokens_in: completion.usage.tokens_in,
        tokens_out: completion.usage.tokens_out,
        meta: %{
          "model" => state.agent.model,
          "parsed" => turn.parsed,
          "truncated" => Map.get(completion, :finish_reason) == "length",
          "searched" => state.turn_searches > 0 or state.agent.searches_used > 0,
          "searches_this_turn" => state.turn_searches,
          "reasoning_chars" => String.length(completion.reasoning || "")
        }
      }

      case Board.append(state.public_id, state.agent.key, attrs) do
        {:ok, payload} ->
          agent =
            state.agent
            |> Ecto.Changeset.change(%{
              status: :waiting,
              current_activity:
                if(turn.status == :done, do: "Turn complete", else: "Waiting on the board"),
              turns_used: state.agent.turns_used + 1
            })
            |> Apiary.Repo.update!()

          notify(
            state.conductor,
            {:turn_done, state.agent.key, task_key, payload, %{turn | kind: kind}, notify_mode}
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
  defp finish_empty(state, turn, completion, custom_hint \\ nil) do
    Logger.warning(
      "agent #{state.agent.key} produced no post (finish=#{inspect(completion.finish_reason)}); " <>
        "retry #{state.empty_retries + 1}/3"
    )

    agent = state.agent

    if state.empty_retries < 2 do
      hint =
        custom_hint ||
          "Your previous response had an empty 'say' field; please provide your findings in the JSON 'say' field."

      Board.append(state.public_id, agent.key, %{
        kind: :status,
        task_key: state.task && state.task.key,
        body: "Retry #{state.empty_retries + 1}/2: #{hint}"
      })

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
    raw_say = String.trim(to_string(turn.say || ""))

    cond do
      raw_say == "" and map_size(verdicts) == 0 ->
        finish_empty(state, turn, completion)

      map_size(verdicts) == 0 and not turn.parsed ->
        finish_empty(
          state,
          turn,
          completion,
          "Your verifier reply could not be parsed. Return valid JSON with \"verdicts\" first."
        )

      true ->
        body =
          if raw_say != "" do
            turn.say
          else
            "Verdicts: " <> Enum.map_join(verdicts, ", ", fn {k, v} -> "`#{k}`=#{v}" end)
          end

        task_key = (state.task && state.task.key) || "verify"

        attrs = %{
          kind: :verify,
          task_key: task_key,
          to: turn.to,
          body: body,
          taint: derive_post_taint(state, state.search_results != nil),
          tokens_in: completion.usage.tokens_in,
          tokens_out: completion.usage.tokens_out,
          meta: %{
            "verdicts" => verdicts,
            "model" => state.agent.model,
            "truncated" => Map.get(completion, :finish_reason) == "length"
          }
        }

        case Board.append(state.public_id, state.agent.key, attrs) do
          {:ok, payload} ->
            agent =
              state.agent
              |> Ecto.Changeset.change(%{
                status: :waiting,
                current_activity: "Verdict posted",
                turns_used: state.agent.turns_used + 1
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
      meta: agent.meta,
      turns_used: agent.turns_used,
      searches_used: agent.searches_used,
      tokens_in: agent.tokens_in,
      tokens_out: agent.tokens_out
    }
  end

  defp format_reason(reason) do
    LLM.Error.describe(reason) || describe_internal(reason)
  end

  defp describe_internal({:truncated, :length}), do: "response hit the maximum output length"
  defp describe_internal({:task_down, _}), do: "worker task exited unexpectedly"
  defp describe_internal({:board_rejected, :empty_body}), do: "post was empty"

  defp describe_internal({:board_rejected, :body_too_long}),
    do: "post exceeded 64,000 characters"

  defp describe_internal({:board_rejected, :no_board}), do: "board is closed"

  defp describe_internal({:board_rejected, {:disallowed_kind, kind, _role}}),
    do: "disallowed message kind #{kind}"

  defp describe_internal({:board_rejected, _reason}), do: "board rejected the post"

  defp describe_internal(atom) when is_atom(atom),
    do: atom |> Atom.to_string() |> String.replace("_", " ")

  defp describe_internal(_other), do: "unexpected turn error"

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
