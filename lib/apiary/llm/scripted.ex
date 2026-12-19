defmodule Apiary.LLM.Scripted do
  @moduledoc """
  One fixed decision memo and budget follow-up for offline demos and tests.
  The content is scripted, but the conductor schedules the work, returns the
  rejected draft for revision and publishes the Markdown report as usual.
  """

  @behaviour Apiary.LLM.Client

  alias Apiary.Search.Stub

  @revision "**Revision: measure savings before rollout.**"

  def example_prompt do
    "Compare three approaches to durable agent orchestration and write a decision memo with a risks section. Done means: a recommendation, two rejected options, and sources."
  end

  def example_followup do
    "Cap the pilot at twice the single-agent token budget. What happens if we hit the limit?"
  end

  @impl true
  def stream(request, on_delta) do
    text = response_text(request)
    delay = Keyword.get(Application.get_env(:apiary, :scripted, []), :delay_ms, 6)

    # Preserve Markdown line breaks in the streamed sample report.
    Regex.scan(~r/\s*\S+/u, text)
    |> Enum.each(fn [chunk] ->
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

  defp response_text(%{purpose: :plan}) do
    Jason.encode!(%{
      "swarm_name" => "Agent orchestration · Scripted demo",
      "goal" => example_prompt(),
      "done_looks_like" =>
        "A sourced decision memo with two rejected options, failure safeguards and a measurable pilot.",
      "tasks" => [
        %{
          "key" => "research",
          "agent" => "@scout",
          "role" => "RESEARCH",
          "title" => "Trace failures at agent handoffs",
          "owns" => ["coordination failures", "handoff evidence"],
          "must_not_touch" => ["the final recommendation"],
          "done" => "Cite two failure modes and propose a safeguard for each.",
          "depends_on" => []
        },
        %{
          "key" => "cost",
          "agent" => "@analyst",
          "role" => "RESEARCH",
          "title" => "Check the cost of parallel research",
          "owns" => ["token usage", "comparison baseline"],
          "must_not_touch" => ["the final recommendation"],
          "done" => "Cite a token comparison and explain what it cannot establish.",
          "depends_on" => []
        },
        %{
          "key" => "draft",
          "agent" => "@maker",
          "role" => "WRITER",
          "title" => "Write the orchestration decision memo",
          "owns" => ["final recommendation", "tradeoffs", "pilot design"],
          "must_not_touch" => ["verification"],
          "done" => "Choose one design, reject two and specify how to test the cost claim.",
          "depends_on" => ["research", "cost"]
        },
        %{
          "key" => "risk",
          "agent" => "@critic",
          "role" => "CRITIC",
          "title" => "Stress-test the pilot",
          "owns" => ["risks", "missing evidence"],
          "must_not_touch" => ["the draft itself"],
          "done" => "Identify a failure scenario and a concrete test for the proposed design.",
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
          "depends_on" => ["research", "cost", "draft", "risk"]
        }
      ],
      "verifier_covers" => ["research", "cost", "draft", "risk"]
    })
  end

  defp response_text(%{purpose: :followup}) do
    Jason.encode!(%{
      "action" => "rework",
      "directive" => example_followup(),
      "reopen_tasks" => ["research", "cost", "draft", "risk"],
      "task_updates" => %{
        "research" => "Define what work survives a budget stop.",
        "cost" => "Calculate the cap for a sample brief.",
        "draft" => "Specify when to stop dispatching work and how to fall back.",
        "risk" => "Test whether parallel calls can jointly exceed the cap."
      },
      "new_tasks" => [],
      "say" =>
        "**Scripted follow-up:** Can the pilot run on 2× a single agent's token budget? @scout and @analyst will check the fallback and the numbers before @maker and @critic update the memo."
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

  defp response_text(%{purpose: :summary} = request) do
    """
    # Decision memo: durable agent orchestration

    *Scripted demo · Sample evidence, not a live search.*

    **Recommendation: pilot a shared, append-only board.** Give each task one owner. Workers post their findings once; the writer reads the original evidence and a separate reviewer can return a draft for revision. After a restart, resume from the last accepted post instead of repeating the whole job.

    ## Why reject the alternatives?

    - **Group chat** is easy to start, but a transcript alone doesn't say which tasks are finished. [MAST](#{Stub.url(:mast)}) documents repeated work and missed stopping conditions. Require a recorded verdict before closing a task.
    - **Supervisor-only routing** gives one agent control, but each retelling can drop a caveat. [LangChain's handoff benchmark](#{Stub.url(:handoffs)}) illustrates the risk. Let the supervisor assign work and pass a reference to the original answer.

    ## Risks and pilot

    **Recovery.** A crash between a write and its acknowledgement can cause a duplicate. Retry with the same task and attempt ID. Stop the pilot if a restart loses a finding or accepts one twice.

    **Cost.** [Anthropic](#{Stub.url(:tokens)}) reports about 15× the tokens of a typical chat interaction for multi-agent research. That comparison doesn't establish savings against a single research agent.

    Replay 20 briefs with both designs. Count input and output tokens, including retries, and have a blind reviewer check the citations. Expand only if the board produces more fully supported memos than the single agent and passes the restart test.

    #{budget_policy(followup?(request))}

    *Run closed · Scripted sample. The pilot is proposed; no benchmark was run.*
    """
    |> String.trim()
  end

  defp response_text(%{purpose: :turn} = request) do
    key = get_in(request, [:agent, :key]) || "maker"
    followup? = followup?(request)

    turn =
      cond do
        # A mention is a conversation, not a new deliverable or a verifier round.
        match?(%{task: nil}, request) ->
          post(
            "answer",
            nil,
            "@orchestra",
            "This demo follows a fixed decision memo. Send the budget follow-up to the coordinator after completion."
          )

        # The budget exercise reuses the original evidence.
        key in ["scout", "analyst"] and not followup? and Apiary.Search.enabled?(%{mode: :demo}) and
            not user_context?(request, "<search_results ") ->
          search_turn(key)

        true ->
          turn_for(key, request, followup?)
      end

    Jason.encode!(turn)
  end

  defp response_text(_request), do: Jason.encode!(%{"say" => "Ready.", "to" => []})

  defp budget_policy(false) do
    "**Pilot boundary.** Keep single-agent delivery as the default. Review token use per accepted memo before funding a wider rollout."
  end

  defp budget_policy(true) do
    """
    ## Scripted follow-up: a 2× token ceiling

    **Change:** limit each replay to twice its single-agent baseline. For a 5,000-token baseline, the board gets 10,000 tokens in total. This is a proposed limit, not a measured result.

    1. Reserve 2,000 tokens for one agent to finish from accepted findings. The team shares the other 8,000.
    2. Before dispatch, reserve each call's input and maximum output in one atomic operation, counting all in-flight calls. If the next call won't fit, stop dispatching and switch to the single finisher.
    3. If the reserve is insufficient or the ceiling is reached, make no further calls. Return the saved evidence marked **incomplete** and count the brief as a failed pilot case.
    """
    |> String.trim()
  end

  defp search_turn(key) do
    {task, query} =
      case key do
        "scout" -> {"research", "Multi-agent coordination failures and supervisor handoffs"}
        "analyst" -> {"cost", "Parallel research agents token usage compared with chat"}
      end

    %{search: [query], say: "", to: [], kind: "status", task: task, status: "in_progress"}
  end

  defp turn_for("scout", _, false) do
    post("answer", "research", "@maker", """
    **Keep the finding, not just the conversation.** [MAST](#{Stub.url(:mast)}) identifies repeated steps and missed stops. Give each task an owner and an explicit closing verdict.

    [LangChain](#{Stub.url(:handoffs)}) also found that a supervisor can drop details when paraphrasing. Pass the writer a reference to the original post.
    """)
  end

  defp turn_for("scout", _, true) do
    post("answer", "research", "@maker", """
    **A budget stop must survive a restart.** Record the stop so workers don't repeat work ([MAST](#{Stub.url(:mast)})). Preserve accepted posts verbatim for the finisher so a handoff doesn't lose the citations ([LangChain](#{Stub.url(:handoffs)})).
    """)
  end

  defp turn_for("analyst", _, false) do
    post("answer", "cost", "@maker", """
    **Check the denominator.** [Anthropic](#{Stub.url(:tokens)}) reports about 15× the tokens of a typical chat interaction for multi-agent research. Chat isn't a single agent researching the same brief. We need a matched comparison before we can claim savings.
    """)
  end

  defp turn_for("analyst", _, true) do
    post("answer", "cost", "@maker", """
    **Example budget:** a 5,000-token single-agent brief gives us 10,000 tokens. Reserve 2,000 for a fallback and let the team use 8,000. This 2× limit is a policy choice; [Anthropic's chat comparison](#{Stub.url(:tokens)}) doesn't predict whether we'll fit.
    """)
  end

  defp turn_for("maker", _, true) do
    post("proposal", "draft", "@critic", """
    **Updated pilot.** Keep the board, but limit dispatch to 8,000 of the example 10,000 tokens. Reserve each call's input and maximum output before starting it, including concurrent work. If a call won't fit, use the 2,000-token reserve for a single finisher. At the ceiling, stop and return incomplete evidence.
    """)
  end

  defp turn_for("maker", %{task: %{meta: %{"verifier_feedback" => _}}}, false) do
    post("proposal", "draft", "@verifier", """
    #{@revision} I withdrew the cost claim. As @analyst noted, chat is the wrong baseline. Pilot the shared board instead of group chat or supervisor-only routing, but keep a single agent as the default.

    Replay 20 matched briefs. Compare total tokens per accepted memo, including retries, and have a blind reviewer check citation support. Require more supported memos to expand. Simulate a lost acknowledgement: retry the same task and attempt ID and require exactly one accepted post.
    """)
  end

  defp turn_for("maker", _, false) do
    post("proposal", "draft", "@critic", """
    **First draft: roll out a shared board.** A durable post per task gives us a restart point. Reject group chat because it blurs ownership and supervisor-only routing because paraphrasing can lose evidence.

    Workers can reuse findings, so the board will use fewer tokens than a single research agent. Let's make it the default.
    """)
  end

  defp turn_for("critic", _, false) do
    post("critique", "risk", "@verifier", """
    **Hold the rollout.** A post can save a search and still cost more to read across five agents. The draft promises savings without a matched baseline. Compare complete briefs, including retries.

    Also crash the writer after a post commits but before it receives acknowledgement. Can it retry without duplicating the finding?
    """)
  end

  defp turn_for("critic", _, true) do
    post("critique", "risk", "@verifier", """
    **Concurrency test:** two 5,000-token calls each fit an 8,000-token team allowance, but together they consume the fallback reserve. The draft's pre-dispatch reservations must be atomic: admit one, reject the other, and keep 2,000 tokens for the finisher.
    """)
  end

  defp turn_for("verifier", request, followup?) do
    {verdict, reason} =
      cond do
        followup? ->
          {"pass",
           "**Pass · Updated pilot.** `research` preserves accepted work, `cost` separates the 8,000 and 2,000 token allowances, `draft` defines the stop and `risk` tests concurrent reservations."}

        revised_on_board?(request) ->
          {"pass",
           "**Pass · Revised memo.** `draft` now measures cost on 20 matched briefs and tests duplicate writes. It addresses `risk` without promising savings. The `research` and `cost` citations support the pilot."}

        true ->
          {"fail",
           "**Fail · Return `draft` to @maker.** `research` and `cost` cite handoff and token evidence; `risk` identifies a retry test. The draft promises savings without a baseline. Replace rollout with a measured pilot and specify the retry outcome."}
      end

    post("verify", "verify", "@orchestra", reason)
    |> Map.merge(%{
      verdict: verdict,
      verdicts: %{research: "pass", cost: "pass", draft: verdict, risk: "pass"}
    })
  end

  defp turn_for(key, _, _) do
    post("status", nil, "@orchestra", "#{key} has nothing new to add.")
  end

  defp post(kind, task, recipient, body) do
    %{kind: kind, task: task, to: [recipient], say: String.trim(body), status: "done"}
  end

  defp followup?(request), do: user_context?(request, "<user_followup>")

  defp revised_on_board?(request) do
    Enum.any?(request.messages, fn message ->
      text = content(message)
      String.starts_with?(text, "<board ") and String.contains?(text, @revision)
    end)
  end

  defp user_context?(request, text) do
    Enum.any?(request.messages, fn m ->
      Map.get(m, :role) in [:user, "user"] and String.contains?(content(m), text)
    end)
  end

  defp content(message), do: Map.get(message, :content) || Map.get(message, "content") || ""
end
