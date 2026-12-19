defmodule Apiary.Swarm.FollowupAndTurnTest do
  use Apiary.DataCase, async: false

  alias Apiary.{Artifacts, Board, Repo, Runs}
  alias Apiary.Runs.Task
  alias Apiary.Swarm.{Prompts, Turn}

  defmodule StubLLM do
    @behaviour Apiary.LLM.Client

    def set(fun), do: Application.put_env(:apiary, :followup_llm_handler, fun)
    def reset_calls, do: Application.put_env(:apiary, :followup_llm_calls, [])

    def calls do
      Application.get_env(:apiary, :followup_llm_calls, []) |> Enum.reverse()
    end

    @impl true
    def stream(request, _on_delta) do
      call = {request.purpose, get_in(request, [:agent, :key])}
      existing = Application.get_env(:apiary, :followup_llm_calls, [])
      Application.put_env(:apiary, :followup_llm_calls, [call | existing])

      handler = Application.get_env(:apiary, :followup_llm_handler)

      case handler.(request) do
        {:error, _} = err ->
          err

        text when is_binary(text) ->
          {:ok,
           %{
             text: text,
             reasoning: "",
             finish_reason: "stop",
             usage: %{tokens_in: 10, tokens_out: 8}
           }}
      end
    end
  end

  setup do
    prev_llm = Application.get_env(:apiary, :llm)
    prev_backoff = Application.get_env(:apiary, :verify_backoff_ms)
    prev_reap = Application.get_env(:apiary, :run_reap_ms)
    prev_scripted = Application.get_env(:apiary, :scripted)
    prev_artifacts = Application.get_env(:apiary, :artifacts_root)
    prev_handler = Application.get_env(:apiary, :followup_llm_handler)
    prev_calls = Application.get_env(:apiary, :followup_llm_calls)

    tmp_artifacts =
      Path.join(System.tmp_dir!(), "apiary_followup_#{System.unique_integer([:positive])}")

    StubLLM.reset_calls()
    Application.put_env(:apiary, :llm, client: StubLLM, model: "deepseek-flash")
    Application.put_env(:apiary, :verify_backoff_ms, 10)
    Application.put_env(:apiary, :artifacts_root, tmp_artifacts)

    on_exit(fn ->
      File.rm_rf(tmp_artifacts)
      restore_env(:llm, prev_llm)
      restore_env(:verify_backoff_ms, prev_backoff)
      restore_env(:run_reap_ms, prev_reap)
      restore_env(:scripted, prev_scripted)
      restore_env(:artifacts_root, prev_artifacts)
      restore_env(:followup_llm_handler, prev_handler)
      restore_env(:followup_llm_calls, prev_calls)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:apiary, key)
  defp restore_env(key, val), do: Application.put_env(:apiary, key, val)

  defp await_run_complete(public_id) do
    if Runs.get_run_by_public_id!(public_id).status == :complete do
      :ok
    else
      assert_receive {:run_status, %{status: :complete}}, 5_000
    end
  end

  test "follow-up rework reopens tasks, adds new parallel researcher, re-verifies, and updates report.md" do
    StubLLM.set(fn
      %{purpose: :plan} ->
        Jason.encode!(%{
          "swarm_name" => "Vehicle Picker",
          "goal" => "Find best midsize SUV",
          "tasks" => [
            %{
              "key" => "specs",
              "agent" => "@scout",
              "role" => "RESEARCH",
              "title" => "Check specs",
              "depends_on" => []
            },
            %{
              "key" => "recommend",
              "agent" => "@maker",
              "role" => "WRITER",
              "title" => "Write recommendation",
              "depends_on" => ["specs"]
            }
          ]
        })

      %{purpose: :turn, agent: %{key: "verifier"}} ->
        Jason.encode!(%{
          "kind" => "verify",
          "to" => ["@orchestra"],
          "status" => "done",
          "verdicts" => %{"specs" => "pass", "recommend" => "pass"},
          "say" => "Initial pass."
        })

      %{purpose: :turn} = r ->
        Jason.encode!(%{
          "task" => r.task.key,
          "kind" => "proposal",
          "status" => "done",
          "to" => [],
          "search" => [],
          "say" => String.duplicate("Initial verified finding for #{r.task.key}. ", 5)
        })

      %{purpose: :summary} ->
        "# First Report"
    end)

    {:ok, run} = Runs.start_run("Best midsize SUV", mode: :live)
    on_exit(fn -> Runs.stop_run(run.public_id) end)
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run.public_id))

    await_run_complete(run.public_id)
    assert {:ok, "# First Report\n\n## Sources" <> _} = Artifacts.read(run, "report.md")

    StubLLM.set(fn
      %{purpose: :followup} ->
        Jason.encode!(%{
          "action" => "rework",
          "directive" => "Focus on 2018-2023 hybrids with >= 25 MPG",
          "reopen_tasks" => ["specs"],
          "task_updates" => %{
            "specs" => "Filter strictly to 2018-2023 models"
          },
          "new_tasks" => [
            %{
              "key" => "mpg-research",
              "agent" => "@scout-mpg",
              "role" => "RESEARCH",
              "title" => "Research MPG data",
              "owns" => ["fuel economy"],
              "must_not_touch" => ["final recommendation"],
              "done" => "MPG table for 2018-2023 hybrids",
              "depends_on" => []
            }
          ],
          "say" => "Reopening @scout and @maker, plus adding @scout-mpg for fuel economy."
        })

      %{purpose: :turn, agent: %{key: "verifier"}} ->
        Jason.encode!(%{
          "kind" => "verify",
          "to" => ["@orchestra"],
          "status" => "done",
          "verdicts" => %{
            "specs" => "pass",
            "recommend" => "pass",
            "mpg-research" => "pass"
          },
          "say" => "Updated research, MPG data, and recommendation verified."
        })

      %{purpose: :turn} = r ->
        Jason.encode!(%{
          "task" => r.task.key,
          "kind" => "proposal",
          "status" => "done",
          "to" => [],
          "search" => [],
          "say" => String.duplicate("Updated hybrid finding for #{r.task.key}. ", 5)
        })

      %{purpose: :summary} ->
        "# Updated Second Report"
    end)

    assert {:ok, _} =
             Board.append(run.public_id, "you", %{
               kind: :question,
               body: "Update to focus on 2018-2023 models with better gas mileage"
             })

    assert_receive {:run_status, %{status: :running}}, 3_000
    assert_receive {:run_status, %{status: :complete}}, 5_000

    final = Runs.get_run_by_public_id!(run.public_id)
    assert final.status == :complete
    assert get_in(final.meta || %{}, ["followup_request"]) =~ "2018-2023"

    tasks = Runs.list_tasks(final.id)
    assert Enum.any?(tasks, &(&1.key == "mpg-research" and &1.status == :done))
    assert Enum.all?(tasks, &(&1.status == :done))
    assert Repo.get_by!(Task, run_id: final.id, key: "recommend").status == :done

    summaries =
      Runs.list_messages(final.id)
      |> Enum.filter(&(&1.kind == :summary))

    assert length(summaries) == 2

    assert {:ok, "# Updated Second Report\n\n## Sources" <> _} =
             Artifacts.read(final, "report.md")

    assert {:ok, "# First Report\n\n## Sources" <> _} = Artifacts.read(final, "report-v1.md")
    assert final.meta["report_revision"] == 2
  end

  test "reaped completed run resumes cleanly via Runs.resume_run/1 and processes follow-up rework" do
    Application.put_env(:apiary, :run_reap_ms, 30)
    Application.put_env(:apiary, :scripted, delay_ms: 0)

    {:ok, run} = Runs.start_run("Resume test swarm", mode: :demo)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run.public_id))
    await_run_complete(run.public_id)

    [{sup_pid, _}] = Registry.lookup(Apiary.RunRegistry, {:sup, run.public_id})
    ref = Process.monitor(sup_pid)
    assert_receive {:DOWN, ^ref, :process, ^sup_pid, _reason}, 5_000
    refute Board.alive?(run.public_id)

    Application.put_env(:apiary, :run_reap_ms, 5_000)

    assert {:ok, resumed} = Runs.resume_run(run.public_id)
    assert resumed.status == :complete
    assert Board.alive?(run.public_id)

    assert {:ok, _} =
             Board.append(run.public_id, "you", %{
               kind: :question,
               body: "Please update the report with newer figures"
             })

    assert_receive {:run_status, %{status: :running}}, 3_000
    assert_receive {:run_status, %{status: :complete}}, 5_000

    final = Runs.get_run_by_public_id!(run.public_id)
    assert final.status == :complete

    summaries =
      Runs.list_messages(final.id)
      |> Enum.filter(&(&1.kind == :summary))

    assert length(summaries) == 2
  end

  test "Prompts.plan_messages/2 encourages parallel RESEARCH agents for multi-faceted prompts" do
    [%{content: sys} | _] = Prompts.plan_messages("Compare 2018-2023 SUVs by safety and MPG", 6)
    assert sys =~ "parallel `RESEARCH` agents"
    assert sys =~ "@scout-specs"
    assert sys =~ "@scout-pricing"
    assert sys =~ ~s("depends_on": [])
  end

  test "Turn.parse/1 extracts queries from <tool_use> tags and strips XML from say" do
    raw = """
    Let me gather fuel economy data.
    <tool_use name="search" input="{"queries": ["2020 Subaru Outback MPG", "2020 Mazda CX-5 MPG"]}"/>
    Here is preliminary context.
    """

    turn = Turn.parse(raw)
    assert turn.searches == ["2020 Subaru Outback MPG", "2020 Mazda CX-5 MPG"]
    refute turn.say =~ "tool_use"
    assert turn.say =~ "Here is preliminary context."

    json_wrapped =
      Jason.encode!(%{
        "task" => "research",
        "kind" => "status",
        "status" => "in_progress",
        "say" =>
          ~s|Checking sources <tool_use name="search" input="{&quot;queries&quot;: [&quot;RAV4 Hybrid MPG&quot;]}"/> next.|
      })

    wrapped_turn = Turn.parse(json_wrapped)
    assert wrapped_turn.searches == ["RAV4 Hybrid MPG"]
    refute wrapped_turn.say =~ "tool_use"
    assert wrapped_turn.say == "Checking sources  next."
  end
end
