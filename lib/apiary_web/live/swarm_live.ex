defmodule ApiaryWeb.SwarmLive do
  use ApiaryWeb, :live_view

  import ApiaryWeb.SwarmComponents

  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.Runs.SignalPage
  alias Apiary.LLM.Scripted
  alias Apiary.Swarm.{Budget, Verification}

  @terminal_statuses [:complete, :failed, :capped, :stopped]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:prompt, "")
     |> assign(:start_form, to_form(%{"prompt" => ""}))
     |> assign(:draft_text, "")
     |> assign(:steer_form, to_form(%{"body" => ""}))
     |> assign(:demo, false)
     |> assign(:error, nil)
     |> assign(:tape, %SignalPage{filter: :all})
     |> assign(:inspected_message, nil)
     |> assign(:inspector, nil)
     |> assign(:motion_paused, false)
     |> assign(:synthesizing, false)
     |> assign(:board_alive, false)
     |> assign(:guidance_error, nil)
     |> assign(:inspected_report_body, nil)
     |> assign(:subscribed_topic, nil)
     |> assign(:tick_ref, nil)
     |> assign(:messages_by_seq, %{})
     |> assign(:show_shortcuts, false)
     |> assign(:now, DateTime.utc_now())
     |> assign(:run, nil)
     |> assign(:pending_delete, nil)
     |> assign(:artifacts, [])
     |> assign(:phase, :landing)
     |> assign(:page_title, nil)}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) when is_binary(id) do
    case Runs.get_run_by_public_id(id) do
      nil ->
        {:noreply,
         socket
         |> sync_subscription(nil)
         |> cancel_tick()
         |> push_navigate(to: ~p"/")}

      run ->
        socket =
          socket
          |> sync_subscription(Board.topic(run.public_id))
          |> sync_tick(run.status)

        tape = SignalPage.load(run.id, :all)
        agents = Runs.list_agents(run.id)
        tasks = Runs.list_tasks(run.id)

        roster =
          agents
          |> Enum.reject(&(&1.role == :human))
          |> Enum.map(&roster_entry/1)

        synthesizing? =
          run.status == :running and
            (get_in(run.meta || %{}, ["stage"]) == "synthesizing" or
               Enum.any?(agents, fn a ->
                 a.key == "orchestra" and
                   String.contains?(to_string(a.current_activity), "Synthesizing")
               end))

        artifacts = Artifacts.list(run)

        socket =
          assign(socket,
            phase: :run,
            page_title: "#{run.title || "Run #{run.public_id}"} · Apiary",
            run: run,
            run_status: run.status,
            synthesizing: synthesizing?,
            board_alive: Board.alive?(run.public_id),
            guidance_error: nil,
            inspected_report_body: nil,
            agents: agents,
            roster: roster,
            tasks: tasks,
            messages_by_seq: tape.by_seq,
            pending_delete: nil,
            inspector: nil,
            stats: %{
              tokens_in: run.tokens_in,
              tokens_out: run.tokens_out,
              messages: max(run.message_count, map_size(tape.by_seq))
            },
            goal: get_in(run.meta || %{}, ["goal"]),
            done_looks_like: get_in(run.meta || %{}, ["done_looks_like"]),
            artifacts: artifacts
          )

        {:noreply, show_tape(socket, tape)}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     socket
     |> sync_subscription(nil)
     |> cancel_tick()
     |> assign(
       phase: :landing,
       page_title: nil,
       run: nil,
       inspector: nil,
       inspected_report_body: nil,
       synthesizing: false,
       board_alive: false,
       guidance_error: nil,
       messages_by_seq: %{},
       inspected_message: nil,
       tape: %SignalPage{filter: :all},
       show_shortcuts: false
     )
     |> load_history("", 1)}
  end

  # -- Landing & Shared Events -----------------------------------------------

  @impl true
  def handle_event(event, _, %{assigns: %{phase: :run}} = socket)
      when event in ~w(history_search history_page request_delete cancel_delete confirm_delete),
      do: {:noreply, socket}

  def handle_event("history_search", %{"query" => query}, socket) when is_binary(query) do
    {:noreply, load_history(socket, String.slice(query, 0, 200), 1)}
  end

  def handle_event("history_page", %{"direction" => dir}, socket) do
    page = socket.assigns.history.page + if(dir == "next", do: 1, else: -1)
    {:noreply, load_history(socket, socket.assigns.history.query, page)}
  end

  def handle_event("request_delete", %{"id" => id}, socket) do
    run = Map.get(socket.assigns.history.deletable, id)
    {:noreply, pending_delete(socket, run)}
  end

  def handle_event("cancel_delete", _, socket), do: {:noreply, pending_delete(socket, nil)}

  def handle_event("confirm_delete", %{"id" => id}, socket) do
    case socket.assigns.pending_delete do
      %{public_id: ^id} = run ->
        history = socket.assigns.history

        socket =
          case Runs.delete_run(run) do
            {:ok, _} ->
              put_flash(socket, :info, "Run #{id} and its artifacts deleted.")

            {:error, :artifacts} ->
              put_flash(socket, :error, "Could not remove the run's artifacts.")

            {:error, _} ->
              put_flash(socket, :error, "Run changed or is still active. Nothing deleted.")
          end

        {:noreply, load_history(socket, history.query, history.page)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("start", params, socket) do
    mode = if params["demo"] in ["true", "on", "1"], do: :demo, else: :live

    prompt =
      if mode == :demo, do: Scripted.example_prompt(), else: String.trim(params["prompt"] || "")

    cond do
      mode == :live and not Apiary.LLM.configured?() ->
        {:noreply,
         assign(socket, :error, "Choose Scripted demo or configure a live provider first.")}

      prompt == "" ->
        {:noreply, assign(socket, :error, "Give the swarm something to work on.")}

      true ->
        case Runs.start_run(prompt, mode: mode) do
          {:ok, run} ->
            {:noreply, push_patch(socket, to: ~p"/runs/#{run.public_id}")}

          {:error, %Ecto.Changeset{} = changeset} ->
            {:noreply,
             assign(socket, :error, "Could not start: #{format_changeset_errors(changeset)}")}

          {:error, reason} ->
            {:noreply, assign(socket, :error, "Could not start: #{format_error(reason)}")}
        end
    end
  end

  def handle_event("starter", %{"text" => text}, socket) do
    {:noreply,
     assign(socket,
       prompt: text,
       start_form: to_form(%{"prompt" => text}),
       error: nil
     )}
  end

  def handle_event("toggle_demo", _params, socket) do
    {:noreply, assign(socket, demo: !socket.assigns.demo, error: nil)}
  end

  def handle_event("stop", _params, socket) do
    Runs.stop_run(socket.assigns.run)
    {:noreply, assign(socket, run_status: :stopped, synthesizing: false, board_alive: false)}
  end

  def handle_event("toggle_motion", _params, socket) do
    {:noreply, assign(socket, :motion_paused, !socket.assigns.motion_paused)}
  end

  # -- Inspector Modal Events ------------------------------------------------

  def handle_event(event, _, %{assigns: %{phase: :landing}} = socket)
      when event in ~w(select_message filter signal_page),
      do: {:noreply, socket}

  def handle_event("select_agent", %{"key" => key}, socket) do
    {:noreply, set_inspector(socket, {:agent, key})}
  end

  def handle_event("select_channel", %{"from" => from, "to" => to}, socket) do
    {:noreply, set_inspector(socket, {:channel, from, to})}
  end

  def handle_event("select_message", %{"seq" => seq}, socket) do
    case Integer.parse(to_string(seq)) do
      {num, ""} ->
        {:noreply, set_inspector(socket, {:message, num})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("open_report", _params, socket) do
    name = "report.md"

    body = load_report_body(socket.assigns.run, name, socket.assigns.messages_by_seq)

    {:noreply,
     socket
     |> assign(:inspected_report_body, body)
     |> set_inspector({:report, name})}
  end

  def handle_event("close_inspector", _params, socket) do
    {:noreply, set_inspector(socket, nil)}
  end

  def handle_event("close_detail", _params, socket) do
    {:noreply, set_inspector(socket, nil)}
  end

  def handle_event("navigate_message", %{"direction" => dir}, socket) do
    tape = socket.assigns.tape
    visible = SignalPage.ordered(tape)
    inspected = socket.assigns.inspected_message
    current = if inspected && SignalPage.matches?(inspected, tape.filter), do: inspected

    next =
      case {dir, current} do
        {"prev", nil} -> List.last(visible)
        {"next", nil} -> List.first(visible)
        {"prev", msg} -> Enum.find(visible, &(&1.seq < msg.seq))
        {"next", msg} -> Enum.find(Enum.reverse(visible), &(&1.seq > msg.seq))
        _ -> nil
      end

    cond do
      current && not Map.has_key?(tape.by_seq, current.seq) ->
        # The selected signal can be evicted by live arrivals, or opened by
        # a task link far outside the current page. Navigate from its sequence.
        direction = if dir == "prev", do: :older, else: :newer
        page = SignalPage.load(socket.assigns.run.id, tape.filter, {direction, current.seq})

        if map_size(page.by_seq) > 0,
          do: {:noreply, show_tape(socket, page, direction)},
          else: {:noreply, socket}

      next ->
        {:noreply, set_inspector(socket, {:message, next.seq})}

      dir == "prev" and tape.older? ->
        {:noreply, move_tape(socket, :older, true)}

      dir == "next" and tape.newer? ->
        {:noreply, move_tape(socket, :newer, true)}

      true ->
        {:noreply, socket}
    end
  end

  # -- Signal Tape Filter & Guidance Events ----------------------------------

  def handle_event("filter", %{"filter" => filter}, socket) do
    tape = SignalPage.load(socket.assigns.run.id, filter_atom(filter))
    {:noreply, show_tape(socket, tape)}
  end

  def handle_event("signal_page", %{"direction" => dir}, socket) do
    case {dir, socket.assigns.tape} do
      {"older", %{older?: true}} -> {:noreply, move_tape(socket, :older)}
      {"newer", %{newer?: true}} -> {:noreply, move_tape(socket, :newer)}
      {"latest", %{newer?: true}} -> {:noreply, move_tape(socket, :latest)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("quote", %{"seq" => seq}, socket) do
    with {num, ""} <- Integer.parse(to_string(seq)),
         message when not is_nil(message) <- indexed_message(socket, num) do
      quoted = "> ##{num} #{message.sender_name}: #{String.slice(message.body, 0, 140)}\n\n"

      {:noreply,
       socket
       |> assign(draft_text: quoted, steer_form: to_form(%{"body" => quoted}))
       |> set_inspector(nil)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("demo_followup", _, socket) do
    handle_event("send", %{"body" => Scripted.example_followup()}, socket)
  end

  def handle_event("send", %{"body" => body}, socket) do
    trimmed = String.trim(body)
    run = socket.assigns[:run]

    cond do
      trimmed == "" ->
        {:noreply, socket}

      is_nil(run) or socket.assigns.run_status in [:stopped, :failed, :capped] ->
        {:noreply,
         assign(socket,
           draft_text: body,
           steer_form: to_form(%{"body" => body}),
           board_alive: false,
           guidance_error:
             "This run has ended and its board is closed. Start a new run to continue."
         )}

      true ->
        with {:ok, _resumed} <- ensure_board_ready(run),
             {:ok, _payload} <-
               Board.append(run.public_id, "you", %{
                 kind: :question,
                 body: trimmed,
                 to: Apiary.Board.Mentions.parse(trimmed)
               }) do
          {:noreply,
           socket
           |> assign(
             draft_text: "",
             steer_form: to_form(%{"body" => ""}),
             guidance_error: nil,
             board_alive: true
           )
           |> push_event("clear_composer", %{})}
        else
          {:error, :no_board} ->
            {:noreply,
             assign(socket,
               draft_text: body,
               steer_form: to_form(%{"body" => body}),
               board_alive: false,
               guidance_error:
                 "This run's board is closed. Start a new run to send further guidance."
             )}

          {:error, reason} ->
            {:noreply,
             assign(socket,
               draft_text: body,
               steer_form: to_form(%{"body" => body}),
               guidance_error: format_board_error(reason)
             )}
        end
    end
  end

  def handle_event("shortcuts", _params, socket) do
    {:noreply, assign(socket, :show_shortcuts, not socket.assigns.show_shortcuts)}
  end

  def handle_event("close_shortcuts", _params, socket) do
    {:noreply, assign(socket, :show_shortcuts, false)}
  end

  # -- PubSub Updates --------------------------------------------------------

  @impl true
  def handle_info({:message, payload}, socket) do
    tape = SignalPage.insert(socket.assigns.tape, payload)

    socket =
      if tape != socket.assigns.tape do
        socket
        |> assign(:tape, tape)
        |> stream_insert(:messages, payload, at: 0, limit: SignalPage.size())
      else
        socket
      end

    socket =
      socket
      |> update(:messages_by_seq, fn map ->
        map |> Map.put(payload.seq, payload) |> trim_index()
      end)
      |> update(:stats, fn stats ->
        %{stats | messages: stats.messages + 1}
      end)
      |> update_roster_activity(payload)

    socket =
      if payload.kind == :summary do
        assign(socket, :artifacts, Artifacts.list(socket.assigns.run))
      else
        socket
      end

    {:noreply, socket}
  end

  # Token-by-token draft events are intentionally ignored in Observatory view.
  def handle_info({:draft, _key, _text}, socket), do: {:noreply, socket}

  def handle_info({:agent_status, key, snapshot}, socket) do
    roster =
      Enum.map(socket.assigns.roster, fn agent ->
        if agent.key == key do
          agent
          |> Map.put(:status, snapshot.status)
          |> Map.put(:activity, snapshot.activity)
          |> Map.put(:meta, Map.get(snapshot, :meta, agent.meta))
          |> Map.put(:tokens_in, snapshot.tokens_in)
          |> Map.put(:tokens_out, snapshot.tokens_out)
          |> Map.put(:turns_used, snapshot.turns_used)
          |> Map.put(:searches_used, Map.get(snapshot, :searches_used, agent.searches_used))
        else
          agent
        end
      end)

    agents =
      Enum.map(socket.assigns.agents, fn agent ->
        if agent.key == key do
          %{
            agent
            | status: snapshot.status,
              current_activity: snapshot.activity,
              meta: Map.get(snapshot, :meta, agent.meta),
              tokens_in: snapshot.tokens_in,
              tokens_out: snapshot.tokens_out,
              turns_used: snapshot.turns_used,
              searches_used: Map.get(snapshot, :searches_used, agent.searches_used)
          }
        else
          agent
        end
      end)

    synthesizing =
      if key == "orchestra" and
           String.contains?(to_string(snapshot.activity), "Synthesizing") do
        true
      else
        socket.assigns.synthesizing
      end

    {:noreply, assign(socket, roster: roster, agents: agents, synthesizing: synthesizing)}
  end

  def handle_info({:run_status, %{status: status} = payload}, socket) do
    run = Runs.get_run_by_public_id(socket.assigns.run.public_id)
    tasks = Runs.list_tasks(run.id)

    synthesizing =
      cond do
        status in @terminal_statuses -> false
        payload[:stage] == :synthesizing -> true
        get_in(run.meta || %{}, ["stage"]) == "synthesizing" -> true
        true -> socket.assigns.synthesizing
      end

    artifacts = Artifacts.list(run)

    socket =
      socket
      |> assign(
        run: run,
        page_title: "#{payload[:title] || run.title || "Run #{run.public_id}"} · Apiary",
        run_status: status,
        synthesizing: synthesizing,
        board_alive: Board.alive?(run.public_id),
        tasks: tasks,
        goal: payload[:goal] || socket.assigns.goal,
        done_looks_like: payload[:done_looks_like] || socket.assigns.done_looks_like,
        artifacts: artifacts,
        stats: %{
          tokens_in: run.tokens_in,
          tokens_out: run.tokens_out,
          messages: max(run.message_count, map_size(socket.assigns.messages_by_seq))
        }
      )
      |> sync_tick(status)

    socket =
      case socket.assigns.inspector do
        {:report, name} when status == :complete ->
          assign(
            socket,
            :inspected_report_body,
            load_report_body(run, name, socket.assigns.messages_by_seq)
          )

        _ ->
          socket
      end

    socket =
      if payload[:title] do
        socket
        |> assign(:run, %{run | title: payload[:title]})
        |> assign(:page_title, "#{payload[:title]} · Apiary")
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info(:agents_changed, socket) do
    agents = Runs.list_agents(socket.assigns.run.id)

    roster =
      agents
      |> Enum.reject(&(&1.role == :human))
      |> Enum.map(&roster_entry/1)

    {:noreply, assign(socket, agents: agents, roster: roster)}
  end

  def handle_info(:tasks_changed, socket) do
    {:noreply, assign(socket, :tasks, Runs.list_tasks(socket.assigns.run.id))}
  end

  def handle_info(:tick, socket) do
    socket =
      case {socket.assigns.phase, socket.assigns[:run]} do
        {:run, %{} = run} ->
          fresh = Runs.get_run_by_public_id(run.public_id) || run

          socket
          |> assign(
            run: fresh,
            run_status: fresh.status,
            now: DateTime.utc_now(),
            stats: %{
              tokens_in: fresh.tokens_in,
              tokens_out: fresh.tokens_out,
              messages: max(fresh.message_count, map_size(socket.assigns.messages_by_seq))
            }
          )
          |> sync_tick(fresh.status)

        _ ->
          cancel_tick(socket)
      end

    {:noreply, socket}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # -- Helpers ---------------------------------------------------------------

  defp load_history(socket, query, page) do
    %{runs: rows} = result = Runs.history(query, page)
    deletable = rows |> Enum.filter(&Runs.deletable?/1) |> Map.new(&{&1.public_id, &1})
    history = result |> Map.delete(:runs) |> Map.merge(%{query: query, deletable: deletable})

    socket
    |> assign(history: history, history_form: to_form(%{"query" => query}), pending_delete: nil)
    |> stream(:history, rows, reset: true)
  end

  defp pending_delete(socket, run) do
    previous = socket.assigns.pending_delete
    socket = assign(socket, :pending_delete, run)

    Enum.reduce([previous, run], socket, fn
      nil, acc -> acc
      row, acc -> stream_insert(acc, :history, row, update_only: true)
    end)
  end

  defp sync_subscription(socket, topic) do
    if connected?(socket) do
      previous = socket.assigns[:subscribed_topic]

      if previous && previous != topic do
        Phoenix.PubSub.unsubscribe(Apiary.PubSub, previous)
      end

      if topic && previous != topic do
        Phoenix.PubSub.subscribe(Apiary.PubSub, topic)
      end

      assign(socket, :subscribed_topic, topic)
    else
      assign(socket, :subscribed_topic, nil)
    end
  end

  defp cancel_tick(socket) do
    if ref = socket.assigns[:tick_ref] do
      Process.cancel_timer(ref)
    end

    assign(socket, :tick_ref, nil)
  end

  defp sync_tick(socket, status) do
    socket = cancel_tick(socket)

    if connected?(socket) and status not in @terminal_statuses do
      ref = Process.send_after(self(), :tick, 1_000)
      assign(socket, :tick_ref, ref)
    else
      socket
    end
  end

  defp show_tape(socket, tape, select \\ nil) do
    rows = SignalPage.ordered(tape)

    message =
      case select do
        :older -> List.first(rows)
        :newer -> List.last(rows)
        nil -> nil
      end

    socket
    |> assign(
      tape: tape,
      inspector: message && {:message, message.seq},
      inspected_message: message
    )
    |> stream(:messages, rows, reset: true)
  end

  defp move_tape(socket, direction, inspect? \\ false) do
    tape = socket.assigns.tape

    cursor =
      case direction do
        :older -> {:older, Enum.min(Map.keys(tape.by_seq))}
        :newer -> {:newer, Enum.max(Map.keys(tape.by_seq))}
        :latest -> :latest
      end

    page = SignalPage.load(socket.assigns.run.id, tape.filter, cursor)
    show_tape(socket, page, if(inspect?, do: direction))
  end

  defp indexed_message(socket, seq) do
    case socket.assigns.inspected_message do
      %{seq: ^seq} = msg -> msg
      _ -> socket.assigns.tape.by_seq[seq] || socket.assigns.messages_by_seq[seq]
    end
  end

  defp set_inspector(socket, {:message, seq} = inspector) do
    # A task link may point outside both the visible page and live telemetry.
    # Pin just the inspected message, never extend the tape with off-page rows.
    case indexed_message(socket, seq) || Board.get_payload(socket.assigns.run.id, seq) do
      nil -> socket
      msg -> update_inspector(socket, inspector, msg)
    end
  end

  defp set_inspector(socket, inspector), do: update_inspector(socket, inspector, nil)

  defp update_inspector(socket, next_inspector, message) do
    prev_inspector = socket.assigns[:inspector]
    socket = assign(socket, inspector: next_inspector, inspected_message: message)

    Enum.reduce([prev_inspector, next_inspector], socket, fn
      {:message, seq}, acc when prev_inspector != next_inspector ->
        case Map.get(acc.assigns.tape.by_seq, seq) do
          nil -> acc
          msg -> stream_insert(acc, :messages, msg, update_only: true)
        end

      _, acc ->
        acc
    end)
  end

  defp trim_index(map) when map_size(map) <= 220, do: map

  defp trim_index(map) do
    evict =
      map
      |> Enum.reject(fn {_seq, msg} -> msg.kind == :summary end)
      |> Enum.min_by(fn {seq, _msg} -> seq end, fn -> nil end)

    case evict do
      {seq, _msg} -> Map.delete(map, seq)
      nil -> map |> Map.keys() |> Enum.min() |> then(&Map.delete(map, &1))
    end
  end

  defp roster_entry(agent) do
    %{
      key: agent.key,
      name: agent.name,
      role: agent.role,
      status: agent.status,
      activity: agent.current_activity,
      color: agent.color,
      model: agent.model,
      tokens_in: agent.tokens_in,
      tokens_out: agent.tokens_out,
      turns_used: agent.turns_used,
      searches_used: agent.searches_used,
      meta: agent.meta
    }
  end

  defp update_roster_activity(socket, payload) do
    roster =
      Enum.map(socket.assigns.roster, fn agent ->
        if agent.key == payload.sender_key do
          Map.put(agent, :activity, "Signal ##{payload.seq}")
        else
          agent
        end
      end)

    assign(socket, :roster, roster)
  end

  defp current_stage(:complete, _synthesizing, _tasks, _roster), do: :complete
  defp current_stage(_status, true, _tasks, _roster), do: :synthesize
  defp current_stage(:planning, _synthesizing, _tasks, _roster), do: :plan

  defp current_stage(_status, _synthesizing, tasks, roster) do
    workers = Enum.reject(tasks, &(&1.assignee_key == "verifier"))

    verifying? =
      Enum.any?(tasks, &(&1.assignee_key == "verifier" and &1.status == :running)) or
        Enum.any?(roster, &(&1.role == :verifier and &1.status in [:thinking, :working])) or
        (Enum.any?(workers, &(&1.status == :awaiting_verify)) and
           Enum.all?(workers, &(&1.status in [:awaiting_verify, :done, :blocked, :failed])))

    if verifying?, do: :verify, else: :research
  end

  defp stage_narrative(:complete, tasks, _roster, run) do
    verified = Enum.count(tasks, &(Verification.outcome(&1) == :verified))

    cond do
      previous_report?(run) ->
        "The update failed. The previous report is still available."

      run.meta["report_source"] == "assembled" ->
        "Synthesis was incomplete. This report collects the worker deliverables."

      verified < length(tasks) ->
        "#{verified} of #{length(tasks)} tasks verified. Review the exceptions below."

      true ->
        "All #{verified} worker tasks passed verification."
    end
  end

  defp stage_narrative(:synthesize, _tasks, _roster, _run),
    do: "Orion is preparing the report from the recorded findings."

  defp stage_narrative(:plan, _tasks, _roster, _run),
    do: "Orion is decomposing the job into specialized tasks."

  defp stage_narrative(_stage, tasks, roster, %{status: status})
       when status in [:failed, :stopped, :capped] do
    done = Enum.count(tasks, &(&1.status == :done))

    case status do
      :stopped -> "Run stopped by user (#{done}/#{length(tasks)} tasks resolved)."
      :capped -> "Run reached safety cap (#{done}/#{length(tasks)} tasks resolved)."
      _ -> "Run halted after failing to converge (#{length(roster)} agents)."
    end
  end

  defp stage_narrative(:verify, tasks, _roster, _run) do
    awaiting = Enum.count(tasks, &(&1.status == :awaiting_verify))
    "Verification gate active — auditing #{awaiting} task deliverable(s)."
  end

  defp stage_narrative(:research, tasks, roster, _run) do
    active =
      roster
      |> Enum.filter(&(&1.status in [:thinking, :working]))
      |> Enum.map(& &1.name)

    resolved = Enum.count(tasks, &(&1.status == :done))

    case active do
      [] ->
        "#{resolved}/#{length(tasks)} tasks complete; scheduling next wave."

      names ->
        "Active now: #{Enum.join(names, ", ")} · #{resolved}/#{length(tasks)} tasks resolved."
    end
  end

  defp signal_counts(messages_by_seq) do
    Enum.reduce(
      Map.values(messages_by_seq),
      %{deliverables: 0, searches: 0, exchange: 0, verdicts: 0},
      fn m, acc ->
        cond do
          m.kind in [:proposal, :answer, :summary] -> %{acc | deliverables: acc.deliverables + 1}
          m.kind == :search -> %{acc | searches: acc.searches + 1}
          m.kind in [:question, :critique] -> %{acc | exchange: acc.exchange + 1}
          m.kind == :verify -> %{acc | verdicts: acc.verdicts + 1}
          true -> acc
        end
      end
    )
  end

  defp total_searches(agents, messages_by_seq) do
    from_agents = Enum.reduce(agents, 0, &(&2 + (&1.searches_used || 0)))
    from_msgs = Enum.count(Map.values(messages_by_seq), &(&1.kind == :search))
    max(from_agents, from_msgs)
  end

  defp latest_summary_message(messages_by_seq) do
    messages_by_seq
    |> Map.values()
    |> Enum.sort_by(& &1.seq, :desc)
    |> Enum.find(fn m ->
      m.kind == :summary and m.sender_key == "orchestra" and
        not String.starts_with?(to_string(m.body), "Run complete. Tasks:")
    end)
  end

  defp ensure_board_ready(run) do
    cond do
      Board.alive?(run.public_id) -> {:ok, run}
      run.status == :complete -> Runs.resume_run(run)
      true -> {:error, :no_board}
    end
  end

  defp load_report_body(nil, _name, messages_by_seq) do
    case latest_summary_message(messages_by_seq) do
      nil -> "_No final report generated yet._"
      msg -> msg.body
    end
  end

  defp load_report_body(run, name, messages_by_seq) do
    case Artifacts.read(run, name) do
      {:ok, content} when content != "" ->
        content

      _ ->
        case latest_summary_message(messages_by_seq) do
          nil -> Artifacts.draft_report(run) || "_No final report generated yet._"
          msg -> msg.body
        end
    end
  end

  defp format_changeset_errors(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field} #{Enum.join(errs, ", ")}" end)
  end

  defp format_error(:empty_prompt), do: "give the swarm a prompt."
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(other), do: inspect(other)

  defp format_board_error(:body_too_long),
    do: "Message is too long (maximum is 64,000 characters)."

  defp format_board_error(:empty_body), do: "Message cannot be empty."

  defp format_board_error({:disallowed_kind, kind, _role}),
    do: "Message kind #{kind} is not allowed here."

  defp format_board_error(_), do: "Could not deliver message to the board."

  defp latest_finding_message(messages_by_seq) do
    messages_by_seq
    |> Map.values()
    |> Enum.sort_by(& &1.seq, :desc)
    |> Enum.find(&(&1.kind in [:answer, :proposal, :verify]))
  end

  defp filter_atom("deliverables"), do: :deliverables
  defp filter_atom("searches"), do: :searches
  defp filter_atom("reviews"), do: :reviews
  defp filter_atom(_), do: :all

  defp status_pill(:planning, _), do: {"Planning", "bg-accent/15 text-accent-text"}
  defp status_pill(:running, true), do: {"Synthesizing", "bg-accent/15 text-accent-text"}
  defp status_pill(:running, false), do: {"Running", "bg-working/15 text-working"}
  defp status_pill(:complete, _), do: {"Complete", "bg-done/15 text-done"}
  defp status_pill(:capped, _), do: {"Capped", "bg-waiting/15 text-waiting"}
  defp status_pill(:failed, _), do: {"Failed", "bg-failed/15 text-failed"}
  defp status_pill(:stopped, _), do: {"Stopped", "bg-white/[.06] text-ink-3"}
  defp status_pill(_, _), do: {"Idle", "bg-white/[.05] text-ink-3"}

  defp status_dot_class(:planning), do: "bg-accent status-dot--thinking"
  defp status_dot_class(:running), do: "bg-working status-dot--working"
  defp status_dot_class(:complete), do: "bg-done"
  defp status_dot_class(:capped), do: "bg-waiting"
  defp status_dot_class(:failed), do: "bg-failed"
  defp status_dot_class(_), do: "bg-ink-4"

  defp elapsed(run, now) do
    seconds = Runs.Run.active_seconds(run, now)

    cond do
      seconds < 60 -> "#{seconds}s"
      seconds < 3600 -> "#{div(seconds, 60)}m"
      true -> "#{div(seconds, 3600)}h#{div(rem(seconds, 3600), 60)}m"
    end
  end

  defp total_tokens(stats), do: stats.tokens_in + stats.tokens_out

  defp budget_badge(used) do
    case Budget.get(:max_tokens_per_run) do
      :infinity -> "#{format_tokens(used)} tok"
      cap -> "#{format_tokens(used)} / #{format_tokens(cap)}"
    end
  end

  # -- Render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div
        id="swarm-root"
        phx-hook="KeyNav"
        data-motion={if(@motion_paused, do: "paused", else: "active")}
        class="min-h-dvh bg-bg text-ink lg:h-dvh lg:overflow-hidden"
      >
        <%= if @phase == :landing do %>
          {landing(assigns)}
        <% else %>
          {run_view(assigns)}
        <% end %>

        <%!-- Keyboard shortcuts modal --%>
        <div
          id="shortcuts"
          class={[
            "fixed inset-0 z-50 items-center justify-center bg-black/65 p-6 backdrop-blur-xs",
            if(@show_shortcuts, do: "flex", else: "hidden")
          ]}
        >
          <div
            class="w-full max-w-md rounded-2xl border border-line-strong bg-surface-2 p-5 shadow-3"
            role="dialog"
            aria-modal="true"
            aria-labelledby="shortcuts-title"
            phx-click-away="close_shortcuts"
          >
            <div class="flex items-center justify-between">
              <h2 id="shortcuts-title" class="text-sm font-semibold text-ink">Keyboard Shortcuts</h2>
              <button
                type="button"
                class="rounded p-1 text-ink-3 hover:bg-white/5 hover:text-ink"
                phx-click="close_shortcuts"
                aria-label="Close shortcuts"
              >
                <.icon name="hero-x-mark" class="size-4" />
              </button>
            </div>
            <dl class="mt-4 grid grid-cols-[72px_1fr] gap-y-2.5 text-[12.5px]">
              <dt class="font-mono text-ink-3">j / k</dt>
              <dd class="text-ink-2">Inspect next / previous signal</dd>
              <dt class="font-mono text-ink-3">m</dt>
              <dd class="text-ink-2">Pause or resume constellation motion</dd>
              <dt class="font-mono text-ink-3">/</dt>
              <dd class="text-ink-2">Focus guidance composer</dd>
              <dt class="font-mono text-ink-3">⌘↵</dt>
              <dd class="text-ink-2">Start swarm run or send guidance</dd>
              <dt class="font-mono text-ink-3">?</dt>
              <dd class="text-ink-2">Toggle this sheet</dd>
            </dl>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # -- Landing View ----------------------------------------------------------

  defp landing(assigns) do
    assigns =
      assign(assigns, configured?: Apiary.LLM.configured?(), search?: Apiary.Search.enabled?())

    ~H"""
    <div class="observatory-grid flex min-h-dvh flex-col lg:h-dvh lg:overflow-y-auto">
      <header class="flex h-12 shrink-0 items-center justify-between gap-2 border-b border-line/60 px-4 sm:px-5">
        <div class="flex items-center gap-2 text-[13px] font-medium tracking-tight text-ink-2">
          <span class="text-accent-text">◈</span>
          apiary
          <span class="rounded border border-line px-1.5 py-px font-mono text-xs text-ink-4">
            Observatory
          </span>
        </div>
        <div class="flex items-center gap-3 text-xs text-ink-4">
          <span class="hidden sm:inline">4-stage multi-agent telemetry &amp; synthesis</span>
          <span class="inline-flex items-center gap-1.5 rounded-full border border-line bg-surface-2 px-2.5 py-0.5 font-mono text-ink-3">
            <span class={["size-1.5 rounded-full", if(@demo, do: "bg-accent", else: "bg-ink-4")]} />
            <%= if @demo do %>
              Scripted · Offline
            <% else %>
              <span class="hidden sm:inline">{Apiary.LLM.provider_label()} ·</span>
              {if @configured?, do: Apiary.LLM.default_model(), else: "Setup needed"}
            <% end %>
          </span>
        </div>
      </header>

      <main class="flex flex-1 items-start justify-center px-4 pb-12 sm:px-6">
        <div class="mt-8 w-full min-w-0 max-w-[740px] sm:mt-[10vh]">
          <div class="text-center">
            <h1 class="text-balance text-[38px] font-medium leading-[42px] tracking-[-0.03em] text-ink sm:text-[50px] sm:leading-[54px]">
              Give the swarm a job.
            </h1>
            <p class="mx-auto mt-4 max-w-[54ch] text-balance text-[14.5px] leading-6 text-ink-2">
              Watch how agents coordinate, search, verify, and converge to a final report without drowning in raw token logs.
            </p>

            <div class="mx-auto mt-5 flex w-fit max-w-full flex-wrap items-center justify-center gap-1.5 rounded-2xl border border-line bg-surface-1/90 px-3 py-1.5 text-xs text-ink-3">
              <span class="font-medium text-accent-text">Stage 1 Plan</span>
              <span class="text-ink-4">→</span>
              <span class="font-medium text-working">Stage 2 Research</span>
              <span class="text-ink-4">→</span>
              <span class="font-medium text-waiting">Stage 3 Verify</span>
              <span class="text-ink-4">→</span>
              <span class="font-medium text-done">Stage 4 Synthesize</span>
            </div>
          </div>

          <.form for={@start_form} id="start-run-form" phx-submit="start" class="mt-7">
            <div class="rounded-2xl border border-line bg-surface-2 shadow-2 transition-[border-color,box-shadow] duration-150 focus-within:border-line-strong focus-within:shadow-[0_0_0_3px_rgba(91,88,232,.16),0_12px_32px_-12px_rgba(0,0,0,.7)]">
              <div
                :if={@demo}
                id="demo-scenario"
                class="space-y-1 px-4 py-3 text-sm leading-6 text-ink"
              >
                <p class="text-xs font-medium text-accent-text">Scripted demo · No provider calls</p>
                <p>{Scripted.example_prompt()}</p>
                <p class="text-xs text-ink-3">
                  Watch the verifier challenge a claim and the team revise the memo. Turn off demo mode to use your own prompt.
                </p>
              </div>
              <.input
                field={@start_form[:prompt]}
                type="textarea"
                id="prompt-input"
                aria-label="Describe the job"
                rows="3"
                maxlength="20000"
                phx-hook="AutoGrow"
                wrapper_class={if @demo, do: "hidden", else: "w-full"}
                class="block w-full resize-none bg-transparent px-4 pt-4 pb-2 text-[15px] leading-6 text-ink placeholder:text-ink-4 focus:outline-none"
                placeholder="Describe the job. Say what done looks like."
              />

              <div class="flex h-11 items-center gap-2 border-t border-line px-3">
                <span class="hidden h-7 items-center gap-1.5 rounded-md bg-white/[.04] px-2 text-xs text-ink-3 sm:inline-flex">
                  <span class="flex -space-x-1">
                    <span class="size-3 rounded-full bg-[#3B4C7A] ring-1 ring-surface-2"></span>
                    <span class="size-3 rounded-full bg-[#5A3B7A] ring-1 ring-surface-2"></span>
                    <span class="size-3 rounded-full bg-[#2F6B5E] ring-1 ring-surface-2"></span>
                  </span>
                  {if @demo, do: "Fixed scenario", else: "Live swarm"}
                </span>

                <input type="hidden" name="demo" value={to_string(@demo)} />
                <button
                  id="toggle-demo-btn"
                  type="button"
                  phx-click="toggle_demo"
                  aria-pressed={to_string(@demo)}
                  class={[
                    "inline-flex h-7 items-center gap-1.5 rounded-md px-2 text-xs transition-colors",
                    if(@demo,
                      do: "bg-accent/20 text-accent-text",
                      else: "text-ink-3 hover:bg-white/5 hover:text-ink"
                    )
                  ]}
                >
                  <span class={["size-1.5 rounded-full", if(@demo, do: "bg-accent", else: "bg-ink-4")]}></span>
                  Scripted demo
                </button>

                <button
                  id="start-swarm-btn"
                  type="submit"
                  disabled={!@demo and !@configured?}
                  phx-disable-with="Launching…"
                  class="ml-auto inline-flex h-7 items-center gap-1.5 rounded-full bg-accent px-3 text-xs font-medium text-white transition-colors hover:bg-accent-hover active:scale-[.98] disabled:cursor-not-allowed disabled:opacity-50"
                  aria-label="Start the swarm"
                >
                  {if @demo, do: "Play demo", else: "Launch"}
                  <.icon name="hero-arrow-right" class="size-3.5" />
                </button>
              </div>
            </div>

            <p
              :if={@error}
              class="mt-3 rounded-lg border border-failed/30 bg-failed/[.06] px-3 py-2 text-xs text-failed"
            >
              {@error}
            </p>

            <div
              :if={!@demo}
              id="provider-readiness"
              class="mt-3 flex flex-wrap justify-center gap-x-3 gap-y-1 text-center text-xs text-ink-3"
            >
              <span :if={!@configured?} id="provider-needed" class="text-waiting">Configure a live provider or choose Scripted demo to run offline.</span>
              <span :if={@configured?}>Provider configured · {if @search?,
                do: "Web search on",
                else: "Web search off"}</span>
              <span class="hidden text-ink-4 sm:inline">⌘↵ to launch</span>
            </div>
          </.form>

          <div :if={!@demo} class="mt-7 grid grid-cols-1 gap-2 sm:grid-cols-3">
            <button
              :for={{label, text} <- starters()}
              type="button"
              phx-click="starter"
              phx-value-text={text}
              class="w-full min-w-0 rounded-xl border border-line bg-surface-1/80 px-3.5 py-2.5 text-left text-xs text-ink-3 transition-colors hover:border-line-strong hover:bg-surface-2 hover:text-ink"
            >
              <span class="block font-medium text-ink-2">{label}</span>
              <span class="mt-0.5 block truncate text-xs text-ink-4">{text}</span>
            </button>
          </div>

          <div :if={@history.total > 0 or @history.query != ""} class="mt-9">
            <div class="flex items-center justify-between px-1">
              <p class="text-xs font-semibold uppercase tracking-[.08em] text-ink-4">
                Recent Runs
              </p>
              <p class="font-mono text-xs text-ink-4">{@history.total} tracked</p>
            </div>
            <.form
              for={@history_form}
              id="history-search"
              phx-change="history_search"
              phx-submit="history_search"
              class="relative mt-2"
            >
              <.icon name="hero-magnifying-glass" class="absolute top-2.5 left-3 size-4 text-ink-4" />
              <.input
                field={@history_form[:query]}
                id="history-query"
                type="search"
                maxlength="200"
                aria-label="Search runs"
                placeholder="Search by title, prompt or run ID"
                phx-debounce="250"
                wrapper_class="w-full"
                class="h-9 w-full rounded-xl border border-line bg-surface-1/80 pr-3 pl-9 text-[13px] text-ink placeholder:text-ink-4 focus:border-line-strong focus:outline-none"
              />
            </.form>
            <p
              :if={@history.total == 0}
              id="history-empty"
              class="mt-4 text-center text-xs text-ink-3"
            >
              No matching runs.
            </p>
            <div id="run-history" phx-update="stream" class="mt-2 space-y-2">
              <div :for={{id, run} <- @streams.history} id={id}>
                <div class="flex items-center gap-1.5">
                  <div class="min-w-0 flex-1">
                    <.run_history_row run={run} />
                  </div>
                  <button
                    :if={Map.has_key?(@history.deletable, run.public_id)}
                    id={"delete-run-#{run.public_id}"}
                    type="button"
                    phx-click="request_delete"
                    phx-value-id={run.public_id}
                    aria-label={"Delete run #{run.public_id}"}
                    class="grid size-8 shrink-0 place-items-center rounded-lg text-ink-4 transition-colors hover:bg-failed/10 hover:text-failed"
                  >
                    <.icon name="hero-trash" class="size-4" />
                  </button>
                </div>
                <div
                  :if={@pending_delete && @pending_delete.id == run.id}
                  id={"delete-prompt-#{run.public_id}"}
                  role="alert"
                  class="mt-1 flex flex-wrap items-center gap-2 rounded-xl border border-failed/30 bg-failed/[.06] p-2.5 text-xs"
                >
                  <span class="mr-auto text-ink-2">
                    Permanently delete {run.public_id}, its signals and all artifacts?
                  </span>
                  <button
                    id="cancel-delete"
                    type="button"
                    phx-click="cancel_delete"
                    class="rounded-lg px-2 py-1.5 text-ink-3 hover:text-ink"
                  >
                    Cancel
                  </button>
                  <button
                    id="confirm-delete"
                    type="button"
                    phx-click="confirm_delete"
                    phx-value-id={run.public_id}
                    phx-disable-with="Deleting…"
                    class="rounded-lg bg-failed/15 px-2 py-1.5 font-medium text-failed hover:bg-failed/25"
                  >
                    Delete permanently
                  </button>
                </div>
              </div>
            </div>
            <nav
              :if={@history.pages > 1}
              aria-label="Run history pages"
              class="mt-3 flex items-center justify-between text-xs text-ink-3"
            >
              <button
                id="history-prev"
                phx-click="history_page"
                phx-value-direction="prev"
                disabled={@history.page == 1}
                class="rounded-lg border border-line px-3 py-1.5 enabled:hover:text-ink disabled:opacity-40"
              >
                Newer
              </button>
              <span class="font-mono">{@history.page} / {@history.pages}</span>
              <button
                id="history-next"
                phx-click="history_page"
                phx-value-direction="next"
                disabled={@history.page == @history.pages}
                class="rounded-lg border border-line px-3 py-1.5 enabled:hover:text-ink disabled:opacity-40"
              >
                Older
              </button>
            </nav>
          </div>
        </div>
      </main>
    </div>
    """
  end

  defp starters do
    [
      {"Decision memo", Scripted.example_prompt()},
      {"Audit failure modes",
       "Audit the idea of a multi-agent message board for failure modes and propose the three most important safeguards. Done means: a ranked list with evidence."},
      {"Fact-check a claim",
       "Research whether multi-agent LLM systems outperform a single strong agent, and fact-check the claim with current sources. Done means: a verdict with citations."}
    ]
  end

  # -- Run Observatory View --------------------------------------------------

  defp run_view(assigns) do
    stage = current_stage(assigns.run_status, assigns.synthesizing, assigns.tasks, assigns.roster)
    positions = constellation_positions(assigns.roster)
    channels = build_channels(positions, assigns.messages_by_seq, assigns.run_status)
    worker_tasks = Enum.reject(assigns.tasks, &(&1.assignee_key == "verifier"))
    resolved_count = Enum.count(worker_tasks, &(&1.status == :done))
    total_searches = total_searches(assigns.agents, assigns.messages_by_seq)
    counts = signal_counts(assigns.messages_by_seq)
    summary_msg = latest_summary_message(assigns.messages_by_seq)
    finding_msg = latest_finding_message(assigns.messages_by_seq)

    retry =
      if assigns.run_status in [:planning, :running] do
        case Enum.max_by(Map.values(assigns.messages_by_seq), & &1.seq, fn -> nil end) do
          %{kind: :status, body: body} = signal -> if String.contains?(body, "Retry "), do: signal
          _ -> nil
        end
      end

    narrative = stage_narrative(stage, worker_tasks, assigns.roster, assigns.run)
    {pill_label, pill_class} = status_pill(assigns.run_status, assigns.synthesizing)

    composer_active? = assigns.run_status in [:planning, :running, :complete]

    assigns =
      assign(assigns,
        stage: stage,
        estimated?:
          assigns.run.mode == :demo or assigns.run.meta["usage_estimated"] == true or
            Enum.any?(assigns.roster, &(&1.meta["usage_estimated"] == true)),
        previous?: previous_report?(assigns.run),
        positions: positions,
        channels: channels,
        worker_tasks: worker_tasks,
        resolved_count: resolved_count,
        worker_total: length(worker_tasks),
        total_searches: total_searches,
        counts: counts,
        summary_message: summary_msg,
        latest_finding: finding_msg,
        narrative: narrative,
        retry: retry,
        pill_label: pill_label,
        pill_class: pill_class,
        composer_active?: composer_active?
      )

    ~H"""
    <div class="flex min-h-dvh flex-col lg:h-dvh">
      <%!-- Top Telemetry Control Bar --%>
      <header
        id="observatory-header"
        data-stage={@stage}
        class="sticky top-0 z-30 flex h-14 shrink-0 items-center gap-3 border-b border-line bg-surface-1 px-4"
      >
        <.link
          id="back-to-landing"
          navigate={~p"/"}
          class="grid size-8 shrink-0 place-items-center rounded-lg border border-line bg-surface-2 text-ink-3 transition-colors hover:border-line-strong hover:text-ink"
          aria-label="Back to runs"
        >
          <.icon name="hero-arrow-left" class="size-4" />
        </.link>

        <div class="min-w-0 flex-1 lg:max-w-[280px] lg:flex-none">
          <div class="flex items-center gap-2">
            <span class="truncate text-[13.5px] font-semibold text-ink">
              {@run.title || @run.public_id}
            </span>
            <span class={[
              "inline-flex shrink-0 items-center gap-1.5 rounded-full px-2 py-0.5 text-xs font-medium",
              @pill_class
            ]}>
              <span class={["size-1.5 rounded-full", status_dot_class(@run_status)]}></span>
              {@pill_label}
            </span>
          </div>
          <p :if={@run.mode == :demo} id="run-demo-label" class="text-xs text-accent-text">
            Scripted demo<span class="hidden sm:inline"> · Offline</span>
          </p>
          <p :if={@run.mode != :demo} class="hidden truncate font-mono text-xs text-ink-4 sm:block">
            {@run.public_id} · {@run.model}
          </p>
        </div>

        <.stage_stepper stage={@stage} run_status={@run_status} />
        <.stage_chip stage={@stage} run_status={@run_status} />

        <%!-- Compact Datadog-style KPI Pills --%>
        <div class="ml-auto flex items-center gap-2">
          <div class="hidden items-center gap-2 whitespace-nowrap rounded-lg border border-line bg-surface-2 px-2.5 py-1 font-mono text-xs text-ink-3 2xl:flex">
            <span>Tasks {@resolved_count}/{@worker_total}</span>
            <span class="text-line-strong">|</span>
            <span>Searches {@total_searches}</span>
            <span class="text-line-strong">|</span>
            <span>Signals {@stats.messages}</span>
            <span class="text-line-strong">|</span>
            <span id="token-usage">{if @estimated?, do: "Est. "}{budget_badge(total_tokens(@stats))}</span>
            <span class="text-line-strong">|</span>
            <span>{elapsed(@run, @now)}</span>
          </div>

          <span class="hidden whitespace-nowrap rounded-lg border border-line bg-surface-2 px-2 py-1 font-mono text-xs text-ink-3 lg:inline-flex 2xl:hidden">
            Tasks {@resolved_count}/{@worker_total} · {@stats.messages} msgs · {elapsed(@run, @now)}
          </span>

          <button
            id="toggle-motion-btn"
            type="button"
            phx-click="toggle_motion"
            aria-label={if(@motion_paused, do: "Resume animation", else: "Pause animation")}
            aria-pressed={to_string(@motion_paused)}
            title={
              if(@motion_paused,
                do: "Resume constellation motion",
                else: "Pause constellation motion"
              )
            }
            class="hidden h-8 items-center gap-1.5 rounded-lg border border-line bg-surface-2 px-2.5 text-xs text-ink-2 transition-colors hover:border-line-strong hover:text-ink lg:inline-flex"
          >
            <.icon
              name={if(@motion_paused, do: "hero-play", else: "hero-pause")}
              class="size-3.5"
            />
            <span class="hidden sm:inline">
              {if(@motion_paused, do: "Resume", else: "Pause")}
            </span>
          </button>

          <button
            :if={@summary_message || Enum.any?(@artifacts, &(&1.name == "report.md"))}
            id="header-report-btn"
            type="button"
            aria-label={if @previous?, do: "Open previous report", else: "Open report"}
            phx-click="open_report"
            class="inline-flex h-8 items-center gap-1.5 rounded-lg bg-accent px-2.5 text-xs font-medium text-white transition-colors hover:bg-accent-hover"
          >
            <.icon name="hero-document-text" class="size-3.5" />
            <span class="hidden sm:inline">{if @previous?, do: "Previous report", else: "Report"}</span>
          </button>

          <button
            :if={@run_status in [:planning, :running]}
            id="stop-run-btn"
            type="button"
            aria-label="Stop run"
            phx-click="stop"
            class="inline-flex h-8 items-center gap-1 rounded-lg border border-failed/30 bg-failed/10 px-2.5 text-xs font-medium text-failed transition-colors hover:bg-failed/20"
          >
            <.icon name="hero-stop" class="size-3.5" />
            <span class="hidden sm:inline">Stop</span>
          </button>

          <a
            id="jump-activity"
            href="#activity-rail"
            aria-label="Jump to activity"
            class="grid size-8 place-items-center rounded-lg border border-line bg-surface-2 text-ink-3 transition-colors hover:border-line-strong hover:text-ink lg:hidden"
          >
            <.icon name="hero-queue-list" class="size-4" />
          </a>

          <button
            type="button"
            phx-click="shortcuts"
            aria-label="Keyboard shortcuts"
            class="hidden size-8 place-items-center rounded-lg border border-line bg-surface-2 font-mono text-xs text-ink-3 transition-colors hover:border-line-strong hover:text-ink md:grid"
            title="Keyboard shortcuts"
          >
            ?
          </button>
        </div>
      </header>

      <%!-- Observatory Split Grid --%>
      <div class="grid flex-1 grid-cols-1 lg:min-h-0 lg:grid-cols-[minmax(0,1fr)_360px] xl:grid-cols-[minmax(0,1fr)_400px]">
        <%!-- Main Visual Observatory Canvas --%>
        <main class="bg-bg p-3 sm:p-5 lg:min-h-0 lg:overflow-y-auto">
          <div class="mx-auto max-w-[960px] space-y-5">
            <% report_artifact = Enum.find(@artifacts, &(&1.name == "report.md")) %>
            <div
              :if={!@previous? and (@summary_message || report_artifact)}
              id="report-ready-banner"
              class="flex flex-wrap items-center justify-between gap-3 rounded-2xl border border-done/30 bg-done/10 px-4 py-3"
            >
              <span class="inline-flex items-center gap-2 text-sm font-medium text-done">
                <.icon name="hero-check-circle" class="size-5" /> {report_label(@run)} ready
              </span>
              <span class="flex items-center gap-2">
                <button
                  id="banner-read-report-btn"
                  type="button"
                  phx-click="open_report"
                  class="inline-flex h-8 items-center gap-1.5 rounded-lg bg-accent px-3 text-xs font-medium text-white transition-colors hover:bg-accent-hover"
                >
                  <.icon name="hero-document-text" class="size-3.5" /> Read report
                </button>
                <a
                  :if={report_artifact}
                  href={~p"/runs/#{@run.public_id}/artifacts/#{report_artifact.name}"}
                  download={report_artifact.name}
                  class="inline-flex h-8 items-center gap-1.5 rounded-lg border border-line bg-surface-2 px-3 text-xs text-ink-2 transition-colors hover:border-line-strong hover:text-ink"
                >
                  <.icon name="hero-arrow-down-tray" class="size-3.5" /> .md
                </a>
              </span>
            </div>

            <div
              :if={@retry}
              role="status"
              id="run-retry"
              class="flex gap-2 rounded-xl border border-waiting/25 bg-waiting/10 px-4 py-3 text-xs leading-5 text-waiting"
            >
              <.icon name="hero-arrow-path" class="mt-0.5 size-4 shrink-0" />
              <span>@{@retry.sender_key} · {@retry.body}</span>
            </div>
            <.swarm_constellation
              roster={@roster}
              channels={@channels}
              positions={@positions}
              run_status={@run_status}
              motion_paused={@motion_paused}
              inspector={@inspector}
              error={@run.error}
            />

            <.executive_pulse
              run={@run}
              run_status={@run_status}
              stage={@stage}
              goal={@goal}
              tasks={@worker_tasks}
              summary_message={@summary_message}
              latest_finding={@latest_finding}
              artifacts={@artifacts}
              narrative={@narrative}
            />
          </div>
        </main>

        <%!-- Right Rail: Telemetry Breakdown + 1-Line Signal Tape + Guidance --%>
        <aside
          id="activity-rail"
          class="scroll-mt-16 flex flex-col border-t border-line bg-surface-1 lg:min-h-0 lg:border-t-0 lg:border-l"
        >
          <.signal_telemetry_bar counts={@counts} total={map_size(@messages_by_seq)} />

          <%!-- Signal Category Tabs --%>
          <div
            role="tablist"
            aria-label="Signal filters"
            class="flex h-10 shrink-0 items-center gap-1 border-b border-line px-3"
          >
            <button
              :for={
                {label, value, atom} <- [
                  {"All", "all", :all},
                  {"Deliverables", "deliverables", :deliverables},
                  {"Searches", "searches", :searches},
                  {"Reviews", "reviews", :reviews}
                ]
              }
              id={"tab-#{value}"}
              type="button"
              role="tab"
              aria-selected={to_string(@tape.filter == atom)}
              aria-controls="signal-tape"
              phx-click="filter"
              phx-value-filter={value}
              class={[
                "h-8 rounded-md px-2.5 text-xs font-medium transition-colors",
                if(@tape.filter == atom,
                  do: "text-ink",
                  else: "text-ink-3 hover:text-ink-2"
                )
              ]}
            >
              {label}
            </button>
          </div>

          <%!-- Compact 1-Line Signal Tape (Zero Inline Prose) --%>
          <div
            id="signal-tape"
            role="tabpanel"
            aria-labelledby={"tab-#{@tape.filter}"}
            phx-update="stream"
            class="max-h-[70dvh] overflow-y-auto lg:max-h-none lg:min-h-0 lg:flex-1"
          >
            <div
              id="signal-tape-empty"
              class="hidden only:flex h-full items-center justify-center px-6 py-10 text-center text-xs text-ink-4"
            >
              {if @tape.filter == :all,
                do: "No messages yet. Agent messages appear here as they coordinate.",
                else: "No matching signals."}
            </div>
            <div :for={{dom_id, message} <- @streams.messages} id={dom_id}>
              <.signal_blip
                message={message}
                agent={Enum.find(@agents, &(&1.key == message.sender_key))}
                selected={@inspector == {:message, message.seq}}
              />
            </div>
          </div>

          <nav
            :if={@tape.older? or @tape.newer?}
            aria-label="Signal pages"
            class="flex shrink-0 items-center gap-2 border-t border-line px-3 py-1.5 text-xs text-ink-3"
          >
            <button
              :if={@tape.newer?}
              id="signals-latest"
              phx-click="signal_page"
              phx-value-direction="latest"
              class="rounded-md px-2 py-1.5 text-accent-text hover:bg-accent/10"
            >
              Latest
            </button>
            <button
              :if={@tape.newer?}
              id="signals-newer"
              phx-click="signal_page"
              phx-value-direction="newer"
              class="rounded-md px-2 py-1.5 hover:bg-white/5 hover:text-ink"
            >
              Newer
            </button>
            <button
              :if={@tape.older?}
              id="signals-older"
              phx-click="signal_page"
              phx-value-direction="older"
              class="ml-auto rounded-md px-2 py-1.5 hover:bg-white/5 hover:text-ink"
            >
              Load older signals
            </button>
          </nav>

          <%!-- Compact Guidance Input --%>
          <div class="sticky bottom-0 z-20 shrink-0 border-t border-line bg-surface-1 px-3.5 py-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] lg:static">
            <p
              :if={@guidance_error}
              id="guidance-error"
              class="mb-2 rounded-lg border border-failed/30 bg-failed/[.08] px-2.5 py-1.5 text-xs text-failed"
            >
              {@guidance_error}
            </p>
            <p
              :if={!@composer_active? and is_nil(@guidance_error)}
              id="guidance-closed-note"
              class="mb-2 rounded-lg border border-line bg-surface-2 px-2.5 py-1.5 text-xs text-ink-3"
            >
              This run is closed. Start a new run to continue coordinating.
            </p>
            <div
              :if={@run.mode == :demo && @composer_active?}
              id="demo-guidance"
              class="mb-2 text-xs leading-5 text-ink-3"
            >
              Replies follow a fixed script. Use live mode for custom answers.
              <button
                :if={@run_status == :complete}
                type="button"
                id="demo-followup-btn"
                phx-click="demo_followup"
                phx-disable-with="Sending…"
                class="block text-left text-accent-text transition-colors hover:text-ink"
              >
                Try: {Scripted.example_followup()}
              </button>
            </div>
            <.form
              for={@steer_form}
              id="steer-swarm-form"
              phx-submit="send"
              class="flex items-end gap-2"
            >
              <.input
                field={@steer_form[:body]}
                type="textarea"
                id="composer-input"
                aria-label="Guidance for the swarm"
                rows="1"
                maxlength="64000"
                disabled={not @composer_active?}
                phx-hook="AutoGrow"
                wrapper_class="min-w-0 flex-1"
                class="max-h-28 min-h-9 w-full resize-none rounded-xl border border-line bg-surface-2 px-3 py-2 text-[12.5px] leading-5 text-ink placeholder:text-ink-4 focus:border-accent/60 focus:ring-2 focus:ring-accent/25 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50"
                placeholder={
                  cond do
                    not @composer_active? -> "Board closed — start a new run"
                    @run.mode == :demo -> "Post to the demo board…"
                    @run_status == :complete -> "Ask a follow-up or request updates to the report…"
                    true -> "Steer the swarm or @mention an agent…"
                  end
                }
              />
              <button
                id="send-guidance-btn"
                type="submit"
                disabled={not @composer_active?}
                class="grid size-9 shrink-0 place-items-center rounded-full bg-accent text-white transition-colors hover:bg-accent-hover disabled:cursor-not-allowed disabled:opacity-40"
                aria-label="Send guidance"
              >
                <.icon name="hero-arrow-up" class="size-4" />
              </button>
            </.form>
          </div>
        </aside>
      </div>

      <.inspector_modal
        inspector={@inspector}
        messages_by_seq={
          if @inspected_message,
            do: %{@inspected_message.seq => @inspected_message},
            else: @messages_by_seq
        }
        agents={@agents}
        tasks={@tasks}
        artifacts={@artifacts}
        report_body={@inspected_report_body}
        run={@run}
      />
    </div>
    """
  end
end
