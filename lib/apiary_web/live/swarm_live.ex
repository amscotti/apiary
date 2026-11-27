defmodule ApiaryWeb.SwarmLive do
  use ApiaryWeb, :live_view

  import ApiaryWeb.SwarmComponents

  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.Swarm.Budget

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
     |> assign(:filter, :all)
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
     |> assign(:runs, Runs.list_runs(20))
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

        payloads = Board.load_payloads(run.id, 200)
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
            page_title: run.title || "Run #{run.public_id}",
            run: run,
            run_status: run.status,
            synthesizing: synthesizing?,
            board_alive: Board.alive?(run.public_id),
            guidance_error: nil,
            inspected_report_body: nil,
            agents: agents,
            roster: roster,
            tasks: tasks,
            messages_by_seq: Map.new(payloads, &{&1.seq, &1}),
            inspector: nil,
            stats: %{
              tokens_in: run.tokens_in,
              tokens_out: run.tokens_out,
              messages: max(run.message_count, length(payloads))
            },
            goal: get_in(run.meta || %{}, ["goal"]),
            done_looks_like: get_in(run.meta || %{}, ["done_looks_like"]),
            runs: Runs.list_runs(20),
            artifacts: artifacts
          )

        visible =
          payloads
          |> Enum.filter(&matches_filter?(&1, socket.assigns.filter))
          |> Enum.reverse()

        {:noreply, stream(socket, :messages, visible, reset: true)}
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
       runs: Runs.list_runs(20),
       show_shortcuts: false
     )}
  end

  # -- Landing & Shared Events -----------------------------------------------

  @impl true
  def handle_event("start", params, socket) do
    prompt = String.trim(params["prompt"] || "")

    if prompt == "" do
      {:noreply, assign(socket, :error, "Give the swarm something to work on.")}
    else
      mode = if params["demo"] in ["true", "on", "1"], do: :demo, else: :live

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
    {:noreply, assign(socket, :demo, !socket.assigns.demo)}
  end

  def handle_event("stop", _params, socket) do
    Runs.stop_run(socket.assigns.run)
    {:noreply, assign(socket, run_status: :stopped, synthesizing: false, board_alive: false)}
  end

  def handle_event("toggle_motion", _params, socket) do
    {:noreply, assign(socket, :motion_paused, !socket.assigns.motion_paused)}
  end

  # -- Inspector Modal Events ------------------------------------------------

  def handle_event("select_agent", %{"key" => key}, socket) do
    {:noreply, assign(socket, :inspector, {:agent, key})}
  end

  def handle_event("select_channel", %{"from" => from, "to" => to}, socket) do
    {:noreply, assign(socket, :inspector, {:channel, from, to})}
  end

  def handle_event("select_message", %{"seq" => seq}, socket) do
    case Integer.parse(to_string(seq)) do
      {num, ""} ->
        socket = ensure_message_loaded(socket, num)
        {:noreply, assign(socket, :inspector, {:message, num})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("open_report", _params, socket) do
    name =
      case Enum.find(socket.assigns.artifacts, &(&1.name == "report.md")) do
        nil -> "report.md"
        art -> art.name
      end

    body = load_report_body(socket.assigns.run, name, socket.assigns.messages_by_seq)
    {:noreply, assign(socket, inspector: {:report, name}, inspected_report_body: body)}
  end

  def handle_event("close_inspector", _params, socket) do
    {:noreply, assign(socket, :inspector, nil)}
  end

  def handle_event("close_detail", _params, socket) do
    {:noreply, assign(socket, :inspector, nil)}
  end

  def handle_event("navigate_message", %{"direction" => dir}, socket) do
    visible =
      socket.assigns.messages_by_seq
      |> Map.values()
      |> Enum.sort_by(& &1.seq)
      |> Enum.filter(&matches_filter?(&1, socket.assigns.filter))

    current_seq =
      case socket.assigns.inspector do
        {:message, seq} -> seq
        _ -> nil
      end

    next_seq =
      case {dir, current_seq} do
        {"prev", nil} ->
          visible |> List.first() |> then(&if(&1, do: &1.seq, else: nil))

        {"next", nil} ->
          visible |> List.last() |> then(&if(&1, do: &1.seq, else: nil))

        {"prev", current} ->
          visible
          |> Enum.filter(&(&1.seq < current))
          |> List.last()
          |> then(&if(&1, do: &1.seq, else: current))

        {"next", current} ->
          visible
          |> Enum.find(&(&1.seq > current))
          |> then(&if(&1, do: &1.seq, else: current))

        {_, current} ->
          current
      end

    if next_seq do
      {:noreply, assign(socket, :inspector, {:message, next_seq})}
    else
      {:noreply, socket}
    end
  end

  # -- Signal Tape Filter & Guidance Events ----------------------------------

  def handle_event("filter", %{"filter" => filter}, socket) do
    filter_atom = filter_atom(filter)

    visible =
      socket.assigns.messages_by_seq
      |> Map.values()
      |> Enum.filter(&matches_filter?(&1, filter_atom))
      |> Enum.sort_by(& &1.seq, :desc)

    {:noreply,
     socket
     |> assign(:filter, filter_atom)
     |> stream(:messages, visible, reset: true)}
  end

  def handle_event("quote", %{"seq" => seq}, socket) do
    with {num, ""} <- Integer.parse(to_string(seq)),
         message when not is_nil(message) <- Map.get(socket.assigns.messages_by_seq, num) do
      quoted = "> ##{num} #{message.sender_name}: #{String.slice(message.body, 0, 140)}\n\n"

      {:noreply,
       assign(socket,
         draft_text: quoted,
         steer_form: to_form(%{"body" => quoted}),
         inspector: nil
       )}
    else
      _ -> {:noreply, socket}
    end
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
        case Board.append(run.public_id, "you", %{
               kind: :question,
               body: trimmed,
               to: Apiary.Board.Mentions.parse(trimmed)
             }) do
          {:ok, _payload} ->
            {:noreply,
             assign(socket,
               draft_text: "",
               steer_form: to_form(%{"body" => ""}),
               guidance_error: nil,
               board_alive: true
             )}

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
    matches = matches_filter?(payload, socket.assigns.filter)

    socket =
      if matches do
        stream_insert(socket, :messages, payload, at: 0, limit: 200)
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
      if payload[:title] do
        assign(socket, :run, %{run | title: payload[:title]})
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

  defp ensure_message_loaded(socket, seq) do
    if Map.has_key?(socket.assigns.messages_by_seq, seq) do
      socket
    else
      case socket.assigns[:run] do
        %{id: run_id} ->
          case Board.get_payload(run_id, seq) do
            nil -> socket
            payload -> update(socket, :messages_by_seq, &Map.put(&1, seq, payload))
          end

        _ ->
          socket
      end
    end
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

  defp matches_filter?(_message, :all), do: true

  defp matches_filter?(message, :deliverables),
    do: message.kind in [:proposal, :answer, :summary]

  defp matches_filter?(message, :searches), do: message.kind == :search

  defp matches_filter?(message, :reviews) do
    message.kind in [:verify, :critique, :question] or
      (message.kind == :status and
         Regex.match?(
           ~r/\b(fail|failed|cap|capped|stall|stalled|caveat|caveats|blocked|stopped)\b/i,
           to_string(message.body)
         ))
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
    verifying? =
      Enum.any?(tasks, &(&1.status == :awaiting_verify)) or
        Enum.any?(roster, &(&1.role == :verifier and &1.status in [:thinking, :working]))

    if verifying?, do: :verify, else: :research
  end

  defp stage_narrative(:complete, _tasks, _roster, _run),
    do: "Run converged — final synthesized report is ready."

  defp stage_narrative(:synthesize, _tasks, _roster, _run),
    do: "Orion is synthesizing verified findings into the final deliverable."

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
  defp status_pill(:running, false), do: {"Observing", "bg-working/15 text-working"}
  defp status_pill(:complete, _), do: {"Converged", "bg-done/15 text-done"}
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

  defp elapsed(nil, _now), do: "0s"

  defp elapsed(started_at, now) do
    seconds = max(0, DateTime.diff(now, started_at, :second))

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
        class="h-dvh overflow-hidden bg-bg text-ink"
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
            "fixed inset-0 z-50 hidden items-center justify-center bg-black/65 p-6 backdrop-blur-xs",
            @show_shortcuts && "flex"
          ]}
          phx-click="close_shortcuts"
        >
          <div
            class="w-full max-w-md rounded-2xl border border-line-strong bg-surface-2 p-5 shadow-3"
            phx-click-away="close_shortcuts"
          >
            <div class="flex items-center justify-between">
              <h2 class="text-sm font-semibold text-ink">Keyboard Shortcuts</h2>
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
    ~H"""
    <div class="observatory-grid flex h-dvh flex-col overflow-y-auto">
      <header class="flex h-12 shrink-0 items-center justify-between border-b border-line/60 px-5">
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
            <span class="size-1.5 rounded-full bg-done" />
            {Apiary.LLM.default_model()}
          </span>
        </div>
      </header>

      <main class="flex flex-1 items-start justify-center px-6 pb-12">
        <div class="mt-[10vh] w-full max-w-[740px]">
          <div class="text-center">
            <h1 class="text-balance text-[38px] font-[510] leading-[42px] tracking-[-0.03em] text-ink sm:text-[50px] sm:leading-[54px]">
              Give the swarm a job.
            </h1>
            <p class="mx-auto mt-4 max-w-[54ch] text-balance text-[14.5px] leading-6 text-ink-2">
              Watch how agents coordinate, search, verify, and converge to a final report without drowning in raw token logs.
            </p>

            <div class="mt-5 inline-flex flex-wrap items-center justify-center gap-1.5 rounded-full border border-line bg-surface-1/90 px-3 py-1.5 text-xs text-ink-3">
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
              <.input
                field={@start_form[:prompt]}
                type="textarea"
                id="prompt-input"
                rows="3"
                maxlength="20000"
                phx-hook="AutoGrow"
                wrapper_class="w-full"
                class="block w-full resize-none bg-transparent px-4 pt-4 pb-2 text-[15px] leading-6 text-ink placeholder:text-ink-4 focus:outline-none"
                placeholder="Describe the job. Say what done looks like."
              />

              <div class="flex h-11 items-center gap-2 border-t border-line px-3">
                <span class="inline-flex h-7 items-center gap-1.5 rounded-md bg-white/[.04] px-2 text-xs text-ink-3">
                  <span class="flex -space-x-1">
                    <span class="size-3 rounded-full bg-[#3B4C7A] ring-1 ring-surface-2"></span>
                    <span class="size-3 rounded-full bg-[#5A3B7A] ring-1 ring-surface-2"></span>
                    <span class="size-3 rounded-full bg-[#2F6B5E] ring-1 ring-surface-2"></span>
                  </span>
                  2-4 tasks · verified
                </span>

                <input type="hidden" name="demo" value={to_string(@demo)} />
                <button
                  id="toggle-demo-btn"
                  type="button"
                  phx-click="toggle_demo"
                  aria-pressed={@demo}
                  class={[
                    "inline-flex h-7 items-center gap-1.5 rounded-md px-2 text-xs transition-colors",
                    if(@demo,
                      do: "bg-accent/20 text-accent-text",
                      else: "text-ink-3 hover:bg-white/5 hover:text-ink"
                    )
                  ]}
                >
                  <span class={["size-1.5 rounded-full", if(@demo, do: "bg-accent", else: "bg-ink-4")]}></span>
                  Demo swarm
                </button>

                <button
                  id="start-swarm-btn"
                  type="submit"
                  phx-disable-with="Launching…"
                  class="ml-auto inline-flex h-7 items-center gap-1.5 rounded-full bg-accent px-3 text-xs font-medium text-white transition-colors hover:bg-accent-hover active:scale-[.98]"
                  aria-label="Start the swarm"
                >
                  Launch <.icon name="hero-arrow-right" class="size-3.5" />
                </button>
              </div>
            </div>

            <p
              :if={@error}
              class="mt-3 rounded-lg border border-failed/30 bg-failed/[.06] px-3 py-2 text-xs text-failed"
            >
              {@error}
            </p>

            <p class="mt-3 text-center text-xs text-ink-4">⌘↵ to launch · ⇧↵ for a new line</p>
          </.form>

          <div class="mt-7 grid gap-2 sm:grid-cols-3">
            <button
              :for={{label, text} <- starters()}
              type="button"
              phx-click="starter"
              phx-value-text={text}
              class="rounded-xl border border-line bg-surface-1/80 px-3.5 py-2.5 text-left text-[12px] text-ink-3 transition-colors hover:border-line-strong hover:bg-surface-2 hover:text-ink"
            >
              <span class="block font-medium text-ink-2">{label}</span>
              <span class="mt-0.5 block truncate text-xs text-ink-4">{text}</span>
            </button>
          </div>

          <div :if={@runs != []} class="mt-9">
            <div class="flex items-center justify-between px-1">
              <p class="text-xs font-semibold uppercase tracking-[.08em] text-ink-4">
                Recent Runs
              </p>
              <p class="font-mono text-xs text-ink-4">{length(@runs)} tracked</p>
            </div>
            <div class="mt-2 space-y-2">
              <.run_history_row :for={run <- @runs} run={run} />
            </div>
          </div>
        </div>
      </main>
    </div>
    """
  end

  defp starters do
    [
      {"Decision memo",
       "Compare three approaches to durable agent orchestration and write a decision memo with a risks section. Done means: a recommendation, two rejected options, and sources."},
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
    narrative = stage_narrative(stage, worker_tasks, assigns.roster, assigns.run)
    {pill_label, pill_class} = status_pill(assigns.run_status, assigns.synthesizing)

    composer_active? =
      assigns.run_status in [:planning, :running, :complete] and
        (assigns.run_status in [:planning, :running] or assigns.board_alive)

    assigns =
      assign(assigns,
        stage: stage,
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
        pill_label: pill_label,
        pill_class: pill_class,
        composer_active?: composer_active?
      )

    ~H"""
    <div class="flex h-dvh flex-col">
      <%!-- Top Telemetry Control Bar --%>
      <header
        id="observatory-header"
        class="flex h-14 shrink-0 items-center gap-3 border-b border-line bg-surface-1 px-4"
      >
        <.link
          id="back-to-landing"
          navigate={~p"/"}
          class="grid size-8 shrink-0 place-items-center rounded-lg border border-line bg-surface-2 text-ink-3 transition-colors hover:border-line-strong hover:text-ink"
          aria-label="Back to runs"
        >
          <.icon name="hero-arrow-left" class="size-4" />
        </.link>

        <div class="min-w-0 max-w-[260px] sm:max-w-[320px]">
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
          <p class="truncate font-mono text-xs text-ink-4">
            {@run.public_id} · {@run.model}
          </p>
        </div>

        <.stage_stepper stage={@stage} run_status={@run_status} />

        <%!-- Compact Datadog-style KPI Pills --%>
        <div class="ml-auto flex items-center gap-2">
          <div class="hidden items-center gap-2 rounded-lg border border-line bg-surface-2 px-2.5 py-1 font-mono text-xs text-ink-3 xl:flex">
            <span>Tasks {@resolved_count}/{@worker_total}</span>
            <span class="text-line-strong">|</span>
            <span>Searches {@total_searches}</span>
            <span class="text-line-strong">|</span>
            <span>Signals {@stats.messages}</span>
            <span class="text-line-strong">|</span>
            <span>{budget_badge(total_tokens(@stats))}</span>
            <span class="text-line-strong">|</span>
            <span>{elapsed(@run.inserted_at, @run.completed_at || @now)}</span>
          </div>

          <span class="rounded-lg border border-line bg-surface-2 px-2 py-1 font-mono text-xs text-ink-3 xl:hidden">
            {@stats.messages} sig · {elapsed(@run.inserted_at, @run.completed_at || @now)}
          </span>

          <button
            id="toggle-motion-btn"
            type="button"
            phx-click="toggle_motion"
            aria-pressed={@motion_paused}
            title={
              if(@motion_paused,
                do: "Resume constellation motion",
                else: "Pause constellation motion"
              )
            }
            class="inline-flex h-8 items-center gap-1.5 rounded-lg border border-line bg-surface-2 px-2.5 text-xs text-ink-2 transition-colors hover:border-line-strong hover:text-ink"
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
            phx-click="open_report"
            class="inline-flex h-8 items-center gap-1.5 rounded-lg bg-accent px-2.5 text-xs font-medium text-white transition-colors hover:bg-accent-hover"
          >
            <.icon name="hero-document-text" class="size-3.5" />
            <span class="hidden sm:inline">Report</span>
          </button>

          <button
            :if={@run_status in [:planning, :running]}
            id="stop-run-btn"
            type="button"
            phx-click="stop"
            class="inline-flex h-8 items-center gap-1 rounded-lg border border-failed/30 bg-failed/10 px-2.5 text-xs font-medium text-failed transition-colors hover:bg-failed/20"
          >
            <.icon name="hero-stop" class="size-3.5" />
            <span class="hidden sm:inline">Stop</span>
          </button>

          <button
            type="button"
            phx-click="shortcuts"
            class="grid size-8 place-items-center rounded-lg border border-line bg-surface-2 font-mono text-xs text-ink-3 transition-colors hover:border-line-strong hover:text-ink"
            title="Keyboard shortcuts"
          >
            ?
          </button>
        </div>
      </header>

      <%!-- Observatory Split Grid --%>
      <div class="grid min-h-0 flex-1 grid-cols-1 lg:grid-cols-[1fr_360px] xl:grid-cols-[1fr_410px]">
        <%!-- Main Visual Observatory Canvas --%>
        <main class="min-h-0 overflow-y-auto bg-bg p-4 sm:p-5">
          <div class="mx-auto max-w-[960px] space-y-5">
            <.swarm_constellation
              roster={@roster}
              channels={@channels}
              positions={@positions}
              run_status={@run_status}
              motion_paused={@motion_paused}
              inspector={@inspector}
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
        <aside class="flex min-h-0 flex-col border-t border-line bg-surface-1 lg:border-t-0 lg:border-l">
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
              aria-selected={to_string(@filter == atom)}
              aria-controls="signal-tape"
              phx-click="filter"
              phx-value-filter={value}
              class={[
                "h-8 rounded-md px-2.5 text-xs font-medium transition-colors",
                if(@filter == atom,
                  do: "text-ink",
                  else: "text-ink-3 hover:text-ink-2"
                )
              ]}
            >
              {label}
            </button>

            <span class="ml-auto font-mono text-xs text-ink-4">inspect</span>
          </div>

          <%!-- Compact 1-Line Signal Tape (Zero Inline Prose) --%>
          <div
            id="signal-tape"
            role="tabpanel"
            aria-labelledby={"tab-#{@filter}"}
            phx-update="stream"
            class="min-h-0 flex-1 overflow-y-auto"
          >
            <div
              id="signal-tape-empty"
              class="hidden only:flex h-full items-center justify-center px-6 py-10 text-center text-xs text-ink-4"
            >
              No matching signals yet. Agents will appear here as they coordinate.
            </div>
            <div :for={{dom_id, message} <- @streams.messages} id={dom_id}>
              <.signal_blip
                message={message}
                agent={Enum.find(@agents, &(&1.key == message.sender_key))}
                selected={@inspector == {:message, message.seq}}
              />
            </div>
          </div>

          <%!-- Compact Guidance Input --%>
          <div class="shrink-0 border-t border-line bg-surface-1 px-3.5 py-3">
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
                rows="1"
                maxlength="64000"
                disabled={not @composer_active?}
                phx-hook="AutoGrow"
                wrapper_class="min-w-0 flex-1"
                class="max-h-28 min-h-9 w-full resize-none rounded-xl border border-line bg-surface-2 px-3 py-2 text-[12.5px] leading-5 text-ink placeholder:text-ink-4 focus:border-line-strong focus:outline-none disabled:cursor-not-allowed disabled:opacity-50"
                placeholder={
                  if(@composer_active?,
                    do: "Steer the swarm or @mention an agent…",
                    else: "Board closed — start a new run"
                  )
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
        messages_by_seq={@messages_by_seq}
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
