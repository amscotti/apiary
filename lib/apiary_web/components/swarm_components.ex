defmodule ApiaryWeb.SwarmComponents do
  @moduledoc "Presentational components for the landing, roster, board and detail pane."

  use Phoenix.Component

  import Bitwise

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

  attr :agent, :map, required: true
  attr :selected, :boolean, default: false
  attr :run_status, :atom, default: :running

  def agent_card(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="select_agent"
      phx-value-key={@agent.key}
      class={[
        "group relative flex w-full items-center gap-2.5 rounded-lg px-2 py-2 text-left transition-colors duration-100",
        if(@selected, do: "bg-white/[.055]", else: "hover:bg-white/[.03]")
      ]}
      data-selected={@selected}
    >
      <span
        :if={@selected}
        class="absolute inset-y-2 left-0 w-0.5 rounded-full bg-accent"
        aria-hidden="true"
      />
      <span class="relative">
        <.avatar name={@agent.name} color={@agent.color} size={24} />
        <.status_dot status={@agent.status} class="absolute -bottom-0.5 -right-0.5" />
      </span>

      <span class="min-w-0 flex-1">
        <span class="flex items-center gap-1.5">
          <span class="truncate text-[13px] font-medium leading-4 text-ink">{@agent.name}</span>
          <span class="rounded bg-white/[.04] px-1.5 py-px text-[10px] font-semibold uppercase tracking-[.08em] text-ink-3">
            {role_label(@agent)}
          </span>
        </span>
        <span class="mt-0.5 block truncate text-[11.5px] leading-4 text-ink-3">
          {@agent.activity || "Waiting"}
        </span>
      </span>

      <span class="w-8 shrink-0" aria-hidden="true">
        <span class="block h-[3px] w-8 overflow-hidden rounded-full bg-white/10">
          <span
            class="block h-full rounded-full bg-accent transition-[width] duration-300"
            style={"width: #{meter_width(@agent)}%"}
          />
        </span>
      </span>
    </button>
    """
  end

  defp role_label(%{role: :coordinator}), do: "Coord"
  defp role_label(%{role: :verifier}), do: "Verify"

  defp role_label(%{meta: meta}) when is_map(meta) do
    case Map.get(meta, "role_chip") do
      chip when is_binary(chip) and chip != "" -> chip |> String.upcase() |> String.slice(0, 8)
      _ -> "Worker"
    end
  end

  defp role_label(_), do: "Worker"

  defp meter_width(agent) do
    used = (agent.tokens_in || 0) + (agent.tokens_out || 0)
    max = 20_000
    min(100, round(used / max * 100))
  end

  attr :message, :map, required: true
  attr :agent, :map, default: nil

  def message_row(assigns) do
    ~H"""
    <details
      id={"m-#{@message.seq}"}
      class={[
        "group border-b border-line-soft/70 msg-enter",
        @message.kind == :search && "bg-white/[.012]",
        @message.kind == :verify && "bg-done/[.025]"
      ]}
      data-msg={@message.seq}
    >
      <summary class="grid cursor-pointer list-none grid-cols-[38px_40px_20px_1fr_34px] items-center gap-x-2 px-4 py-2.5 hover:bg-white/[.02]">
        <span class="text-right font-mono text-[11px] tabular-nums text-ink-4">
          #{pad(@message.seq)}
        </span>
        <span class="font-mono text-[11px] tabular-nums text-ink-4">{clock(@message.inserted_at)}</span>
        <.avatar
          name={@message.sender_name || @message.sender_key}
          color={agent_color(@agent)}
          size={20}
        />
        <span class="flex min-w-0 items-baseline gap-1.5">
          <span class="truncate text-[13px] font-medium text-ink">{@message.sender_name ||
            @message.sender_key}</span>
          <span class="truncate text-[11px] text-ink-3">{recipients(@message)}</span>
          <span :if={@message.kind in [:search, :verify]} class={kind_chip_class(@message.kind)}>
            {kind_label(@message.kind)}
          </span>
        </span>
        <span class="text-right font-mono text-[10.5px] text-ink-4">{relative(@message.inserted_at)}</span>
        <span class="col-span-4 col-start-3 mt-1 truncate text-[13px] leading-5 text-ink-2 group-open:hidden">
          {preview(@message.body)}
        </span>
      </summary>

      <div class="px-4 pb-4 pl-[102px] pr-6">
        <div class="markdown max-w-[74ch] text-[13.5px] leading-[1.65] text-ink-2">
          {Markdown.render(@message.body)}
        </div>
        <div class="mt-2 flex items-center gap-3 font-mono text-[10.5px] text-ink-4">
          <span>{tokens(@message)}</span>
          <span :if={@message.taint != :trusted} class="text-waiting/90">
            {taint_label(@message.taint)}
          </span>
          <button
            type="button"
            class="opacity-0 transition-opacity group-hover:opacity-100 hover:text-ink-2"
            phx-click="quote"
            phx-value-seq={@message.seq}
          >
            quote
          </button>
        </div>
      </div>
    </details>
    """
  end

  attr :draft, :map, required: true
  attr :agent, :map, default: nil

  def draft_row(assigns) do
    ~H"""
    <div class="draft-enter border-b border-line-soft/50 bg-accent/[.02] px-4 py-2.5">
      <div class="flex items-center gap-2">
        <.avatar name={@draft.name} color={agent_color(@agent)} size={20} />
        <span class="text-[13px] font-medium text-ink">{@draft.name}</span>
        <span class="text-[11px] text-ink-3">is writing…</span>
        <span class="ml-auto font-mono text-[10.5px] text-ink-4">live</span>
      </div>
      <p class="mt-1.5 max-h-24 overflow-hidden whitespace-pre-line pl-[28px] text-[13px] leading-5 text-ink-2 caret">
        {String.slice(@draft.text, -900, 900)}
      </p>
    </div>
    """
  end

  attr :tasks, :list, required: true

  def plan_checklist(assigns) do
    ~H"""
    <ul class="space-y-1.5">
      <li :for={task <- @tasks} class="flex items-start gap-2 text-[12px] leading-5">
        <span class={check_class(task.status)}>
          {check_glyph(task.status)}
        </span>
        <span class="min-w-0">
          <span class={["text-ink-2", task.status == :done && "text-ink-3"]}>{task.title}</span>
          <span class="ml-1 font-mono text-[10px] text-ink-4">@{task.assignee_key}</span>
        </span>
      </li>
    </ul>
    """
  end

  defp check_class(:done), do: "mt-0.5 text-done"
  defp check_class(:failed), do: "mt-0.5 text-failed"
  defp check_class(:awaiting_verify), do: "mt-0.5 text-waiting"
  defp check_class(_), do: "mt-0.5 text-ink-4"

  defp check_glyph(:done), do: "✓"
  defp check_glyph(:failed), do: "✕"
  defp check_glyph(:awaiting_verify), do: "◐"
  defp check_glyph(_), do: "○"

  defp recipients(%{recipients: []}), do: "→ board"

  defp recipients(%{recipients: recipients}) do
    "→ " <> Enum.map_join(recipients, ", ", &("@" <> &1))
  end

  defp kind_label(:search), do: "search"
  defp kind_label(:verify), do: "verdict"

  defp kind_chip_class(:search),
    do: "rounded bg-white/[.05] px-1.5 py-px text-[9.5px] uppercase tracking-[.08em] text-ink-4"

  defp kind_chip_class(:verify),
    do: "rounded bg-done/10 px-1.5 py-px text-[9.5px] uppercase tracking-[.08em] text-done"

  defp preview(body) do
    body
    |> to_string()
    |> String.replace(~r/[#*`>\-]+/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 150)
  end

  defp tokens(%{tokens_in: i, tokens_out: o}) when i + o > 0, do: "#{i + o} tok"
  defp tokens(_), do: ""

  defp taint_label(:untrusted), do: "untrusted source"
  defp taint_label(:derived), do: "derived from untrusted"
  defp taint_label(_), do: ""

  defp clock(nil), do: "--:--"

  defp clock(dt) do
    case localize(dt) do
      nil -> "--:--"
      local -> Calendar.strftime(local, "%H:%M")
    end
  end

  defp relative(nil), do: ""

  defp relative(dt) do
    unix =
      case localize(dt) do
        nil -> System.system_time(:second)
        local -> DateTime.to_unix(local)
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

  defp localize(%DateTime{} = dt) do
    case DateTime.shift_zone(dt, "America/New_York") do
      {:ok, local} -> local
      _ -> dt
    end
  end

  defp localize(%NaiveDateTime{} = naive) do
    naive |> DateTime.from_naive!("Etc/UTC") |> localize()
  end

  defp localize(_), do: nil

  defp pad(seq) when is_integer(seq), do: seq |> Integer.to_string() |> String.pad_leading(3, "0")
  defp pad(_), do: "000"

  defp agent_color(nil), do: "#2F5B7A"
  defp agent_color(%{color: color}) when is_binary(color), do: color
  defp agent_color(_), do: "#2F5B7A"
end
