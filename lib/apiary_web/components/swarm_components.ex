defmodule ApiaryWeb.SwarmComponents do
  @moduledoc """
  Presentational components for the Apiary Observatory UI: stage stepper,
  constellation topology, executive pulse & task spans, compact signal blips,
  telemetry breakdowns, and the on-demand native dialog inspector.
  """

  use ApiaryWeb, :html

  import Bitwise

  alias Apiary.Swarm.Verification
  alias ApiaryWeb.Markdown

  @status_color %{
    queued: "bg-ink-4",
    thinking: "bg-accent status-dot--thinking",
    working: "bg-working status-dot--working",
    waiting: "bg-waiting",
    done: "bg-done",
    failed: "bg-failed",
    stopped: "bg-ink-4"
  }

  @status_label %{
    queued: "Queued",
    thinking: "Thinking",
    working: "Working",
    waiting: "Waiting",
    done: "Done",
    failed: "Failed",
    stopped: "Stopped"
  }

  def status_color(status), do: Map.get(@status_color, status, "bg-ink-4")
  def status_label(status), do: Map.get(@status_label, status, to_string(status))

  # -- Shared Avatar & Status ------------------------------------------------

  attr :name, :string, required: true
  attr :color, :string, default: "#3B4C7A"
  attr :size, :integer, default: 24
  attr :class, :string, default: ""

  def avatar(assigns) do
    ~H"""
    <svg
      viewBox="0 0 20 20"
      width={@size}
      height={@size}
      class={["shrink-0 rounded-full ring-1 ring-white/10", @class]}
      aria-hidden="true"
    >
      <rect width="20" height="20" rx="10" fill={@color} />
      <g fill="#ECEEF2" fill-opacity="0.88">
        <rect
          :for={{x, y} <- pixel_cells(@name)}
          x={2 + x * 3}
          y={2 + y * 3}
          width="3"
          height="3"
          rx="0.4"
        />
      </g>
    </svg>
    """
  end

  defp pixel_cells(name) do
    seed = :erlang.phash2(name)

    for y <- 0..4, x <- 0..2, band(bsr(seed, y * 3 + x), 1) == 1 do
      {x, y}
    end
    |> then(fn cells ->
      mirrored = Enum.map(cells, fn {x, y} -> {4 - x, y} end)
      Enum.uniq(cells ++ mirrored)
    end)
    |> case do
      [] -> [{1, 2}, {2, 1}, {2, 2}, {2, 3}, {3, 2}]
      cells -> cells
    end
  end

  attr :status, :atom, required: true
  attr :class, :string, default: ""

  def status_dot(assigns) do
    ~H"""
    <span
      class={[
        "inline-block size-[7px] rounded-full ring-2 ring-surface-1",
        status_color(@status),
        @class
      ]}
      title={status_label(@status)}
    />
    """
  end

  # -- Landing Run History Row -----------------------------------------------

  attr :run, :map, required: true

  def run_history_row(assigns) do
    ~H"""
    <.link
      navigate={~p"/runs/#{@run.public_id}"}
      class="group flex items-center gap-3 rounded-xl border border-line bg-surface-2/70 px-4 py-3 transition-colors hover:border-line-strong hover:bg-surface-2"
    >
      <span class={["size-2 shrink-0 rounded-full", run_dot_class(@run.status)]}></span>
      <span class="min-w-0 flex-1">
        <span class="block truncate text-[13px] font-medium text-ink group-hover:text-accent-text">
          {@run.title || @run.prompt}
        </span>
        <span class="mt-0.5 block truncate font-mono text-xs text-ink-4">
          {@run.public_id} · {@run.message_count} signals · {if @run.mode == :demo or
                                                                  @run.meta["usage_estimated"] == true,
                                                                do: "Est. "}{format_tokens(
            (@run.tokens_in || 0) + (@run.tokens_out || 0)
          )} tok
        </span>
      </span>
      <span class="hidden shrink-0 rounded bg-white/[.04] px-1.5 py-0.5 font-mono text-xs uppercase tracking-wider text-ink-3 sm:inline">
        {@run.mode}
      </span>
      <span class={[
        "shrink-0 rounded-full px-2.5 py-0.5 text-xs font-medium capitalize",
        run_pill_class(@run.status)
      ]}>
        {@run.status}
      </span>
    </.link>
    """
  end

  defp run_dot_class(:planning), do: "bg-accent"
  defp run_dot_class(:running), do: "bg-working"
  defp run_dot_class(:complete), do: "bg-done"
  defp run_dot_class(:failed), do: "bg-failed"
  defp run_dot_class(:capped), do: "bg-waiting"
  defp run_dot_class(_), do: "bg-ink-4"

  defp run_pill_class(:planning), do: "bg-accent/15 text-accent-text"
  defp run_pill_class(:running), do: "bg-working/15 text-working"
  defp run_pill_class(:complete), do: "bg-done/10 text-done"
  defp run_pill_class(:failed), do: "bg-failed/10 text-failed"
  defp run_pill_class(:capped), do: "bg-waiting/10 text-waiting"
  defp run_pill_class(_), do: "bg-white/[.05] text-ink-3"

  # -- 4-Stage Convergence Stepper -------------------------------------------

  attr :stage, :atom, required: true
  attr :run_status, :atom, required: true

  def stage_stepper(assigns) do
    stages = [
      {:plan, "1. Plan"},
      {:research, "2. Research"},
      {:verify, "3. Verify"},
      {:synthesize, "4. Synthesize"}
    ]

    assigns = assign(assigns, :stages, stages)

    ~H"""
    <nav aria-label="Convergence stages" class="hidden items-center gap-1 xl:flex">
      <%= for {{key, label}, idx} <- Enum.with_index(@stages) do %>
        <% state = stage_state(key, @stage, @run_status) %>
        <span :if={idx > 0} class="h-px w-3 bg-line-strong" aria-hidden="true" />
        <span class={[
          "inline-flex items-center gap-1.5 whitespace-nowrap rounded-full border px-2 py-0.5 text-xs font-medium transition-colors",
          stage_badge_class(state)
        ]}>
          <%= case state do %>
            <% :done -> %>
              <.icon name="hero-check" class="size-3 text-done" />
            <% :active -> %>
              <span class="size-1.5 rounded-full bg-working status-dot--working" />
            <% :failed -> %>
              <.icon name="hero-x-mark" class="size-3 text-failed" />
            <% :halted -> %>
              <.icon name="hero-pause" class="size-3 text-ink-3" />
            <% :upcoming -> %>
              <span class="size-1.5 rounded-full bg-ink-4" />
          <% end %>
          <span>{label}</span>
        </span>
      <% end %>
    </nav>
    """
  end

  attr :stage, :atom, required: true
  attr :run_status, :atom, required: true

  @doc "Compact one-pill stage indicator for widths where the full stepper does not fit."
  def stage_chip(assigns) do
    names = [plan: "Plan", research: "Research", verify: "Verify", synthesize: "Synthesize"]
    idx = Enum.find_index(names, fn {key, _} -> key == assigns.stage end)
    key = if idx, do: assigns.stage, else: :synthesize
    state = stage_state(key, assigns.stage, assigns.run_status)

    label =
      cond do
        assigns.run_status == :complete -> "All 4 stages done"
        idx -> "Stage #{idx + 1}/4 · #{names[assigns.stage]}"
        true -> "Stage 1/4 · Plan"
      end

    assigns = assign(assigns, state: state, label: label)

    ~H"""
    <span
      id="stage-chip"
      class={[
        "hidden items-center gap-1.5 whitespace-nowrap rounded-full border px-2.5 py-0.5 text-xs font-medium md:inline-flex xl:hidden",
        stage_badge_class(@state)
      ]}
    >
      {@label}
    </span>
    """
  end

  defp stage_state(key, current_stage, run_status) do
    order = %{plan: 0, research: 1, verify: 2, synthesize: 3, complete: 4}
    k_idx = Map.fetch!(order, key)
    c_idx = Map.get(order, current_stage, 0)

    cond do
      run_status == :complete -> :done
      run_status == :failed and k_idx == c_idx -> :failed
      run_status in [:stopped, :capped] and k_idx == c_idx -> :halted
      k_idx < c_idx -> :done
      k_idx == c_idx -> :active
      true -> :upcoming
    end
  end

  defp stage_badge_class(:done), do: "border-done/25 bg-done/10 text-done"
  defp stage_badge_class(:active), do: "border-working/40 bg-working/10 text-ink"
  defp stage_badge_class(:failed), do: "border-failed/30 bg-failed/10 text-failed"
  defp stage_badge_class(:halted), do: "border-line-strong bg-surface-2 text-ink-3"
  defp stage_badge_class(:upcoming), do: "border-line bg-surface-2/60 text-ink-4"

  # -- Whimsical Swarm Constellation -----------------------------------------

  attr :roster, :list, required: true
  attr :channels, :list, required: true
  attr :positions, :map, required: true
  attr :run_status, :atom, required: true
  attr :motion_paused, :boolean, default: false
  attr :inspector, :any, default: nil
  attr :error, :string, default: nil

  def swarm_constellation(assigns) do
    ~H"""
    <section
      id="swarm-constellation"
      class="overflow-hidden rounded-2xl border border-line bg-surface-1 shadow-1"
    >
      <div class="flex flex-wrap items-center justify-between gap-2 border-b border-line px-4 py-2.5">
        <div class="flex items-center gap-2">
          <.icon name="hero-sparkles" class="size-4 text-accent-text" />
          <h2 class="text-xs font-semibold uppercase tracking-[.08em] text-ink-2">
            Agent map
          </h2>
          <span class="rounded-full border border-line px-2 py-0.5 font-mono text-xs text-ink-3">
            {length(@roster)} {if(length(@roster) == 1, do: "agent", else: "agents")} · {length(
              @channels
            )} {if(length(@channels) == 1, do: "link", else: "links")}
          </span>
        </div>

        <div class="flex flex-wrap items-center gap-3 text-xs text-ink-3">
          <span class="inline-flex items-center gap-1.5">
            <span class="size-2 rounded-full bg-[#818cf8]" /> Briefs
          </span>
          <span class="inline-flex items-center gap-1.5">
            <span class="size-2 rounded-full bg-done" /> Deliverables
          </span>
          <span class="inline-flex items-center gap-1.5">
            <span class="size-2 rounded-full bg-waiting" /> Discussion
          </span>
          <span class="inline-flex items-center gap-1.5">
            <span class="size-2 rounded-full bg-working" /> Reviews
          </span>
        </div>
      </div>

      <div class="observatory-grid relative">
        <%= cond do %>
          <% @roster == [] and @run_status == :planning -> %>
            <div class="flex h-[260px] flex-col items-center justify-center gap-3 px-6 text-center">
              <span class="inline-flex size-10 items-center justify-center rounded-full border border-accent/40 bg-accent/15 text-accent-text status-dot--thinking">
                <.icon name="hero-cpu-chip" class="size-5" />
              </span>
              <p class="text-[13px] font-medium text-ink">
                Orion is decomposing the prompt into specialized agents…
              </p>
              <p class="text-xs text-ink-4">
                Constellation nodes and communication channels appear as soon as the plan locks.
              </p>
            </div>
          <% @roster == [] -> %>
            <div
              id="no-agents"
              class="flex h-[200px] flex-col items-center justify-center gap-2 px-6 text-center"
            >
              <p class="text-[13px] font-medium text-ink">No agents were spawned for this run.</p>
              <p :if={@error} class="max-w-md text-xs text-failed">{@error}</p>
            </div>
          <% true -> %>
            <.agent_list roster={@roster} />
            <div class="relative mx-auto hidden h-[340px] w-full max-w-[920px] md:block">
              <svg
                viewBox="0 0 920 340"
                preserveAspectRatio="none"
                class="pointer-events-none absolute inset-0 h-full w-full"
                aria-hidden="true"
              >
                <defs>
                  <marker
                    :for={{cat, hex} <- channel_palette()}
                    id={"arrow-#{cat}"}
                    viewBox="0 0 10 10"
                    refX="8"
                    refY="5"
                    markerWidth="5"
                    markerHeight="5"
                    orient="auto-start-reverse"
                  >
                    <path d="M 1 2 L 8 5 L 1 8 z" fill={hex} fill-opacity="0.85" />
                  </marker>
                </defs>

                <%!-- Subtle orbital telemetry rings --%>
                <ellipse
                  cx="460"
                  cy="170"
                  rx="340"
                  ry="122"
                  fill="none"
                  stroke="rgba(255,255,255,0.04)"
                  stroke-dasharray="4 6"
                />
                <ellipse
                  cx="460"
                  cy="170"
                  rx="185"
                  ry="74"
                  fill="none"
                  stroke="rgba(255,255,255,0.035)"
                />

                <%!-- Directed communication channels --%>
                <g :for={channel <- @channels}>
                  <path
                    d={channel.path}
                    fill="none"
                    stroke={channel_hex(channel.category)}
                    stroke-opacity={if(channel.active?, do: "0.7", else: "0.3")}
                    stroke-width={channel.stroke_width}
                    marker-end={"url(#arrow-#{channel.category})"}
                  />
                  <path
                    :if={channel.active?}
                    d={channel.path}
                    fill="none"
                    stroke={channel_hex(channel.category)}
                    stroke-width={channel.stroke_width + 0.6}
                    stroke-dasharray="5 12"
                    stroke-linecap="round"
                    class="constellation-flow"
                  />
                  <circle
                    :if={channel.active? and not @motion_paused}
                    r="4"
                    fill={channel_hex(channel.category)}
                    class="constellation-orb"
                  >
                    <animateMotion dur="1.9s" repeatCount="indefinite" path={channel.path} />
                  </circle>
                </g>
              </svg>

              <%!-- Clickable channel signal count pills --%>
              <button
                :for={channel <- @channels}
                id={"channel-#{channel.from}-#{channel.to}"}
                type="button"
                phx-click="select_channel"
                phx-value-from={channel.from}
                phx-value-to={channel.to}
                style={"left: #{Float.round(channel.mid_x / 920 * 100, 2)}%; top: #{Float.round(channel.mid_y / 340 * 100, 2)}%;"}
                title={"Inspect #{channel.count} message(s): @#{channel.from} -> @#{channel.to}"}
                aria-label={"#{channel.count} messages from @#{channel.from} to @#{channel.to}"}
                class={[
                  "absolute z-10 -translate-x-1/2 -translate-y-1/2 rounded-full border px-2 py-px font-mono text-xs font-medium transition-transform hover:scale-110",
                  channel_pill_class(
                    channel.category,
                    @inspector == {:channel, channel.from, channel.to}
                  )
                ]}
              >
                {channel.count}
              </button>

              <%!-- Agent Nodes --%>
              <%= for agent <- @roster do %>
                <% {x, y} = Map.get(@positions, agent.key, {460, 170}) %>
                <% selected? = @inspector == {:agent, agent.key} %>
                <% active? = agent.status in [:thinking, :working] %>
                <button
                  id={"node-#{agent.key}"}
                  type="button"
                  phx-click="select_agent"
                  phx-value-key={agent.key}
                  style={"left: #{Float.round(x / 920 * 100, 2)}%; top: #{Float.round(y / 340 * 100, 2)}%;"}
                  title={agent.activity || "Waiting"}
                  class={[
                    "group absolute z-20 flex w-[136px] -translate-x-1/2 -translate-y-1/2 items-center gap-2 rounded-xl border px-2.5 py-2 text-left backdrop-blur-md transition-all lg:w-[148px]",
                    cond do
                      selected? ->
                        "border-accent bg-surface-3/95 ring-2 ring-accent/35"

                      active? ->
                        "border-working/50 bg-surface-2/95 shadow-2"

                      true ->
                        "border-line-strong bg-surface-2/90 hover:border-white/25 hover:bg-surface-3/90"
                    end
                  ]}
                >
                  <span class="relative shrink-0">
                    <.avatar name={agent.name} color={agent.color} size={28} />
                    <.status_dot status={agent.status} class="absolute -bottom-0.5 -right-0.5" />
                  </span>
                  <span class="min-w-0 flex-1">
                    <span class="block truncate text-xs font-semibold text-ink">{agent.name}</span>
                    <span class="mt-0.5 block">
                      <span class="inline-block max-w-full truncate rounded bg-white/[.06] px-1 py-px align-middle font-mono text-xs uppercase tracking-wider text-ink-3">
                        {role_label(agent)}
                      </span>
                    </span>
                    <span class="mt-0.5 flex items-center gap-1.5 text-xs">
                      <span class={node_status_text_class(agent.status)}>
                        {status_label(agent.status)}
                      </span>
                      <span
                        :if={(agent.searches_used || 0) > 0}
                        class="inline-flex items-center gap-0.5 font-mono text-xs text-working"
                      >
                        <.icon name="hero-magnifying-glass" class="size-3" />
                        {agent.searches_used}
                      </span>
                    </span>
                  </span>
                </button>
              <% end %>
            </div>
        <% end %>
      </div>
    </section>
    """
  end

  attr :roster, :list, required: true

  @doc "Phone-width stand-in for the agent map: one tappable row per agent."
  def agent_list(assigns) do
    ~H"""
    <ul id="agent-list" class="divide-y divide-line md:hidden">
      <li :for={agent <- @roster}>
        <button
          id={"agent-row-#{agent.key}"}
          type="button"
          phx-click="select_agent"
          phx-value-key={agent.key}
          class="flex w-full items-center gap-3 px-4 py-3 text-left transition-colors hover:bg-white/[.03]"
        >
          <span class="relative shrink-0">
            <.avatar name={agent.name} color={agent.color} size={32} />
            <.status_dot status={agent.status} class="absolute -bottom-0.5 -right-0.5" />
          </span>
          <span class="min-w-0 flex-1">
            <span class="flex items-center gap-2">
              <span class="truncate text-[13px] font-semibold text-ink">{agent.name}</span>
              <span class="shrink-0 rounded bg-white/[.06] px-1 py-px font-mono text-xs uppercase tracking-wider text-ink-3">
                {role_label(agent)}
              </span>
            </span>
            <span class="mt-0.5 flex items-center gap-1.5 text-xs">
              <span class={node_status_text_class(agent.status)}>{status_label(agent.status)}</span>
              <span
                :if={(agent.searches_used || 0) > 0}
                class="inline-flex items-center gap-0.5 font-mono text-working"
              >
                <.icon name="hero-magnifying-glass" class="size-3" />
                {agent.searches_used}
              </span>
            </span>
            <span class="mt-0.5 block truncate text-xs text-ink-4">
              {agent.activity || "Waiting"}
            </span>
          </span>
        </button>
      </li>
    </ul>
    """
  end

  defp channel_palette do
    [
      {:steer, "#818cf8"},
      {:deliverable, "#3dd68c"},
      {:exchange, "#f0a63c"},
      {:verify, "#38bdf8"}
    ]
  end

  defp channel_hex(:steer), do: "#818cf8"
  defp channel_hex(:deliverable), do: "#3dd68c"
  defp channel_hex(:exchange), do: "#f0a63c"
  defp channel_hex(:verify), do: "#38bdf8"

  defp channel_pill_class(_category, true),
    do: "border-white/50 bg-accent text-white shadow-2"

  defp channel_pill_class(:steer, false),
    do: "border-[#818cf8]/40 bg-surface-1/95 text-[#a5b4fc]"

  defp channel_pill_class(:deliverable, false),
    do: "border-done/40 bg-surface-1/95 text-done"

  defp channel_pill_class(:exchange, false),
    do: "border-waiting/40 bg-surface-1/95 text-waiting"

  defp channel_pill_class(:verify, false),
    do: "border-working/40 bg-surface-1/95 text-working"

  defp node_status_text_class(:working), do: "font-medium text-working"
  defp node_status_text_class(:thinking), do: "font-medium text-accent-text"
  defp node_status_text_class(:done), do: "font-medium text-done"
  defp node_status_text_class(:failed), do: "font-medium text-failed"
  defp node_status_text_class(:waiting), do: "text-waiting"
  defp node_status_text_class(_), do: "text-ink-3"

  defp role_label(%{role: :coordinator}), do: "Coord"
  defp role_label(%{role: :verifier}), do: "Verify"

  defp role_label(%{meta: meta}) when is_map(meta) do
    case Map.get(meta, "role_chip") do
      chip when is_binary(chip) and chip != "" -> chip |> String.upcase() |> String.slice(0, 10)
      _ -> "Worker"
    end
  end

  defp role_label(_), do: "Worker"

  def previous_report?(run), do: run.status != :complete or run.meta["report_retained"] == true

  def report_label(run) do
    label =
      case run.meta["report_source"] do
        "assembled" -> "Assembled report"
        "scripted" -> "Scripted report"
        "synthesized" -> "Synthesized report"
        _ -> "Report"
      end

    label = if previous_report?(run), do: "Previous report", else: label
    "#{label} v#{run.meta["report_revision"] || 1}"
  end

  # -- Executive Pulse & Task Spans ------------------------------------------

  attr :run, :map, required: true
  attr :run_status, :atom, required: true
  attr :stage, :atom, required: true
  attr :goal, :string, default: nil
  attr :tasks, :list, required: true
  attr :summary_message, :map, default: nil
  attr :latest_finding, :map, default: nil
  attr :artifacts, :list, required: true
  attr :narrative, :string, required: true

  def executive_pulse(assigns) do
    directive = get_in(assigns.run.meta || %{}, ["coordinator_directive"])
    report_artifact = Enum.find(assigns.artifacts, &(&1.name == "report.md"))
    assigns = assign(assigns, directive: directive, report_artifact: report_artifact)

    ~H"""
    <section id="executive-pulse" class="space-y-4">
      <%!-- Summary Narrative & Final Report Spotlight --%>
      <div class="rounded-2xl border border-line bg-surface-1 p-4 shadow-1">
        <div class="flex flex-wrap items-start justify-between gap-3">
          <div class="min-w-0 flex-1">
            <p class="text-xs font-semibold uppercase tracking-[.08em] text-ink-4">
              Run status
            </p>
            <p class="mt-1 text-[14px] font-medium leading-6 text-ink">{@narrative}</p>
            <p class="mt-1.5 text-[12.5px] leading-5 text-ink-3 [overflow-wrap:anywhere]">
              <span class="font-medium text-ink-2">Goal:</span> {@goal || @run.prompt}
            </p>
          </div>
          <div :if={@summary_message || @report_artifact} class="flex shrink-0 items-center gap-2">
            <button
              id="open-report-btn"
              type="button"
              phx-click="open_report"
              class="inline-flex h-8 items-center gap-1.5 rounded-lg bg-accent px-3 text-xs font-medium text-white transition-colors hover:bg-accent-hover"
            >
              <.icon name="hero-document-text" class="size-3.5" /> {if previous_report?(@run),
                do: "Previous report",
                else: "Read report"}
            </button>
            <a
              :if={@report_artifact}
              href={~p"/runs/#{@run.public_id}/artifacts/#{@report_artifact.name}"}
              download={@report_artifact.name}
              class="inline-flex h-8 items-center gap-1.5 rounded-lg border border-line bg-surface-2 px-3 text-xs text-ink-2 transition-colors hover:border-line-strong hover:text-ink"
            >
              <.icon name="hero-arrow-down-tray" class="size-3.5" /> .md
            </a>
          </div>
        </div>

        <div
          :if={@directive && @directive != ""}
          class="mt-3 flex items-start gap-2 rounded-xl border border-accent/25 bg-accent/10 px-3 py-2 text-xs text-ink-2"
        >
          <.icon name="hero-bolt" class="mt-0.5 size-4 shrink-0 text-accent-text" />
          <div class="min-w-0">
            <span class="font-semibold text-accent-text">Orion Steering:</span> {@directive}
          </div>
        </div>

        <div
          :if={@run.error && @run.error != ""}
          class="mt-3 flex items-start gap-2 rounded-xl border border-failed/30 bg-failed/10 px-3 py-2 text-xs text-failed"
        >
          <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0" />
          <div class="min-w-0">{@run.error}</div>
        </div>

        <%!-- Final Report Preview (once complete) --%>
        <div
          :if={@summary_message && !previous_report?(@run)}
          class="mt-4 rounded-xl border border-done/25 bg-surface-2/70 p-4"
        >
          <div class="mb-2 flex items-center justify-between gap-2">
            <span class="inline-flex items-center gap-1.5 text-xs font-semibold uppercase tracking-[.08em] text-done">
              <.icon name="hero-check-circle" class="size-3.5" /> {report_label(@run)}
            </span>
            <button
              type="button"
              phx-click="select_message"
              phx-value-seq={@summary_message.seq}
              class="font-mono text-xs text-ink-3 hover:text-ink"
            >
              Inspect #{@summary_message.seq} →
            </button>
          </div>
          <div class="markdown max-h-[300px] overflow-y-auto pr-2 text-ink-2">
            {Markdown.render(@summary_message.body)}
          </div>
        </div>

        <%!-- In-Flight Latest Finding Digest (when no final report yet) --%>
        <div
          :if={(is_nil(@summary_message) or previous_report?(@run)) && @latest_finding}
          class="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-xl border border-line bg-surface-2/60 px-3.5 py-2.5"
        >
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-2 text-xs text-ink-3">
              <span class="font-semibold uppercase tracking-[.08em] text-ink-4">Latest finding</span>
              <span class="font-medium text-ink">
                {@latest_finding.sender_name || @latest_finding.sender_key}
              </span>
              <span class="font-mono text-ink-4">#{@latest_finding.seq}</span>
            </div>
            <p class="mt-0.5 truncate text-[12.5px] text-ink-2">
              {headline(@latest_finding.body, 140)}
            </p>
          </div>
          <button
            type="button"
            phx-click="select_message"
            phx-value-seq={@latest_finding.seq}
            class="inline-flex h-7 shrink-0 items-center gap-1 rounded-md border border-line bg-surface-3 px-2.5 text-xs font-medium text-ink-2 hover:border-line-strong hover:text-ink"
          >
            Inspect
          </button>
        </div>
      </div>

      <%!-- Task Span Pipeline --%>
      <div
        :if={@tasks != []}
        id="task-spans"
        class="rounded-2xl border border-line bg-surface-1 p-4 shadow-1"
      >
        <div class="flex items-center justify-between">
          <h3 class="text-xs font-semibold uppercase tracking-[.08em] text-ink-3">
            Tasks
          </h3>
          <span class="font-mono text-xs text-ink-4">
            {Enum.count(@tasks, &(Verification.outcome(&1) == :verified))}/{length(@tasks)} verified
          </span>
        </div>

        <div class="mt-3 grid gap-2.5 sm:grid-cols-2">
          <%= for task <- @tasks do %>
            <% outcome = Verification.outcome(task) %>
            <div
              id={"task-span-#{task.key}"}
              class="flex flex-col justify-between rounded-xl border border-line bg-surface-2/60 p-3"
            >
              <div>
                <div class="flex items-center justify-between gap-2">
                  <span class="truncate text-[13px] font-medium text-ink">{task.title}</span>
                  <span class={[
                    "shrink-0 rounded-full px-2 py-0.5 text-xs font-medium",
                    task_status_pill(task.status, outcome)
                  ]}>
                    {task_status_label(task.status, outcome)}
                  </span>
                </div>
                <div class="mt-1 flex flex-wrap items-center gap-2 font-mono text-xs text-ink-4">
                  <span>@{task.assignee_key}</span>
                  <span :if={(task.verify_attempts || 0) > 0}>
                    · review {task.verify_attempts}
                  </span>
                </div>
                <p
                  :if={outcome != :verified && get_in(task.meta || %{}, ["verifier_caveat"])}
                  class="mt-1.5 line-clamp-2 text-xs leading-4 text-waiting/90"
                >
                  Caveat: {get_in(task.meta || %{}, ["verifier_caveat"])}
                </p>
              </div>

              <div class="mt-2.5 flex items-center justify-between gap-2 border-t border-line-soft pt-2">
                <span class="truncate font-mono text-xs text-ink-4">{task.key}</span>
                <%= if task.result_seq do %>
                  <button
                    type="button"
                    phx-click="select_message"
                    phx-value-seq={task.result_seq}
                    class="inline-flex items-center gap-1 rounded-md border border-done/30 bg-done/10 px-2 py-0.5 font-mono text-xs text-done transition-colors hover:bg-done/20"
                  >
                    Deliverable #{task.result_seq}
                  </button>
                <% else %>
                  <button
                    type="button"
                    phx-click="select_agent"
                    phx-value-key={task.assignee_key}
                    class="font-mono text-xs text-ink-3 hover:text-ink"
                  >
                    @{task.assignee_key} details →
                  </button>
                <% end %>
              </div>
            </div>
          <% end %>
        </div>
      </div>
    </section>
    """
  end

  defp task_status_pill(:done, :verified), do: "bg-done/15 text-done"
  defp task_status_pill(:done, _), do: "bg-waiting/15 text-waiting"
  defp task_status_pill(:running, _), do: "bg-working/15 text-working"
  defp task_status_pill(:awaiting_verify, _), do: "bg-accent/15 text-accent-text"
  defp task_status_pill(:failed, _), do: "bg-failed/15 text-failed"
  defp task_status_pill(:blocked, _), do: "bg-waiting/15 text-waiting"
  defp task_status_pill(_, _), do: "bg-white/[.06] text-ink-3"

  defp task_status_label(:done, :verified), do: "Verified"
  defp task_status_label(:done, :accepted_with_caveats), do: "Accepted with caveats"
  defp task_status_label(:done, _), do: "Unverified"
  defp task_status_label(:running, _), do: "In Flight"
  defp task_status_label(:awaiting_verify, _), do: "Awaiting Verify"
  defp task_status_label(:ready, _), do: "Queued"
  defp task_status_label(:pending, _), do: "Queued"
  defp task_status_label(:blocked, _), do: "Blocked"
  defp task_status_label(:failed, _), do: "Failed"
  defp task_status_label(other, _), do: to_string(other)

  # -- Telemetry Signal Distribution Bar -------------------------------------

  attr :counts, :map, required: true
  attr :total, :integer, required: true

  def signal_telemetry_bar(assigns) do
    ~H"""
    <div class="border-b border-line px-4 py-3">
      <div class="flex items-center justify-between text-xs">
        <span class="font-semibold uppercase tracking-[.08em] text-ink-3">Recent message mix</span>
        <span class="font-mono text-ink-4">{@total} messages</span>
      </div>

      <div class="mt-2 flex h-1.5 overflow-hidden rounded-full bg-white/[.05]">
        <div
          :if={@counts.deliverables > 0 and @total > 0}
          style={"width: #{@counts.deliverables / @total * 100}%"}
          class="bg-done transition-[width] duration-300"
          title={"Deliverables: #{@counts.deliverables}"}
        />
        <div
          :if={@counts.searches > 0 and @total > 0}
          style={"width: #{@counts.searches / @total * 100}%"}
          class="bg-working transition-[width] duration-300"
          title={"Searches: #{@counts.searches}"}
        />
        <div
          :if={@counts.exchange > 0 and @total > 0}
          style={"width: #{@counts.exchange / @total * 100}%"}
          class="bg-waiting transition-[width] duration-300"
          title={"Peer Q&A: #{@counts.exchange}"}
        />
        <div
          :if={@counts.verdicts > 0 and @total > 0}
          style={"width: #{@counts.verdicts / @total * 100}%"}
          class="bg-accent transition-[width] duration-300"
          title={"Verdicts: #{@counts.verdicts}"}
        />
      </div>

      <div class="mt-2 flex flex-wrap gap-x-3 gap-y-1 font-mono text-xs text-ink-4">
        <span><span class="text-done">●</span> Deliverables {@counts.deliverables}</span>
        <span><span class="text-working">●</span> Searches {@counts.searches}</span>
        <span><span class="text-waiting">●</span> Discussion {@counts.exchange}</span>
        <span><span class="text-accent-text">●</span> Reviews {@counts.verdicts}</span>
      </div>
    </div>
    """
  end

  # -- Compact 1-Line Clickable Signal Blip ----------------------------------

  attr :message, :map, required: true
  attr :agent, :map, default: nil
  attr :selected, :boolean, default: false

  def signal_blip(assigns) do
    ~H"""
    <% retry? = @message.kind == :status and String.contains?(@message.body, "Retry ") %>
    <button
      id={"signal-#{@message.seq}"}
      type="button"
      phx-click="select_message"
      phx-value-seq={@message.seq}
      data-signal={@message.seq}
      class={[
        "msg-enter group flex w-full items-center gap-2 border-b border-line-soft/60 px-3.5 py-2 text-left transition-colors",
        if(@selected, do: "bg-accent-soft/40", else: "hover:bg-white/[.03]")
      ]}
    >
      <span class="w-8 shrink-0 font-mono text-xs tabular-nums text-ink-4">
        #{pad(@message.seq)}
      </span>
      <.avatar
        name={@message.sender_name || @message.sender_key}
        color={agent_color(@agent)}
        size={18}
      />
      <span class="min-w-0 flex-1">
        <span class="flex items-center gap-1.5">
          <span class="truncate text-xs font-medium text-ink">
            {@message.sender_name || @message.sender_key}
          </span>
          <span class="truncate font-mono text-xs text-ink-4">
            {route_label(@message)}
          </span>
          <span class={[
            "ml-auto shrink-0 rounded px-1.5 py-px font-mono text-xs uppercase tracking-wider",
            if(retry?, do: "bg-waiting/15 text-waiting", else: kind_chip_class(@message.kind))
          ]}>
            {if retry?, do: "Retry", else: kind_label(@message.kind)}
          </span>
        </span>
        <span class="block truncate text-xs text-ink-3 group-hover:text-ink-2">
          {headline(@message.body, 88)}
        </span>
      </span>
      <time
        id={"signal-time-#{@message.seq}"}
        datetime={iso_timestamp(@message.inserted_at)}
        phx-hook="RelativeTime"
        class="shrink-0 font-mono text-xs tabular-nums text-ink-4"
      >
        {relative(@message.inserted_at)}
      </time>
    </button>
    """
  end

  # -- On-Demand Native Inspector Dialog -------------------------------------

  attr :inspector, :any, default: nil
  attr :messages_by_seq, :map, required: true
  attr :agents, :list, required: true
  attr :tasks, :list, required: true
  attr :artifacts, :list, required: true
  attr :report_body, :string, default: nil
  attr :run, :map, required: true

  def inspector_modal(assigns) do
    ~H"""
    <dialog
      id="inspector-dialog"
      closedby="any"
      phx-hook="InspectorDialog"
      data-open={to_string(@inspector != nil)}
      aria-labelledby="inspector-title"
      class="inspector-dialog"
    >
      <div class="flex max-h-[86dvh] flex-col overflow-hidden">
        <%= case @inspector do %>
          <% {:message, seq} -> %>
            <% message = Map.get(@messages_by_seq, seq) %>
            <%= if message do %>
              <.inspector_message message={message} agents={@agents} />
            <% else %>
              <.inspector_empty title="Signal not found" />
            <% end %>
          <% {:agent, key} -> %>
            <% agent = Enum.find(@agents, &(&1.key == key)) %>
            <%= if agent do %>
              <.inspector_agent
                agent={agent}
                tasks={@tasks}
                posts={posts_by_agent(@messages_by_seq, key)}
              />
            <% else %>
              <.inspector_empty title="Agent not found" />
            <% end %>
          <% {:channel, from, to} -> %>
            <.inspector_channel
              from={from}
              to={to}
              agents={@agents}
              posts={channel_posts(@messages_by_seq, @agents, from, to)}
            />
          <% {:report, name} -> %>
            <.inspector_report
              name={name}
              artifacts={@artifacts}
              messages_by_seq={@messages_by_seq}
              report_body={@report_body}
              run={@run}
            />
          <% nil -> %>
            <div id="inspector-title" class="sr-only">Inspector</div>
        <% end %>
      </div>
    </dialog>
    """
  end

  defp inspector_empty(assigns) do
    ~H"""
    <div class="flex items-center justify-between border-b border-line px-5 py-3.5">
      <h2 id="inspector-title" class="text-[14px] font-medium text-ink">{@title}</h2>
      <button
        id="close-inspector-btn"
        type="button"
        phx-click="close_inspector"
        class="rounded-md p-1 text-ink-3 hover:bg-white/5 hover:text-ink"
        aria-label="Close inspector"
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </div>
    """
  end

  defp inspector_message(assigns) do
    sender_agent = Enum.find(assigns.agents, &(&1.key == assigns.message.sender_key))
    queries = get_in(assigns.message.meta || %{}, ["queries"]) || []
    assigns = assign(assigns, sender_agent: sender_agent, queries: queries)

    ~H"""
    <div class="flex items-center justify-between gap-3 border-b border-line px-5 py-3.5">
      <div class="flex min-w-0 items-center gap-2.5">
        <.avatar
          name={@message.sender_name || @message.sender_key}
          color={agent_color(@sender_agent)}
          size={24}
        />
        <div class="min-w-0">
          <h2 id="inspector-title" class="truncate text-[14px] font-semibold text-ink">
            Signal #{pad(@message.seq)} · {@message.sender_name || @message.sender_key}
          </h2>
          <p class="truncate font-mono text-xs text-ink-4">
            {route_label(@message)} · {kind_label(@message.kind)}
            <span :if={@message.task_key}> · task:{@message.task_key}</span>
          </p>
        </div>
      </div>

      <div class="flex shrink-0 items-center gap-1.5">
        <button
          type="button"
          phx-click="navigate_message"
          phx-value-direction="prev"
          class="grid size-7 place-items-center rounded-md border border-line text-ink-3 hover:border-line-strong hover:text-ink"
          aria-label="Previous signal"
        >
          <.icon name="hero-chevron-up" class="size-3.5" />
        </button>
        <button
          type="button"
          phx-click="navigate_message"
          phx-value-direction="next"
          class="grid size-7 place-items-center rounded-md border border-line text-ink-3 hover:border-line-strong hover:text-ink"
          aria-label="Next signal"
        >
          <.icon name="hero-chevron-down" class="size-3.5" />
        </button>
        <button
          id="close-inspector-btn"
          type="button"
          phx-click="close_inspector"
          class="ml-1 grid size-7 place-items-center rounded-md text-ink-3 hover:bg-white/5 hover:text-ink"
          aria-label="Close inspector"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>

    <div class="min-h-0 flex-1 overflow-y-auto px-5 py-4">
      <div :if={@queries != []} class="mb-4 flex flex-wrap gap-1.5">
        <span
          :for={query <- @queries}
          class="inline-flex items-center gap-1 rounded-full border border-working/30 bg-working/10 px-2.5 py-0.5 font-mono text-xs text-working"
        >
          <.icon name="hero-magnifying-glass" class="size-3" /> {query}
        </span>
      </div>

      <div class="markdown max-w-none text-ink-2">
        {Markdown.render(@message.body)}
      </div>

      <div class="mt-5 flex flex-wrap items-center gap-3 border-t border-line pt-3 font-mono text-xs text-ink-4">
        <span :if={tokens(@message) != ""}>{tokens(@message)}</span>
        <span :if={@message.taint != :trusted} class="text-waiting">
          {taint_label(@message.taint)}
        </span>
        <time
          id={"inspector-msg-time-#{@message.seq}"}
          datetime={iso_utc(@message.inserted_at)}
          phx-hook="LocalTime"
          class="ml-auto"
        >
          {clock(@message.inserted_at)}
        </time>
        <button
          type="button"
          phx-click="quote"
          phx-value-seq={@message.seq}
          class="inline-flex h-7 items-center rounded-md border border-line bg-surface-2 px-2.5 font-sans text-xs font-medium text-ink-2 hover:border-line-strong hover:text-ink"
        >
          Quote in guidance
        </button>
      </div>
    </div>
    """
  end

  defp inspector_agent(assigns) do
    agent_tasks = Enum.filter(assigns.tasks, &(&1.assignee_key == assigns.agent.key))
    assigns = assign(assigns, :agent_tasks, agent_tasks)

    ~H"""
    <div class="flex items-center justify-between gap-3 border-b border-line px-5 py-3.5">
      <div class="flex min-w-0 items-center gap-3">
        <.avatar name={@agent.name} color={@agent.color} size={32} />
        <div class="min-w-0">
          <div class="flex items-center gap-2">
            <h2 id="inspector-title" class="truncate text-[15px] font-semibold text-ink">
              {@agent.name}
            </h2>
            <span class="rounded bg-white/[.06] px-1.5 py-0.5 font-mono text-xs uppercase tracking-wider text-ink-3">
              {role_label(@agent)}
            </span>
          </div>
          <p class="font-mono text-xs text-ink-4">
            @{@agent.key} · {@agent.model} · {status_label(@agent.status)}
          </p>
        </div>
      </div>

      <button
        id="close-inspector-btn"
        type="button"
        phx-click="close_inspector"
        class="grid size-7 place-items-center rounded-md text-ink-3 hover:bg-white/5 hover:text-ink"
        aria-label="Close inspector"
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </div>

    <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-5 py-4">
      <div class="grid grid-cols-3 gap-2.5">
        <div class="rounded-xl border border-line bg-surface-2 p-3">
          <p class="text-xs uppercase tracking-wider text-ink-4">
            {if @agent.meta["usage_estimated"], do: "Est. "}Tokens
          </p>
          <p class="mt-0.5 font-mono text-[15px] text-ink">
            {format_tokens((@agent.tokens_in || 0) + (@agent.tokens_out || 0))}
          </p>
        </div>
        <div class="rounded-xl border border-line bg-surface-2 p-3">
          <p class="text-xs uppercase tracking-wider text-ink-4">Turns</p>
          <p class="mt-0.5 font-mono text-[15px] text-ink">{@agent.turns_used || 0}</p>
        </div>
        <div class="rounded-xl border border-line bg-surface-2 p-3">
          <p class="text-xs uppercase tracking-wider text-ink-4">Searches</p>
          <p class="mt-0.5 font-mono text-[15px] text-ink">{@agent.searches_used || 0}</p>
        </div>
      </div>

      <div class="rounded-xl border border-line bg-surface-2/70 p-3">
        <p class="text-xs font-semibold uppercase tracking-[.08em] text-ink-4">
          Current activity
        </p>
        <p class="mt-1 text-[13px] text-ink-2">{@agent.current_activity || "Waiting"}</p>
      </div>

      <div :if={@agent_tasks != []} class="space-y-2">
        <p class="text-xs font-semibold uppercase tracking-[.08em] text-ink-4">Assigned Briefs</p>
        <div
          :for={task <- @agent_tasks}
          class="rounded-xl border border-line bg-surface-2/70 p-3"
        >
          <div class="flex items-center justify-between gap-2">
            <span class="text-[13px] font-medium text-ink">{task.title}</span>
            <span class="font-mono text-xs text-ink-4">{task.status}</span>
          </div>
          <p :if={task.done_criteria} class="mt-1 text-xs text-ink-3">{task.done_criteria}</p>
          <p
            :if={get_in(task.meta || %{}, ["verifier_feedback"])}
            class="mt-2 rounded-lg border border-waiting/30 bg-waiting/10 px-2.5 py-1.5 text-xs text-waiting"
          >
            Verifier feedback: {get_in(task.meta || %{}, ["verifier_feedback"])}
          </p>
        </div>
      </div>

      <div>
        <p class="text-xs font-semibold uppercase tracking-[.08em] text-ink-4">
          Signals Emitted ({length(@posts)})
        </p>
        <div class="mt-2 space-y-1.5">
          <button
            :for={post <- @posts}
            type="button"
            phx-click="select_message"
            phx-value-seq={post.seq}
            class="flex w-full items-center gap-2.5 rounded-xl border border-line bg-surface-2/60 px-3 py-2 text-left transition-colors hover:border-line-strong hover:bg-surface-2"
          >
            <span class="font-mono text-xs text-ink-4">#{pad(post.seq)}</span>
            <span class={[
              "shrink-0 rounded px-1.5 py-px font-mono text-xs uppercase",
              kind_chip_class(post.kind)
            ]}>
              {kind_label(post.kind)}
            </span>
            <span class="min-w-0 flex-1 truncate text-[12.5px] text-ink-2">
              {headline(post.body, 110)}
            </span>
            <span class="font-mono text-xs text-ink-4">{relative(post.inserted_at)}</span>
          </button>
          <p :if={@posts == []} class="text-xs text-ink-4">No signals emitted yet.</p>
        </div>
      </div>
    </div>
    """
  end

  defp inspector_channel(assigns) do
    ~H"""
    <div class="flex items-center justify-between gap-3 border-b border-line px-5 py-3.5">
      <div class="min-w-0">
        <h2 id="inspector-title" class="truncate text-[15px] font-semibold text-ink">
          Channel: @{@from} → @{@to}
        </h2>
        <p class="font-mono text-xs text-ink-4">{length(@posts)} signal(s) on this arc</p>
      </div>
      <button
        id="close-inspector-btn"
        type="button"
        phx-click="close_inspector"
        class="grid size-7 place-items-center rounded-md text-ink-3 hover:bg-white/5 hover:text-ink"
        aria-label="Close inspector"
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </div>

    <div class="min-h-0 flex-1 space-y-2 overflow-y-auto px-5 py-4">
      <button
        :for={post <- @posts}
        type="button"
        phx-click="select_message"
        phx-value-seq={post.seq}
        class="block w-full rounded-xl border border-line bg-surface-2/70 p-3 text-left transition-colors hover:border-line-strong hover:bg-surface-2"
      >
        <div class="flex items-center gap-2">
          <span class="font-mono text-xs text-ink-4">#{pad(post.seq)}</span>
          <span class={[
            "rounded px-1.5 py-px font-mono text-xs uppercase",
            kind_chip_class(post.kind)
          ]}>
            {kind_label(post.kind)}
          </span>
          <span class="ml-auto font-mono text-xs text-ink-4">{relative(post.inserted_at)}</span>
        </div>
        <p class="mt-1.5 line-clamp-3 text-[12.5px] leading-5 text-ink-2">
          {headline(post.body, 220)}
        </p>
      </button>
      <p :if={@posts == []} class="text-[12.5px] text-ink-4">No signals captured on this channel.</p>
    </div>
    """
  end

  defp inspector_report(assigns) do
    artifact = Enum.find(assigns.artifacts, &(&1.name == assigns.name))
    body = assigns.report_body || summary_fallback(assigns.messages_by_seq)
    archives = Enum.filter(assigns.artifacts, &Regex.match?(~r/^report-v[0-9]+[.]md$/, &1.name))
    assigns = assign(assigns, artifact: artifact, resolved_body: body, archives: archives)

    ~H"""
    <div class="flex items-center justify-between gap-3 border-b border-line px-5 py-3.5">
      <div class="min-w-0">
        <h2 id="inspector-title" class="truncate text-[15px] font-semibold text-ink">
          {@run.title || "Report"}
        </h2>
        <p id="report-label" class="font-mono text-xs text-ink-3">{report_label(@run)}</p>
      </div>
      <div class="flex shrink-0 items-center gap-2">
        <a
          :if={@artifact}
          href={~p"/runs/#{@run.public_id}/artifacts/#{@artifact.name}"}
          download={@artifact.name}
          class="inline-flex h-7 items-center gap-1.5 rounded-md border border-line bg-surface-2 px-2.5 text-xs font-medium text-ink-2 hover:border-line-strong hover:text-ink"
        >
          <.icon name="hero-arrow-down-tray" class="size-3.5" /> Download .md
        </a>
        <button
          id="close-inspector-btn"
          type="button"
          phx-click="close_inspector"
          class="grid size-7 place-items-center rounded-md text-ink-3 hover:bg-white/5 hover:text-ink"
          aria-label="Close report reader"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>

    <div class="min-h-0 flex-1 overflow-y-auto px-6 py-5">
      <div
        :if={@archives != []}
        id="report-archives"
        class="mb-4 flex flex-wrap items-center gap-2 border-b border-line pb-3 text-xs text-ink-3"
      >
        Earlier versions
        <a
          :for={archive <- @archives}
          href={~p"/runs/#{@run.public_id}/artifacts/#{archive.name}"}
          download={archive.name}
          class="text-accent-text hover:underline"
        >{archive.name}</a>
      </div>
      <div class="markdown max-w-none text-ink-2">
        {Markdown.render(@resolved_body)}
      </div>
    </div>
    """
  end

  defp summary_fallback(messages_by_seq) do
    messages_by_seq
    |> Map.values()
    |> Enum.sort_by(& &1.seq, :desc)
    |> Enum.find(fn m ->
      m.kind == :summary and m.sender_key == "orchestra" and
        not String.starts_with?(to_string(m.body), "Run complete. Tasks:")
    end)
    |> case do
      nil -> "_No final report generated yet._"
      msg -> msg.body
    end
  end

  # -- Constellation & Telemetry Graph Builders ------------------------------

  @doc "Computes deterministic 2D coordinates for the swarm constellation (920x340)."
  def constellation_positions(roster) do
    coords =
      roster
      |> Enum.find(&(&1.role == :coordinator || &1.key == "orchestra"))
      |> then(fn
        nil -> %{}
        c -> %{c.key => {460, 56}}
      end)

    coords =
      roster
      |> Enum.find(&(&1.role == :verifier || &1.key == "verifier"))
      |> then(fn
        nil -> coords
        v -> Map.put(coords, v.key, {460, 284})
      end)

    workers =
      roster
      |> Enum.reject(
        &(&1.role in [:coordinator, :verifier] or &1.key in ["orchestra", "verifier"])
      )

    worker_coords = place_workers(workers)
    Map.merge(coords, worker_coords)
  end

  defp place_workers([]), do: %{}
  defp place_workers([single]), do: %{single.key => {460, 170}}
  defp place_workers([a, b]), do: %{a.key => {250, 170}, b.key => {670, 170}}

  defp place_workers(workers) when length(workers) > 4 do
    {top, bottom} = Enum.split(workers, div(length(workers) + 1, 2))
    Map.merge(place_row(top, 128), place_row(bottom, 212))
  end

  defp place_workers(workers), do: place_row(workers, nil)

  # Spreads one row of workers evenly; a fixed `y` gives a flat row, nil gives the gentle arc.
  defp place_row([single], y), do: %{single.key => {460, y || 170}}

  defp place_row(workers, y) do
    n = length(workers)
    left = 110
    right = 810
    step = (right - left) / max(n - 1, 1)

    workers
    |> Enum.with_index()
    |> Map.new(fn {w, idx} ->
      x = round(left + idx * step)
      progress = idx / max(n - 1, 1) * 2 - 1
      {w.key, {x, y || round(154 + 26 * progress * progress)}}
    end)
  end

  @doc "Aggregates directed board signals into clickable communication channel arcs."
  def build_channels(positions, messages_by_seq, run_status) do
    node_keys = MapSet.new(Map.keys(positions))

    msgs =
      messages_by_seq
      |> Map.values()
      |> Enum.sort_by(& &1.seq)

    recent_seq_floor =
      case List.last(msgs) do
        nil -> 0
        last -> max(0, last.seq - 2)
      end

    msgs
    |> Enum.flat_map(&message_edges(&1, node_keys))
    |> Enum.group_by(fn {from, to, _msg} -> {from, to} end, fn {_from, _to, msg} -> msg end)
    |> Enum.map(fn {{from, to}, edge_msgs} ->
      {x1, y1} = Map.fetch!(positions, from)
      {x2, y2} = Map.fetch!(positions, to)
      {path, mid_x, mid_y} = curved_bezier(x1, y1, x2, y2)
      latest = List.last(edge_msgs)

      %{
        from: from,
        to: to,
        count: length(edge_msgs),
        category: channel_category(latest.kind),
        active?: run_status in [:planning, :running] and latest.seq >= recent_seq_floor,
        stroke_width: min(3.4, 1.4 + :math.log2(length(edge_msgs) + 1) * 0.65),
        path: path,
        mid_x: mid_x,
        mid_y: mid_y
      }
    end)
    |> Enum.sort_by(fn c -> {c.from, c.to} end)
  end

  defp message_edges(msg, node_keys) do
    sender = msg.sender_key

    if MapSet.member?(node_keys, sender) do
      explicit =
        (msg.recipients || [])
        |> Enum.filter(&(MapSet.member?(node_keys, &1) and &1 != sender))

      targets =
        cond do
          explicit != [] ->
            explicit

          msg.kind in [:proposal, :answer] and MapSet.member?(node_keys, "verifier") and
              sender != "verifier" ->
            ["verifier"]

          msg.kind == :verify and MapSet.member?(node_keys, "orchestra") and
              sender != "orchestra" ->
            ["orchestra"]

          msg.kind == :task ->
            []

          true ->
            []
        end

      Enum.map(targets, fn target -> {sender, target, msg} end)
    else
      []
    end
  end

  defp channel_posts(messages_by_seq, agents, from, to) do
    node_keys = MapSet.new(Enum.map(agents, & &1.key))

    messages_by_seq
    |> Map.values()
    |> Enum.sort_by(& &1.seq, :desc)
    |> Enum.filter(fn msg ->
      Enum.any?(message_edges(msg, node_keys), fn {f, t, _} -> f == from and t == to end)
    end)
  end

  defp posts_by_agent(messages_by_seq, key) do
    messages_by_seq
    |> Map.values()
    |> Enum.filter(&(&1.sender_key == key))
    |> Enum.sort_by(& &1.seq, :desc)
  end

  defp curved_bezier(x1, y1, x2, y2) do
    dx = x2 - x1
    dy = y2 - y1
    dist = max(:math.sqrt(dx * dx + dy * dy), 1.0)
    mx = (x1 + x2) / 2
    my = (y1 + y2) / 2
    # Offset perpendicular right of direction vector so bidirectional curves never overlap
    nx = -dy / dist
    ny = dx / dist
    offset = min(44.0, dist * 0.16)
    cx = mx + nx * offset
    cy = my + ny * offset
    mid_x = 0.25 * x1 + 0.5 * cx + 0.25 * x2
    mid_y = 0.25 * y1 + 0.5 * cy + 0.25 * y2

    path =
      "M #{Float.round(x1 * 1.0, 1)} #{Float.round(y1 * 1.0, 1)} Q #{Float.round(cx, 1)} #{Float.round(cy, 1)} #{Float.round(x2 * 1.0, 1)} #{Float.round(y2 * 1.0, 1)}"

    {path, mid_x, mid_y}
  end

  defp channel_category(:verify), do: :verify
  defp channel_category(kind) when kind in [:question, :critique], do: :exchange
  defp channel_category(kind) when kind in [:proposal, :answer, :summary], do: :deliverable
  defp channel_category(_), do: :steer

  # -- Formatting & Metadata Helpers -----------------------------------------

  def format_tokens(n) when is_integer(n) and n >= 999_950,
    do: "#{Float.round(n / 1_000_000, 1)}M"

  def format_tokens(n) when is_integer(n) and n >= 10_000,
    do: "#{Float.round(n / 1_000, 1)}k"

  def format_tokens(n) when is_integer(n), do: Integer.to_string(n)
  def format_tokens(_), do: "0"

  def headline(body, max_len \\ 96) do
    body
    |> to_string()
    |> String.replace(~r/[#*`>\[\]]+/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, max_len)
  end

  defp route_label(%{recipients: []}), do: "→ board"

  defp route_label(%{recipients: recipients}) do
    "→ " <> Enum.map_join(recipients, ", ", &("@" <> &1))
  end

  defp kind_label(:proposal), do: "Deliverable"
  defp kind_label(:answer), do: "Answer"
  defp kind_label(:search), do: "Search"
  defp kind_label(:critique), do: "Critique"
  defp kind_label(:question), do: "Question"
  defp kind_label(:verify), do: "Verdict"
  defp kind_label(:task), do: "Brief"
  defp kind_label(:summary), do: "Report"
  defp kind_label(_), do: "Status"

  defp kind_chip_class(kind) when kind in [:proposal, :answer, :summary],
    do: "bg-done/10 text-done"

  defp kind_chip_class(:search), do: "bg-working/10 text-working"
  defp kind_chip_class(:verify), do: "bg-accent/15 text-accent-text"
  defp kind_chip_class(kind) when kind in [:question, :critique], do: "bg-waiting/10 text-waiting"
  defp kind_chip_class(_), do: "bg-white/[.05] text-ink-3"

  defp tokens(%{tokens_in: i, tokens_out: o}) when i + o > 0, do: "#{format_tokens(i + o)} tok"
  defp tokens(_), do: ""

  defp taint_label(:untrusted), do: "untrusted web source"
  defp taint_label(:derived), do: "derived from web search"
  defp taint_label(_), do: ""

  defp iso_utc(nil), do: nil

  defp iso_utc(dt) do
    case localize(dt) do
      nil -> nil
      utc -> DateTime.to_iso8601(utc)
    end
  end

  defp clock(nil), do: "--:--"

  defp clock(dt) do
    case localize(dt) do
      nil -> "--:--"
      utc -> Calendar.strftime(utc, "%H:%M:%S UTC")
    end
  end

  defp relative(nil), do: ""

  defp relative(dt) do
    unix =
      case localize(dt) do
        nil -> System.system_time(:second)
        utc -> DateTime.to_unix(utc)
      end

    diff = System.system_time(:second) - unix

    cond do
      diff < 10 -> "now"
      diff < 60 -> "#{diff}s"
      diff < 3_600 -> "#{div(diff, 60)}m"
      diff < 86_400 -> "#{div(diff, 3_600)}h"
      true -> "#{div(diff, 86_400)}d"
    end
  end

  defp iso_timestamp(nil), do: nil

  defp iso_timestamp(dt) do
    case localize(dt) do
      nil -> nil
      utc -> DateTime.to_iso8601(utc)
    end
  end

  defp localize(%DateTime{} = dt) do
    case DateTime.shift_zone(dt, "Etc/UTC") do
      {:ok, utc} -> utc
      _ -> dt
    end
  end

  defp localize(%NaiveDateTime{} = naive) do
    DateTime.from_naive!(naive, "Etc/UTC")
  end

  defp localize(_), do: nil

  defp pad(seq) when is_integer(seq), do: seq |> Integer.to_string() |> String.pad_leading(3, "0")
  defp pad(_), do: "000"

  defp agent_color(nil), do: "#2F5B7A"
  defp agent_color(%{color: color}) when is_binary(color), do: color
  defp agent_color(_), do: "#2F5B7A"
end
