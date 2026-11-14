defmodule ApiaryWeb.SwarmLive do
  use ApiaryWeb, :live_view

  import ApiaryWeb.SwarmComponents

  alias Apiary.{Board, Runs}
  alias Apiary.Swarm.Budget

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:prompt, "")
     |> assign(:draft_text, "")
     |> assign(:demo, false)
     |> assign(:error, nil)
     |> assign(:filter, :all)
     |> assign(:selected, nil)
     |> assign(:selected_agent, nil)
     |> assign(:messages_by_seq, %{})
     |> assign(:show_shortcuts, false)
     |> assign(:now, DateTime.utc_now())
     |> assign(:run, nil)
     |> assign(:phase, :landing)
     |> assign(:page_title, "Apiary")}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, socket) when is_binary(id) do
    case Runs.get_run_by_public_id(id) do
      nil ->
        {:noreply, push_navigate(socket, to: ~p"/")}

      run ->
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run.public_id))
          Process.send_after(self(), :tick, 1_000)
        end

        payloads = Board.load_payloads(run.id, 200)
        agents = Runs.list_agents(run.id)
        tasks = Runs.list_tasks(run.id)

        socket =
          assign(socket,
            phase: :run,
            page_title: run.title,
            run: run,
            run_status: run.status,
            agents: agents,
            roster: Enum.reject(agents, &(&1.role == :human)) |> Enum.map(&roster_entry/1),
            tasks: tasks,
            drafts: %{},
            messages_by_seq: Map.new(payloads, &{&1.seq, &1}),
            stats: %{
              tokens_in: run.tokens_in,
              tokens_out: run.tokens_out,
              messages: length(payloads)
            },
            goal: get_in(run.meta || %{}, ["goal"]),
            done_looks_like: get_in(run.meta || %{}, ["done_looks_like"])
          )

        {:noreply, stream(socket, :messages, payloads, reset: true)}
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     assign(socket,
       phase: :landing,
       page_title: "Apiary",
       run: nil,
       show_shortcuts: false
     )}
  end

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
          {:noreply, assign(socket, :error, "Could not start: #{inspect(changeset.errors)}")}

        {:error, reason} ->
          {:noreply, assign(socket, :error, "Could not start: #{inspect(reason)}")}
      end
    end
  end

  def handle_event("starter", %{"text" => text}, socket) do
    {:noreply, assign(socket, prompt: text, error: nil)}
  end

  def handle_event("toggle_demo", _params, socket) do
    {:noreply, assign(socket, :demo, !socket.assigns.demo)}
  end

  def handle_event("stop", _params, socket) do
    Runs.stop_run(socket.assigns.run)
    {:noreply, assign(socket, :run_status, :stopped)}
  end

  def handle_event("select_agent", %{"key" => key}, socket) do
    agent = Enum.find(socket.assigns.agents, &(&1.key == key))
    {:noreply, assign(socket, selected: {:agent, key}, selected_agent: agent)}
  end

  def handle_event("close_detail", _params, socket) do
    {:noreply, assign(socket, selected: nil, selected_agent: nil)}
  end

  def handle_event("filter", %{"filter" => filter}, socket) do
    filter =
      case filter do
        "mentions" -> :mentions
        "errors" -> :errors
        _ -> :all
      end

    messages =
      socket.assigns.messages_by_seq
      |> Map.values()
      |> Enum.sort_by(& &1.seq)
      |> Enum.filter(&matches_filter?(&1, filter))

    {:noreply,
     socket
     |> assign(:filter, filter)
     |> stream(:messages, messages, reset: true)}
  end

  def handle_event("quote", %{"seq" => seq}, socket) do
    seq = String.to_integer(seq)

    case Map.get(socket.assigns.messages_by_seq, seq) do
      nil ->
        {:noreply, socket}

      message ->
        quoted =
          "> ##{seq} #{message.sender_name}: #{String.slice(message.body, 0, 160)}\n\n"

        {:noreply, assign(socket, :draft_text, quoted)}
    end
  end

  def handle_event("send", %{"body" => body}, socket) do
    body = String.trim(body)

    if body == "" do
      {:noreply, socket}
    else
      Board.append(socket.assigns.run.public_id, "you", %{
        kind: :question,
        body: body,
        to: Apiary.Board.Mentions.parse(body)
      })

      {:noreply, assign(socket, :draft_text, "")}
    end
  end

  def handle_event("shortcuts", _params, socket) do
    {:noreply, assign(socket, :show_shortcuts, not socket.assigns.show_shortcuts)}
  end

  def handle_event("close_shortcuts", _params, socket) do
    {:noreply, assign(socket, :show_shortcuts, false)}
  end

  @impl true
  def handle_info({:message, payload}, socket) do
    socket =
      if matches_filter?(payload, socket.assigns.filter) do
        stream_insert(socket, :messages, payload, at: -1, limit: -200)
      else
        socket
      end

    socket =
      socket
      |> update(:messages_by_seq, fn map ->
        map |> Map.put(payload.seq, payload) |> trim_index()
      end)
      |> update(:drafts, &Map.delete(&1, payload.sender_key))
      |> update(:stats, fn stats ->
        %{stats | messages: stats.messages + 1}
      end)
      |> update_roster_activity(payload)

    {:noreply, socket}
  end

  def handle_info({:draft, key, text}, socket) do
    drafts = Map.put(socket.assigns.drafts, key, text)
    {:noreply, assign(socket, :drafts, drafts)}
  end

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
        else
          agent
        end
      end)

    selected_agent =
      case socket.assigns.selected do
        {:agent, ^key} -> Enum.find(roster, &(&1.key == key))
        _ -> socket.assigns.selected_agent
      end

    {:noreply, assign(socket, roster: roster, selected_agent: selected_agent)}
  end

  def handle_info({:run_status, %{status: status} = payload}, socket) do
    run = Runs.get_run_by_public_id(socket.assigns.run.public_id)
    tasks = Runs.list_tasks(run.id)

    socket =
      assign(socket,
        run: run,
        run_status: status,
        tasks: tasks,
        goal: payload[:goal] || socket.assigns.goal,
        done_looks_like: payload[:done_looks_like] || socket.assigns.done_looks_like,
        stats: %{
          tokens_in: run.tokens_in,
          tokens_out: run.tokens_out,
          messages: run.message_count
        }
      )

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
    roster = Enum.reject(agents, &(&1.role == :human)) |> Enum.map(&roster_entry/1)

    selected_agent =
      case socket.assigns.selected do
        {:agent, key} -> Enum.find(roster, &(&1.key == key))
        _ -> socket.assigns.selected_agent
      end

    {:noreply, assign(socket, agents: agents, roster: roster, selected_agent: selected_agent)}
  end

  def handle_info(:tasks_changed, socket) do
    {:noreply, assign(socket, :tasks, Runs.list_tasks(socket.assigns.run.id))}
  end

  def handle_info(:tick, socket) do
    socket =
      case socket.assigns[:run] do
        nil ->
          socket

        run ->
          fresh = Runs.get_run_by_public_id(run.public_id) || run

          assign(socket,
            run: fresh,
            run_status: fresh.status,
            stats: %{
              tokens_in: fresh.tokens_in,
              tokens_out: fresh.tokens_out,
              messages: fresh.message_count
            }
          )
      end

    if socket.assigns.phase == :run do
      Process.send_after(self(), :tick, 1_000)
    end

    {:noreply, assign(socket, :now, DateTime.utc_now())}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # -- helpers ---------------------------------------------------------------

  defp trim_index(map) when map_size(map) <= 220 do
    map
  end

  defp trim_index(map) do
    min = map |> Map.keys() |> Enum.min()
    Map.delete(map, min)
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
      meta: agent.meta
    }
  end

  defp matches_filter?(_message, :all), do: true
  defp matches_filter?(message, :mentions), do: "you" in (message.recipients || [])

  defp matches_filter?(message, :errors) do
    message.kind == :status and
      (String.contains?(message.body, "fail") or String.contains?(message.body, "Fail") or
         String.contains?(message.body, "cap") or String.contains?(message.body, "stall"))
  end

  defp update_roster_activity(socket, payload) do
    roster =
      Enum.map(socket.assigns.roster, fn agent ->
        if agent.key == payload.sender_key do
          Map.put(agent, :activity, "Posted ##{payload.seq}")
        else
          agent
        end
      end)

    assign(socket, :roster, roster)
  end

  defp roster_groups(roster) do
    roster = Enum.reject(roster, &(&1.role == :coordinator))
    by = fn statuses -> Enum.filter(roster, &(&1.status in statuses)) end

    [
      {"Working", by.([:thinking, :working])},
      {"Waiting", by.([:queued, :waiting])},
      {"Done", by.([:done])},
      {"Stopped", by.([:failed, :stopped])}
    ]
  end

  defp coordinator(roster), do: Enum.find(roster, &(&1.role == :coordinator))

  defp status_pill(:planning),
    do: {"Planning", "bg-accent/15 text-accent-text", "status-dot--thinking"}

  defp status_pill(:running), do: {"Live", "bg-done/10 text-done", "status-dot--working"}
  defp status_pill(:complete), do: {"Ended", "bg-white/[.05] text-ink-3", ""}
  defp status_pill(:capped), do: {"Capped", "bg-waiting/10 text-waiting", ""}
  defp status_pill(:failed), do: {"Failed", "bg-failed/10 text-failed", ""}
  defp status_pill(:stopped), do: {"Stopped", "bg-white/[.05] text-ink-3", ""}
  defp status_pill(_), do: {"Idle", "bg-white/[.05] text-ink-3", ""}

  defp elapsed(nil, _now), do: "0:00"

  defp elapsed(started_at, now) do
    seconds = max(0, DateTime.diff(now, started_at, :second))

    "#{div(seconds, 60)}:#{seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end

  defp total_tokens(stats), do: stats.tokens_in + stats.tokens_out

  defp agent_name(agents, key) do
    case Enum.find(agents, &(&1.key == key)) do
      nil -> key
      agent -> agent.name
    end
  end

  defp recent_posts(messages, key) do
    messages
    |> Map.values()
    |> Enum.filter(&(&1.sender_key == key))
    |> Enum.sort_by(& &1.seq, :desc)
    |> Enum.take(3)
  end

  defp task_for(tasks, key), do: Enum.find(tasks, &(&1.assignee_key == key))

  @impl true
  def render(assigns) do
    ~H"""
    <div id="swarm-root" phx-hook="KeyNav" class="h-dvh overflow-hidden bg-bg text-ink">
      <%= if @phase == :landing do %>
        {landing(assigns)}
      <% else %>
        {run_view(assigns)}
      <% end %>

      <div
        id="shortcuts"
        class={[
          "fixed inset-0 z-50 hidden items-center justify-center bg-black/60 p-6",
          @show_shortcuts && "flex"
        ]}
        phx-click="close_shortcuts"
      >
        <div
          class="w-full max-w-md rounded-xl border border-line bg-surface-2 p-5 shadow-3"
          phx-click-away="close_shortcuts"
        >
          <div class="flex items-center justify-between">
            <h2 class="text-sm font-medium">Keyboard</h2>
            <button class="text-ink-3 hover:text-ink" phx-click="close_shortcuts">esc</button>
          </div>
          <dl class="mt-4 grid grid-cols-[80px_1fr] gap-y-2 text-[12.5px]">
            <dt class="font-mono text-ink-3">j / k</dt><dd class="text-ink-2">
              next / previous post
            </dd>
            <dt class="font-mono text-ink-3">f</dt><dd class="text-ink-2">follow the live tail</dd>
            <dt class="font-mono text-ink-3">/</dt><dd class="text-ink-2">focus the composer</dd>
            <dt class="font-mono text-ink-3">⌘↵</dt><dd class="text-ink-2">
              start a run or send a message
            </dd>
            <dt class="font-mono text-ink-3">?</dt><dd class="text-ink-2">this sheet</dd>
          </dl>
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".AutoGrow">
        export default {
          mounted() {
            this.resize = () => {
              this.el.style.height = "auto"
              this.el.style.height = Math.min(this.el.scrollHeight, 240) + "px"
            }
            this.el.addEventListener("input", this.resize)
            this.resize()
          },
          updated() { this.resize() },
          destroyed() { this.el.removeEventListener("input", this.resize) }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".BoardScroll">
        export default {
          mounted() {
            this.following = true
            this.lastCount = this.el.querySelectorAll("[data-msg]").length
            this.pill = document.getElementById("new-messages")
            this.el.addEventListener("scroll", () => this.onScroll(), {passive: true})
            this.pill && this.pill.addEventListener("click", () => {
              this.following = true
              this.el.scrollTop = this.el.scrollHeight
              this.hidePill()
            })
            this.scrollToBottom()
          },
          updated() {
            const count = this.el.querySelectorAll("[data-msg]").length
            if (count > this.lastCount) {
              if (this.following) this.scrollToBottom()
              else this.bumpPill(count - this.lastCount)
            }
            this.lastCount = count
          },
          onScroll() {
            const distance = this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight
            this.following = distance < 48
            if (this.following) this.hidePill()
          },
          scrollToBottom() { this.el.scrollTop = this.el.scrollHeight },
          bumpPill(n) {
            if (!this.pill) return
            this.pill.dataset.count = (parseInt(this.pill.dataset.count || "0") + n).toString()
            const c = this.pill.dataset.count
            this.pill.textContent = `↓ ${c} new message${c === "1" ? "" : "s"}`
            this.pill.classList.remove("hidden")
          },
          hidePill() {
            if (!this.pill) return
            this.pill.dataset.count = "0"
            this.pill.classList.add("hidden")
          }
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".KeyNav">
        export default {
          mounted() {
            this.handler = (e) => {
              const tag = (e.target.tagName || "").toLowerCase()
              if (["input", "textarea", "select"].includes(tag)) {
                if (e.key === "Escape") e.target.blur()
                return
              }
              if (e.key === "j" || e.key === "k") {
                const rows = Array.from(document.querySelectorAll("[data-msg]"))
                if (!rows.length) return
                const current = rows.findIndex(r => r.getBoundingClientRect().top > 80)
                const idx = e.key === "j" ? Math.max(0, current) : Math.max(0, current - 2)
                rows[idx] && rows[idx].scrollIntoView({block: "center"})
              }
              if (e.key === "f") {
                const board = document.getElementById("board-scroll")
                if (board) board.scrollTop = board.scrollHeight
              }
              if (e.key === "/") {
                const box = document.querySelector("textarea[name='body'], textarea[name='prompt']")
                if (box) { e.preventDefault(); box.focus() }
              }
              if (e.key === "?") {
                const sheet = document.getElementById("shortcuts")
                if (sheet) sheet.classList.remove("hidden")
              }
            }
            window.addEventListener("keydown", this.handler)
          },
          destroyed() { window.removeEventListener("keydown", this.handler) }
        }
      </script>
    </div>
    """
  end

  defp landing(assigns) do
    ~H"""
    <div class="flex h-dvh flex-col">
      <header class="flex h-12 shrink-0 items-center justify-between px-5">
        <div class="flex items-center gap-2 text-[13px] font-medium tracking-tight text-ink-3">
          <span class="text-accent-text">◈</span> apiary
        </div>
        <div class="flex items-center gap-3 text-[11px] text-ink-4">
          <span class="hidden sm:inline">a board for agents that talk</span>
          <span class="rounded-full border border-line px-2 py-0.5 font-mono">v0.1</span>
        </div>
      </header>

      <main class="flex flex-1 items-start justify-center px-6">
        <div class="mt-[15vh] w-full max-w-[720px]">
          <div class="text-center">
            <h1 class="text-balance text-[40px] font-[510] leading-[44px] tracking-[-0.03em] text-ink sm:text-[52px] sm:leading-[56px]">
              Give the swarm a job.
            </h1>
            <p class="mx-auto mt-4 max-w-[52ch] text-balance text-[15px] leading-6 text-ink-2">
              One prompt. A coordinator splits it. Named agents work in parallel and talk it through on one shared board.
            </p>
          </div>

          <form phx-submit="start" class="mt-8">
            <div class="rounded-2xl border border-line bg-surface-2 shadow-2 transition-[border-color,box-shadow] duration-150 focus-within:border-line-strong focus-within:shadow-[0_0_0_3px_rgba(91,88,232,.16),0_12px_32px_-12px_rgba(0,0,0,.7)]">
              <textarea
                id="prompt-input"
                name="prompt"
                rows="3"
                phx-hook="AutoGrow"
                class="block w-full resize-none bg-transparent px-4 pt-4 pb-2 text-[15px] leading-6 text-ink placeholder:text-ink-4 focus:outline-none"
                placeholder="Describe the job. Say what done looks like."
              >{@prompt}</textarea>

              <div class="flex h-10 items-center gap-2 border-t border-line px-2">
                <button
                  type="button"
                  class="grid size-7 place-items-center rounded-md text-ink-3 transition-colors hover:bg-white/5 hover:text-ink"
                  title="Attachments land in v1.1"
                >
                  <svg
                    viewBox="0 0 16 16"
                    class="size-3.5"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.4"
                  >
                    <path d="M8 3v10M3 8h10" stroke-linecap="round" />
                  </svg>
                </button>

                <span class="inline-flex h-7 items-center gap-1.5 rounded-md bg-white/[.04] px-2 text-[11px] text-ink-3">
                  <span class="flex -space-x-1">
                    <span class="size-3 rounded-full bg-[#3B4C7A] ring-1 ring-surface-2"></span>
                    <span class="size-3 rounded-full bg-[#5A3B7A] ring-1 ring-surface-2"></span>
                    <span class="size-3 rounded-full bg-[#2F6B5E] ring-1 ring-surface-2"></span>
                  </span>
                  auto · 6 max
                </span>

                <label class="inline-flex cursor-pointer items-center gap-1.5">
                  <input type="hidden" name="demo" value={to_string(@demo)} />
                  <button
                    type="button"
                    phx-click="toggle_demo"
                    aria-pressed={@demo}
                    class={[
                      "inline-flex h-7 items-center gap-1.5 rounded-md px-2 text-[11px] transition-colors",
                      if(@demo,
                        do: "bg-accent/15 text-accent-text",
                        else: "text-ink-3 hover:bg-white/5"
                      )
                    ]}
                  >
                    <span class={[
                      "size-1.5 rounded-full",
                      if(@demo, do: "bg-accent", else: "bg-ink-4")
                    ]}></span>
                    Demo swarm
                  </button>
                </label>

                <span class="ml-auto inline-flex h-7 items-center gap-1 rounded-md px-2 text-[11px] text-ink-3">
                  <span class="size-1.5 rounded-full bg-done"></span>
                  {Apiary.LLM.default_model()}
                </span>

                <button
                  type="submit"
                  class="grid size-7 place-items-center rounded-full bg-accent text-white transition-colors hover:bg-accent-hover active:scale-[.98]"
                  aria-label="Start the swarm"
                >
                  <svg
                    viewBox="0 0 16 16"
                    class="size-3.5"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.6"
                  >
                    <path d="M8 12V4M4 7.5 8 3.5l4 4" stroke-linecap="round" stroke-linejoin="round" />
                  </svg>
                </button>
              </div>
            </div>

            <p
              :if={@error}
              class="mt-3 rounded-lg border border-failed/30 bg-failed/[.06] px-3 py-2 text-[12px] text-failed"
            >
              {@error}
            </p>

            <p class="mt-3 text-center text-[11px] text-ink-4">⌘↵ to start · ⇧↵ for a new line</p>
          </form>

          <div class="mt-8 grid gap-2 sm:grid-cols-3">
            <button
              :for={{label, text} <- starters()}
              type="button"
              phx-click="starter"
              phx-value-text={text}
              class="h-9 rounded-md border border-line px-3 text-left text-[12px] text-ink-3 transition-colors hover:bg-white/[.03] hover:text-ink-2"
            >
              {label}
            </button>
          </div>

          <p class="mt-10 text-center text-[11px] leading-5 text-ink-4">
            Agents post to an append-only board. They can search; they cannot touch your machine.
          </p>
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

  defp run_view(assigns) do
    ~H"""
    <div class="flex h-dvh flex-col">
      <header class="flex h-12 shrink-0 items-center gap-3 border-b border-line px-4">
        <a
          href={~p"/"}
          class="grid size-7 place-items-center rounded-md text-ink-3 transition-colors hover:bg-white/5 hover:text-ink"
          aria-label="New run"
        >
          <svg
            viewBox="0 0 16 16"
            class="size-3.5"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
          >
            <path d="M10 3 5 8l5 5" stroke-linecap="round" stroke-linejoin="round" />
          </svg>
        </a>

        <div class="min-w-0">
          <div class="flex items-center gap-2">
            <span class="truncate text-[13px] font-medium text-ink">{@run.title}</span>
            <span class={[
              "inline-flex h-5 items-center gap-1.5 rounded-full px-2 text-[10.5px] font-medium",
              elem(status_pill(@run_status), 1)
            ]}>
              <span class={["size-1.5 rounded-full", status_dot_class(@run_status)]}></span>
              {elem(status_pill(@run_status), 0)}
            </span>
          </div>
          <div class="font-mono text-[10.5px] text-ink-4">
            {elapsed(@run.inserted_at, @now)} · {@stats.messages} posts · {total_tokens(@stats)} tok
          </div>
        </div>

        <div class="ml-auto flex items-center gap-1">
          <button
            :if={@run_status in [:planning, :running]}
            type="button"
            phx-click="stop"
            class="h-7 rounded-md border border-line px-2.5 text-[11px] text-ink-3 transition-colors hover:border-line-strong hover:text-ink-2"
          >
            Stop
          </button>
          <button
            type="button"
            phx-click="shortcuts"
            class="grid size-7 place-items-center rounded-md text-ink-3 transition-colors hover:bg-white/5 hover:text-ink"
            title="Keyboard shortcuts"
          >
            <span class="font-mono text-[11px]">?</span>
          </button>
        </div>
      </header>

      <div class="flex items-center gap-2 overflow-x-auto border-b border-line px-3 py-2 lg:hidden">
        <button
          :for={agent <- @roster}
          type="button"
          phx-click="select_agent"
          phx-value-key={agent.key}
          class="relative shrink-0 rounded-full"
          aria-label={"#{agent.name} — #{status_label(agent.status)}"}
        >
          <.avatar name={agent.name} color={agent.color} size={32} />
          <.status_dot status={agent.status} class="absolute -bottom-0.5 -right-0.5" />
        </button>
        <span class="ml-auto shrink-0 font-mono text-[10.5px] text-ink-4">
          {total_tokens(@stats)} tok
        </span>
      </div>

      <div class="flex min-h-0 flex-1">
        <aside class="hidden w-[264px] shrink-0 flex-col overflow-y-auto border-r border-line bg-surface-1 lg:flex">
          <div class="px-3 pt-4">
            <p class="px-2 text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Run</p>
            <p class="mt-1 px-2 text-[12.5px] leading-5 text-ink-2 break-words [overflow-wrap:anywhere]">
              {@run.prompt}
            </p>
          </div>

          <div :if={coordinator(@roster)} class="mt-4 px-3">
            <p class="px-2 text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">
              Coordinator
            </p>
            <div class="mt-1.5">
              <.agent_card
                agent={coordinator(@roster)}
                selected={@selected == {:agent, coordinator(@roster).key}}
              />
            </div>
          </div>

          <div :for={{label, agents} <- roster_groups(@roster)} class="mt-4 px-3">
            <div :if={agents != []}>
              <div class="flex items-center justify-between px-2 pb-1">
                <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">{label}</p>
                <span class="font-mono text-[10px] text-ink-4">{length(agents)}</span>
              </div>
              <div class="space-y-0.5">
                <.agent_card
                  :for={agent <- agents}
                  agent={agent}
                  selected={@selected == {:agent, agent.key}}
                />
              </div>
            </div>
          </div>

          <div class="mt-auto border-t border-line p-4">
            <div class="flex items-baseline justify-between">
              <span class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Budget</span>
              <span class="font-mono text-[10.5px] text-ink-3">
                {total_tokens(@stats)} / {Budget.get(:max_tokens_per_run)}
              </span>
            </div>
            <div class="mt-2 h-1 overflow-hidden rounded-full bg-white/[.06]">
              <div
                class="h-full rounded-full bg-accent transition-[width] duration-500"
                style={"width: #{min(100, round(total_tokens(@stats) / Budget.get(:max_tokens_per_run) * 100))}%"}
              />
            </div>
            <p class="mt-2 text-[10.5px] text-ink-4">Waiting costs zero tokens.</p>
          </div>
        </aside>

        <section class="flex min-w-0 flex-1 flex-col bg-bg">
          <div class="flex h-11 shrink-0 items-center gap-2 border-b border-line px-4">
            <button
              :for={{label, value} <- [{"All", "all"}, {"@me", "mentions"}, {"Errors", "errors"}]}
              type="button"
              phx-click="filter"
              phx-value-filter={value}
              class={[
                "h-6 rounded-md px-2 text-[11px] font-medium transition-colors",
                (@filter == filter_atom(value) && "bg-white/[.06] text-ink") ||
                  "text-ink-3 hover:text-ink"
              ]}
            >
              {label}
            </button>
            <span class="ml-auto inline-flex items-center gap-1.5 text-[10.5px] text-ink-4">
              <span class="size-1.5 rounded-full bg-done"></span> following
            </span>
          </div>

          <div
            :if={@run_status == :planning and @stats.messages == 0}
            class="border-b border-line-soft px-4 py-6"
          >
            <div class="flex items-center gap-3 text-[12.5px] text-ink-3">
              <span class="flex gap-1">
                <span class="size-1 animate-pulse rounded-full bg-accent"></span>
                <span class="size-1 animate-pulse rounded-full bg-accent [animation-delay:150ms]"></span>
                <span class="size-1 animate-pulse rounded-full bg-accent [animation-delay:300ms]"></span>
              </span>
              Coordinator is decomposing the task…
            </div>
            <div class="mt-4 space-y-2">
              <div class="h-10 w-2/3 rounded-lg skeleton"></div>
              <div class="h-10 w-1/2 rounded-lg skeleton"></div>
            </div>
          </div>

          <div class="relative min-h-0 flex-1">
            <div
              id="board-scroll"
              phx-hook="BoardScroll"
              phx-update="stream"
              role="log"
              aria-live="polite"
              aria-relevant="additions"
              class="h-full overflow-y-auto overscroll-contain"
            >
              <div :for={{dom_id, message} <- @streams.messages} id={dom_id}>
                <.message_row
                  message={message}
                  agent={Enum.find(@agents, &(&1.key == message.sender_key))}
                />
              </div>

              <div
                :for={{key, text} <- @drafts}
                :if={@run_status in [:planning, :running]}
                id={"draft-" <> key}
                class="border-b border-line-soft/50"
              >
                <.draft_row
                  draft={%{name: agent_name(@agents, key), text: text}}
                  agent={Enum.find(@agents, &(&1.key == key))}
                />
              </div>

              <div id="board-spacer" class="h-16"></div>
            </div>

            <button
              id="new-messages"
              type="button"
              class="absolute bottom-3 left-1/2 hidden -translate-x-1/2 rounded-full border border-line-strong bg-surface-3 px-3 py-1.5 text-[11.5px] font-medium text-ink shadow-2"
            >
              ↓ new messages
            </button>
          </div>

          <div class="border-t border-line bg-bg/85 px-4 py-3 backdrop-blur-xl">
            <form phx-submit="send" class="flex items-end gap-2">
              <textarea
                id="composer-input"
                name="body"
                rows="1"
                phx-hook="AutoGrow"
                class="max-h-32 min-h-9 flex-1 resize-none rounded-lg border border-line bg-surface-2 px-3 py-2 text-[13px] leading-5 text-ink placeholder:text-ink-4 focus:border-line-strong focus:outline-none"
                placeholder="Message the swarm — @mention an agent"
              >{@draft_text}</textarea>
              <button
                type="submit"
                class="grid size-9 shrink-0 place-items-center rounded-full bg-accent text-white transition-colors hover:bg-accent-hover disabled:opacity-40"
              >
                <svg
                  viewBox="0 0 16 16"
                  class="size-3.5"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="1.6"
                >
                  <path d="M8 12V4M4 7.5 8 3.5l4 4" stroke-linecap="round" stroke-linejoin="round" />
                </svg>
              </button>
            </form>
          </div>
        </section>

        <aside class="hidden w-[380px] shrink-0 flex-col overflow-y-auto border-l border-line bg-surface-1 xl:flex">
          <%= if @selected_agent do %>
            <div class="flex items-center justify-between border-b border-line px-4 py-3">
              <span class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Agent</span>
              <button phx-click="close_detail" class="text-[11px] text-ink-3 hover:text-ink">close</button>
            </div>
            <div class="p-4">
              <div class="flex items-center gap-3">
                <.avatar name={@selected_agent.name} color={@selected_agent.color} size={36} />
                <div class="min-w-0">
                  <p class="truncate text-[18px] font-[510] leading-6 text-ink">
                    {@selected_agent.name}
                  </p>
                  <p class="text-[11px] uppercase tracking-[.08em] text-ink-4">
                    @{@selected_agent.key}
                  </p>
                </div>
                <span class="ml-auto inline-flex items-center gap-1.5 rounded-full bg-white/[.04] px-2 py-1 text-[10.5px] text-ink-2">
                  <span class={["size-1.5 rounded-full", status_bg_class(@selected_agent.status)]}></span>
                  {status_label(@selected_agent.status)}
                </span>
              </div>

              <div class="mt-4 rounded-lg border border-line bg-surface-2 p-3">
                <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">
                  Activity
                </p>
                <p class="mt-1 text-[12.5px] leading-5 text-ink-2">
                  {@selected_agent.activity || "Waiting"}
                </p>
                <p class="mt-2 font-mono text-[10.5px] text-ink-4">{@selected_agent.model}</p>
              </div>

              <div :if={task_for(@tasks, @selected_agent.key)} class="mt-4">
                <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Brief</p>
                <p class="mt-1 text-[13px] font-medium text-ink">
                  {task_for(@tasks, @selected_agent.key).title}
                </p>
                <p class="mt-1 text-[12px] leading-5 text-ink-3">
                  {task_for(@tasks, @selected_agent.key).done_criteria}
                </p>
              </div>

              <div class="mt-4 grid grid-cols-2 gap-2">
                <div class="rounded-lg border border-line bg-surface-2 p-2.5">
                  <p class="text-[10px] text-ink-4">Tokens</p>
                  <p class="font-mono text-[13px] text-ink">
                    {(@selected_agent.tokens_in || 0) + (@selected_agent.tokens_out || 0)}
                  </p>
                </div>
                <div class="rounded-lg border border-line bg-surface-2 p-2.5">
                  <p class="text-[10px] text-ink-4">Turns</p>
                  <p class="font-mono text-[13px] text-ink">{@selected_agent.turns_used || 0}</p>
                </div>
              </div>

              <div class="mt-5">
                <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">
                  Recent posts
                </p>
                <div class="mt-2 space-y-2">
                  <div
                    :for={post <- recent_posts(@messages_by_seq, @selected_agent.key)}
                    class="rounded-lg border border-line bg-surface-2 p-2.5"
                  >
                    <div class="flex items-center gap-2 font-mono text-[10px] text-ink-4">
                      <span>#{post.seq}</span><span>{relative_time(post.inserted_at)}</span>
                    </div>
                    <p class="mt-1 line-clamp-3 text-[12px] leading-5 text-ink-2">{post.body}</p>
                  </div>
                  <p
                    :if={recent_posts(@messages_by_seq, @selected_agent.key) == []}
                    class="text-[12px] text-ink-4"
                  >
                    No posts yet.
                  </p>
                </div>
              </div>
            </div>
          <% else %>
            <div class="flex items-center justify-between border-b border-line px-4 py-3">
              <span class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Run summary</span>
              <span class="font-mono text-[10.5px] text-ink-4">{elapsed(@run.inserted_at, @now)}</span>
            </div>
            <div class="p-4">
              <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Goal</p>
              <p class="mt-1 max-w-full whitespace-pre-line break-words text-[13px] leading-6 text-ink-2 [overflow-wrap:anywhere]">
                {@goal || @run.prompt}
              </p>

              <p
                :if={@done_looks_like}
                class="mt-4 text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4"
              >
                Done
              </p>
              <p :if={@done_looks_like} class="mt-1 text-[12.5px] leading-5 text-ink-3">
                {@done_looks_like}
              </p>

              <div class="mt-5">
                <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">Plan</p>
                <div class="mt-2">
                  <.plan_checklist tasks={@tasks} />
                </div>
              </div>

              <div class="mt-6 grid grid-cols-2 gap-2">
                <div class="rounded-lg border border-line bg-surface-2 p-3">
                  <p class="text-[10px] text-ink-4">Tokens</p>
                  <p class="mt-0.5 font-mono text-[15px] text-ink">{total_tokens(@stats)}</p>
                </div>
                <div class="rounded-lg border border-line bg-surface-2 p-3">
                  <p class="text-[10px] text-ink-4">Posts</p>
                  <p class="mt-0.5 font-mono text-[15px] text-ink">{@stats.messages}</p>
                </div>
              </div>

              <div class="mt-6 rounded-lg border border-line bg-surface-2 p-3">
                <p class="text-[10px] font-semibold uppercase tracking-[.08em] text-ink-4">
                  How to read this
                </p>
                <ul class="mt-2 space-y-1.5 text-[11.5px] leading-5 text-ink-3">
                  <li>Every post is append-only. Corrections are new posts.</li>
                  <li>Waiting agents burn zero tokens until mentioned.</li>
                  <li>A task is done only after the verifier signs it off.</li>
                </ul>
              </div>
            </div>
          <% end %>
        </aside>
      </div>

      <div
        :if={@selected_agent}
        class="fixed inset-x-0 bottom-0 z-40 max-h-[60dvh] overflow-y-auto rounded-t-2xl border-t border-line bg-surface-2 p-4 shadow-3 xl:hidden"
      >
        <div class="flex items-center gap-3">
          <.avatar name={@selected_agent.name} color={@selected_agent.color} size={36} />
          <div class="min-w-0">
            <p class="truncate text-[15px] font-medium text-ink">{@selected_agent.name}</p>
            <p class="text-[11px] text-ink-3">{@selected_agent.activity || "Waiting"}</p>
          </div>
          <button phx-click="close_detail" class="ml-auto text-[11px] text-ink-3">close</button>
        </div>
        <div class="mt-3 grid grid-cols-2 gap-2">
          <div class="rounded-lg border border-line bg-surface-1 p-2.5">
            <p class="text-[10px] text-ink-4">Tokens</p>
            <p class="font-mono text-[13px] text-ink">
              {(@selected_agent.tokens_in || 0) + (@selected_agent.tokens_out || 0)}
            </p>
          </div>
          <div class="rounded-lg border border-line bg-surface-1 p-2.5">
            <p class="text-[10px] text-ink-4">Status</p>
            <p class="text-[13px] text-ink">{status_label(@selected_agent.status)}</p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp filter_atom("mentions"), do: :mentions
  defp filter_atom("errors"), do: :errors
  defp filter_atom(_), do: :all

  defp status_bg_class(:queued), do: "bg-ink-4"
  defp status_bg_class(:thinking), do: "bg-accent"
  defp status_bg_class(:working), do: "bg-working"
  defp status_bg_class(:waiting), do: "bg-waiting"
  defp status_bg_class(:done), do: "bg-done"
  defp status_bg_class(:failed), do: "bg-failed"
  defp status_bg_class(_), do: "bg-ink-4"

  defp status_dot_class(:planning), do: "bg-accent status-dot--thinking"
  defp status_dot_class(:running), do: "bg-done"
  defp status_dot_class(:capped), do: "bg-waiting"
  defp status_dot_class(:failed), do: "bg-failed"
  defp status_dot_class(_), do: "bg-ink-4"

  defp relative_time(nil), do: ""

  defp relative_time(dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 10 -> "now"
      diff < 60 -> "#{diff}s"
      diff < 3_600 -> "#{div(diff, 60)}m"
      true -> "#{div(diff, 3_600)}h"
    end
  end
end
