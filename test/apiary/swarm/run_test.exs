defmodule Apiary.Swarm.RunTest do
  use Apiary.DataCase

  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.LLM.Scripted

  test "parallel evidence reaches the writer and the revised memo cites both searches" do
    run = complete_demo()
    tasks = Map.new(Runs.list_tasks(run.id), &{&1.key, &1})
    assert tasks["research"].depends_on == []
    assert tasks["cost"].depends_on == []
    assert Enum.sort(tasks["draft"].depends_on) == ["cost", "research"]
    assert tasks["risk"].depends_on == ["draft"]
    assert Enum.all?(tasks, fn {_, task} -> task.status == :done end)

    messages = Runs.list_messages(run.id)
    searches = Enum.filter(messages, &(&1.kind == :search))
    assert Enum.sort(Enum.map(searches, & &1.sender_key)) == ["analyst", "scout"]
    assert [first, revision] = Enum.filter(messages, &(&1.kind == :proposal))

    for key <- ["research", "cost"] do
      evidence = Runs.get_message_by_seq(run.id, tasks[key].result_seq)
      assert evidence.seq < first.seq
      assert "maker" in evidence.recipients
    end

    assert [critique] = Enum.filter(messages, &(&1.kind == :critique))
    assert [rejected, accepted] = Enum.filter(messages, &(&1.kind == :verify))
    assert first.seq < critique.seq and critique.seq < rejected.seq
    assert rejected.meta["verdicts"]["draft"] == "fail"
    assert rejected.seq < revision.seq and revision.seq < accepted.seq
    assert revision.body =~ "20 matched briefs"
    assert tasks["draft"].result_seq == revision.seq
    assert tasks["draft"].verify_attempts == 1

    assert accepted.meta["verdicts"] ==
             %{"research" => "pass", "cost" => "pass", "draft" => "pass", "risk" => "pass"}

    assert [summary] = Enum.filter(messages, &(&1.kind == :summary))
    assert summary.seq > accepted.seq
    assert {:ok, report} = Artifacts.read(run, "report.md")
    assert String.starts_with?(report, "# Decision memo:")
    assert report =~ "Scripted demo"
    assert report =~ "## Risks"
    refute report =~ "will use fewer tokens"

    for search <- searches do
      assert [_ | _] = results = search.meta["results"]
      for result <- results, do: assert(report =~ "](#{result["url"]})")
    end

    assert run.message_count == length(messages)
    assert run.tokens_in + run.tokens_out > 0
  end

  test "a completed demo reopens and replaces the sample report with a budget and fallback" do
    run = complete_demo()
    assert {:ok, original} = Artifacts.read(run, "report.md")
    refute original =~ "2× token ceiling"

    assert {:ok, followup} =
             Board.append(run.public_id, "you", %{
               kind: :question,
               body: Scripted.example_followup()
             })

    assert_receive {:message, %{kind: :summary, seq: seq}} when seq > followup.seq, 5_000
    assert_receive {:run_status, %{status: :complete}}, 5_000
    assert {:ok, updated} = Artifacts.read(run, "report.md")
    assert updated =~ "2× token ceiling"
    assert updated =~ "10,000 tokens"
    assert updated =~ "incomplete"
    assert updated != original

    {updates, _cursor} = Board.fetch_since(run.id, followup.seq)
    assert Enum.any?(updates, &(&1.kind == :proposal and &1.body =~ "2,000-token reserve"))
    assert Enum.any?(updates, &(&1.kind == :verify and &1.meta["verdicts"]["draft"] == "pass"))
  end

  test "refuses an empty prompt" do
    assert {:error, :empty_prompt} = Runs.start_run("   ")
  end

  test "proposal prose mentions do not wake awaiting_verify workers" do
    run = complete_demo()
    messages = Runs.list_messages(run.id)
    assert Enum.any?(messages, &(&1.kind == :proposal and &1.body =~ "@analyst"))
    assert Runs.get_agent(run.id, "analyst").turns_used == 1
  end

  defp complete_demo do
    {:ok, run} = Runs.start_run(Scripted.example_prompt(), mode: :demo)
    on_exit(fn -> Runs.stop_run(run.public_id) end)
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run.public_id))

    unless Runs.get_run!(run.id).status in [:complete, :failed, :capped] do
      assert_receive {:run_status, %{status: status}}
                     when status in [:complete, :failed, :capped],
                     5_000
    end

    run = Runs.get_run!(run.id)
    assert run.status == :complete, "run ended as #{run.status}: #{inspect(run.error)}"
    run
  end
end
