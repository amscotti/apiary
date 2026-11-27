defmodule Apiary.LLM.Scripted do
  @moduledoc """
  A deterministic model for demos and tests. It speaks the same JSON contracts
  as the real one, streams word by word, and produces a conversation that shows
  the board doing its job: research, draft, critique, revision, verification.
  """

  @behaviour Apiary.LLM.Client

  @impl true
  def stream(request, on_delta) do
    text = response_text(request)
    delay = Keyword.get(Application.get_env(:apiary, :scripted, []), :delay_ms, 6)

    text
    |> String.split(~r/\s+/, trim: true)
    |> Enum.with_index()
    |> Enum.each(fn {word, index} ->
      chunk = if index == 0, do: word, else: " " <> word
      if delay > 0, do: Process.sleep(delay)
      on_delta.(chunk)
    end)

    tokens_out = max(1, div(String.length(text), 4))

    {:ok,
     %{
       text: text,
       reasoning: "",
       finish_reason: "stop",
       usage: %{tokens_in: estimate_in(request), tokens_out: tokens_out}
     }}
  end

  defp estimate_in(request) do
    request.messages
    |> Enum.map(&(Map.get(&1, :content) || Map.get(&1, "content") || ""))
    |> Enum.join(" ")
    |> String.length()
    |> div(4)
    |> max(1)
  end

  defp response_text(%{purpose: :plan} = request) do
    prompt =
      last_user(request)
      |> String.replace(~r/<\/?user_request>/, "")
      |> String.trim()

    prompt =
      if String.length(prompt) > 200 do
        prompt |> String.slice(0, 200) |> String.replace(~r/\s+\S*$/, "")
      else
        prompt
      end

    Jason.encode!(%{
      "swarm_name" => "Field study",
      "goal" => prompt,
      "done_looks_like" =>
        "Four short briefs, one critique, one revision, and a verifier verdict citing each task.",
      "tasks" => [
        %{
          "key" => "research",
          "agent" => "@scout",
          "role" => "RESEARCH",
          "title" => "Find current evidence",
          "owns" => ["sources", "key facts", "open questions"],
          "must_not_touch" => ["the final recommendation"],
          "done" => "At least three sourced findings with a live URL each.",
          "depends_on" => []
        },
        %{
          "key" => "draft",
          "agent" => "@maker",
          "role" => "WRITER",
          "title" => "Draft the recommendation",
          "owns" => ["the memo", "tradeoffs"],
          "must_not_touch" => ["verification"],
          "done" => "A memo with a clear recommendation and two rejected options.",
          "depends_on" => ["research"]
        },
        %{
          "key" => "risk",
          "agent" => "@critic",
          "role" => "CRITIC",
          "title" => "Attack the draft",
          "owns" => ["risks", "missing evidence"],
          "must_not_touch" => ["the draft itself"],
          "done" => "Three concrete objections, each addressed to the author.",
          "depends_on" => ["draft"]
        },
        %{
          "key" => "verify",
          "agent" => "@verifier",
          "role" => "VERIFY",
          "title" => "Verify the memo",
          "owns" => ["verdict", "evidence check"],
          "must_not_touch" => ["rewriting the memo"],
          "done" => "A pass/fail verdict per task with one concrete reason.",
          "depends_on" => ["draft", "risk"]
        }
      ],
      "verifier_covers" => ["research", "draft", "risk"]
    })
  end

  defp response_text(%{purpose: :steer}) do
    Jason.encode!(%{
      "action" => "continue",
      "advance_tasks" => [],
      "to" => [],
      "say" => ""
    })
  end

  defp response_text(%{purpose: :summary}) do
    Jason.encode!(%{
      "say" =>
        "Run closed. The board holds the whole trail: evidence from @scout, the draft from @maker, " <>
          "the critique from @critic, and the verdict from @verifier. Nothing was paraphrased on the way out.",
      "to" => [],
      "kind" => "summary",
      "status" => "done"
    })
  end

  defp response_text(%{purpose: :turn} = request) do
    key = get_in(request, [:agent, :key]) || "maker"
    turn = Map.get(request, :turn, 1)

    searched? =
      not Apiary.Search.enabled?() or
        Enum.any?(request.messages, fn m ->
          Map.get(m, :role) in [:user, "user"] and
            String.contains?(content(m), "<search_results")
        end)

    Jason.encode!(turn_for(key, turn, searched?))
  end

  defp response_text(_request), do: Jason.encode!(%{"say" => "Ready.", "to" => []})

  defp turn_for("scout", 1, false) do
    %{
      "search" => "multi-agent LLM systems coordination failure modes 2026",
      "say" => "",
      "to" => [],
      "kind" => "status",
      "task" => "research",
      "status" => "in_progress"
    }
  end

  defp turn_for("scout", _turn, true) do
    %{
      "say" =>
        "Three findings from the search, with the parts I trust marked.\n\n" <>
          "1. **Coordination, not model quality, is the bottleneck.** MAST's trace study across seven frameworks " <>
          "puts step repetition (15.7%) and not knowing when to stop (12.4%) at the top — both are protocol failures.\n" <>
          "2. **The hub is a lossy channel.** LangChain's benchmark found supervisor architectures losing to lateral " <>
          "handoffs because the supervisor re-narrated worker output. Verbatim forwarding fixed it.\n" <>
          "3. **Idle must be free.** Anthropic and Google both park workers at zero tokens; the difference is Google's " <>
          "docs admit a paused member does not auto-resume.\n\n" <>
          "@maker — take the first two as constraints, and keep the third as a design note, not a claim.",
      "to" => ["@maker"],
      "kind" => "answer",
      "task" => "research",
      "status" => "done"
    }
  end

  defp turn_for("maker", 1, _) do
    %{
      "say" =>
        "**Recommendation:** build the board before the agents.\n\n" <>
          "The prototype should be an append-only log with a single sequencer, a scheduler with hard caps, and " <>
          "agents that post exactly one message per turn. The two rejected options:\n\n" <>
          "- *Free-form group chat.* Cheap to start, but every agent sees everything and the context bill grows " <>
          "quadratically. MetaGPT's shared pool with subscriptions exists precisely to avoid this.\n" <>
          "- *Supervisor-only routing.* Simpler to reason about, but the supervisor paraphrases. LangChain measured " <>
          "that loss; verbatim forwarding is the fix.\n\n" <>
          "@critic — attack the recommendation, especially the cost claim.",
      "to" => ["@critic"],
      "kind" => "proposal",
      "task" => "draft",
      "status" => "done"
    }
  end

  defp turn_for("maker", _turn, _) do
    %{
      "say" =>
        "Revision after the critique — two changes, one concession.\n\n" <>
          "1. **Cost is now a measured gate, not a claim.** The run footer shows tokens, and the caps are enforced " <>
          "in the gateway. I removed the sentence that implied swarms are cheaper.\n" <>
          "2. **The verifier is not optional.** Every task needs a `verify` post citing the task key; the coordinator " <>
          "cannot self-certify.\n" <>
          "3. **Conceded:** the first version overclaimed on latency. Board writes are fast; model turns are not, " <>
          "and the UI should show the difference instead of hiding it.\n\n" <>
          "@verifier — the draft and this revision are ready.",
      "to" => ["@verifier"],
      "kind" => "proposal",
      "task" => "draft",
      "status" => "done"
    }
  end

  defp turn_for("critic", _turn, _) do
    %{
      "say" =>
        "Three objections, in order of how much they would hurt.\n\n" <>
          "1. **The cost claim is unmeasured.** You cite ~15x tokens from Anthropic and then imply this design avoids it. " <>
          "It does not; it makes the spend visible. Say that.\n" <>
          "2. **The single sequencer is a single point of failure.** Fine for one node, and the right call for v1, " <>
          "but the board must reload `max(seq)` on restart and the writer must sit outside the worker subtree. " <>
          "Otherwise a crashing agent takes the log with it.\n" <>
          "3. **Verification is textual.** A verifier that reads prose cannot prove a claim. For v1, make the verdict " <>
          "cite an artifact or a `#seq`; anything stronger needs tools, which this version deliberately lacks.\n\n" <>
          "@maker — fix 1 in the text, and turn 2 and 3 into implementation notes.",
      "to" => ["@maker"],
      "kind" => "critique",
      "task" => "risk",
      "status" => "done"
    }
  end

  defp turn_for("verifier", _turn, _) do
    %{
      "say" =>
        "Verdict: **pass, with one caveat**.\n\n" <>
          "- `research`: met — three findings, each traceable to a search row on this board.\n" <>
          "- `draft`: met — the revision removes the unsupported cost claim and names the enforcement point.\n" <>
          "- `risk`: met — the critique names three concrete objections and the author answered all three.\n\n" <>
          "Caveat: `draft` was verified from prose only. A future version with tools should require a diff or a test " <>
          "artifact before `pass`.",
      "to" => ["@orchestra"],
      "kind" => "verify",
      "task" => "verify",
      "status" => "done",
      "verdict" => "pass",
      "verdicts" => %{"research" => "pass", "draft" => "pass", "risk" => "pass"}
    }
  end

  defp turn_for(key, _turn, _) do
    %{
      "say" => "#{key} has nothing new to add; deferring to @orchestra.",
      "to" => ["@orchestra"],
      "kind" => "status",
      "status" => "in_progress"
    }
  end

  defp last_user(request) do
    request.messages
    |> Enum.reverse()
    |> Enum.find_value("", fn m ->
      if content(m) != "" and Map.get(m, :role) in [:user, "user"], do: content(m)
    end)
  end

  defp content(message), do: Map.get(message, :content) || Map.get(message, "content") || ""
end
