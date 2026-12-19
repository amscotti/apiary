defmodule Apiary.Swarm.ReliabilityTest do
  use Apiary.DataCase, async: false
  @behaviour Apiary.LLM.Client

  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.Swarm.Names
  alias ApiaryWeb.API.SwarmAPI

  setup do
    configure(:llm, client: __MODULE__, model: "offline")
    configure(:search, enabled: false)
    configure(:verify_backoff_ms, 1)
    configure(:limits, [])
  end

  defp configure(key, value) do
    previous = Application.fetch_env(:apiary, key)
    Application.put_env(:apiary, key, value)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:apiary, key)
        {:ok, old} -> Application.put_env(:apiary, key, old)
      end
    end)
  end

  @impl true
  def stream(request, _) do
    {parent, overrides} = Application.fetch_env!(:apiary, __MODULE__)

    purpose =
      case request do
        %{purpose: :turn, agent: %{key: "verifier"}} -> :verify
        %{purpose: :turn} -> :worker
        _ -> request.purpose
      end

    if purpose == :plan, do: pause(parent, :planning)

    case Map.get(overrides, purpose, &default/1).(request) do
      {:error, _} = error -> error
      {:length, text} -> reply(text, "length")
      text when is_binary(text) -> reply(text, "stop")
      json -> reply(Jason.encode!(json), "stop")
    end
  end

  defp reply(text, finish) do
    {:ok,
     %{
       text: text,
       reasoning: "",
       finish_reason: finish,
       usage: %{tokens_in: 5, tokens_out: 5, estimated: true}
     }}
  end

  defp default(%{purpose: :plan}), do: %{tasks: [%{key: "draft", agent: "maker", title: "Draft"}]}
  defp default(%{purpose: :summary}), do: "# Complete report"
  defp default(%{purpose: :steer}), do: %{}
  defp default(%{agent: %{key: "verifier"}}), do: verdict("pass")

  defp default(_),
    do: %{kind: "proposal", status: "done", say: "Use a shared board for durable handoffs."}

  defp verdict(result), do: %{kind: "verify", say: "Reviewed draft.", verdicts: %{draft: result}}

  defp pause(parent, phase) do
    send(parent, {phase, self()})

    receive do
      :continue -> :ok
    after
      5_000 -> raise "Timed out at #{phase}"
    end
  end

  defp start(overrides) do
    configure(__MODULE__, {self(), Map.new(overrides)})
    {:ok, run} = Runs.start_run("Compare coordination approaches.")
    on_exit(fn -> Runs.stop_run(run.public_id) end)
    assert_receive {:planning, pid}, 2_000
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run.public_id))
    send(pid, :continue)
    run
  end

  defp await(run, expected) do
    assert_receive {:run_status, %{status: status}} when status in [:complete, :failed, :capped],
                   5_000

    fresh = Runs.get_run!(run.id)
    assert {status, fresh.status} == {expected, expected}
    fresh
  end

  test "a verifier cannot keep asking questions after the second clarification" do
    parent = self()

    run =
      start(
        verify: fn request ->
          if request.task.meta["require_verdict"], do: send(parent, :final_required)
          %{kind: "question", say: "What is the source?", to: ["@maker"], status: "in_progress"}
        end
      )

    await(run, :failed)
    assert_received :final_required

    assert Enum.count(
             Runs.list_messages(run.id),
             &(&1.sender_key == "verifier" and &1.kind == :question)
           ) == 2
  end

  test "a non-retryable verifier failure ends the run without waiting for the stall timer" do
    run = start(verify: fn _ -> {:error, {:http, 400, "invalid model"}} end)
    assert await(run, :failed).error =~ "Verification could not finish"
  end

  test "a status post cannot pass verification without evidence" do
    run = start(worker: fn _ -> %{kind: "status", status: "done", say: "Done."} end)
    await(run, :failed)
    assert {:ok, %{report_ready: false, tasks: tasks}} = SwarmAPI.get_run_status(run.public_id)
    assert %{result_seq: nil, verification: "unverified"} = Enum.find(tasks, &(&1.key == "draft"))
  end

  test "explicit rejection is not counted as verification" do
    run = start(verify: fn _ -> verdict("fail") end)
    await(run, :complete)
    assert {:ok, %{tasks: tasks}} = SwarmAPI.get_run_status(run.public_id)

    assert %{verification: "unverified", verify_attempts: 3} =
             Enum.find(tasks, &(&1.key == "draft"))

    assert {:ok, %{content: body}} = SwarmAPI.get_report(run.public_id)
    assert body =~ "**Unverified"
  end

  test "malformed reviews converge with an explicit caveat" do
    run = start(verify: fn _ -> "not a verdict" end)
    await(run, :complete)
    assert {:ok, %{tasks: tasks}} = SwarmAPI.get_run_status(run.public_id)
    assert %{verification: "accepted_with_caveats"} = Enum.find(tasks, &(&1.key == "draft"))
    assert {:ok, %{content: body}} = SwarmAPI.get_report(run.public_id)
    assert body =~ "**Accepted with caveats"
  end

  test "a concise retry replaces a truncated report before publishing" do
    run =
      start(
        summary: fn request ->
          if List.last(request.messages).content =~ "previous report was incomplete",
            do: "# Concise report",
            else: {:length, "# Cut off"}
        end
      )

    await(run, :complete)

    assert {:ok, %{content: "# Concise report", source: "synthesized"}} =
             SwarmAPI.get_report(run.public_id)

    assert Enum.any?(Runs.list_messages(run.id), &(&1.body =~ "Retry 1/1"))
  end

  test "two truncated reports produce labeled worker deliverables, never partial text" do
    run = start(summary: fn _ -> {:length, "# Cut off"} end)
    await(run, :complete)
    assert {:ok, %{content: body, source: "assembled"}} = SwarmAPI.get_report(run.public_id)
    assert body =~ "Assembled report"
    assert body =~ "Use a shared board"
    refute body =~ "Cut off"
  end

  test "guidance received in flight causes a fresh synthesis and only one published report" do
    parent = self()

    run =
      start(
        summary: fn request ->
          if Enum.any?(request.messages, &(&1.content =~ "Add pricing")) do
            "# Report with pricing"
          else
            pause(parent, :summarizing)
            "# Stale"
          end
        end
      )

    assert_receive {:summarizing, pid}, 2_000
    assert {:ok, _} = SwarmAPI.send_message(run.public_id, "Add pricing")
    assert %{pending_human_messages: [_]} = :sys.get_state(Names.conductor(run.public_id))
    send(pid, :continue)
    await(run, :complete)

    assert [%{body: "# Report with pricing"}] =
             Enum.filter(Runs.list_messages(run.id), &(&1.kind == :summary))
  end

  test "a report stays available as the previous revision during rework" do
    parent = self()

    run =
      start(
        followup: fn _ ->
          pause(parent, :reopening)
          %{action: "rework", reopen_tasks: ["draft"]}
        end
      )

    await(run, :complete)
    assert {:ok, _} = SwarmAPI.send_message(run.public_id, "Revise it")
    assert_receive {:reopening, pid}, 2_000

    assert {:ok, %{status: "running", report_ready: false, report_revision: 1}} =
             SwarmAPI.get_run_status(run.public_id)

    assert {:error, :report_not_ready, _} = SwarmAPI.get_report(run.public_id)
    assert {:ok, "# Complete report"} = Artifacts.read(run, "report.md")
    send(pid, :continue)
    await(run, :complete)
    assert {:ok, %{revision: 2}} = SwarmAPI.get_report(run.public_id)
    assert {:ok, "# Complete report"} = Artifacts.read(run, "report-v1.md")
  end

  test "failed rework keeps the old version without presenting it as a new report" do
    run =
      start(
        followup: fn _ -> %{action: "rework", reopen_tasks: ["draft"]} end,
        worker: fn request ->
          if request.turn > 1,
            do: {:error, {:http, 400, "invalid request"}},
            else: default(request)
        end
      )

    await(run, :complete)
    assert {:ok, _} = SwarmAPI.send_message(run.public_id, "Change the comparison")
    await(run, :complete)

    assert {:ok, %{report_retained: true, report_ready: false, report_revision: 1}} =
             SwarmAPI.get_run_status(run.public_id)

    assert {:ok, "# Complete report"} = Artifacts.read(run, "report.md")
  end

  test "active time excludes idle gaps across multiple completions" do
    start = DateTime.add(DateTime.utc_now(), -3600)

    run = %Runs.Run{
      inserted_at: start,
      completed_at: DateTime.add(start, 150),
      meta: %{"idle_us" => 120_000_000},
      status: :complete
    }

    assert Runs.Run.active_seconds(run) == 30
    reopened = Runs.Run.status_changeset(run, :running) |> Ecto.Changeset.apply_changes()
    assert reopened.completed_at == nil
    assert Runs.Run.active_seconds(reopened) in 30..31
  end

  test "synthesis receives the remaining budget and an overrun cannot signal success" do
    configure(:limits, max_tokens_per_run: 35)
    parent = self()

    run =
      start(
        summary: fn request ->
          send(parent, {:allowance, request.max_tokens})
          {:length, "# Partial"}
        end
      )

    finished = await(run, :capped)
    assert_received {:allowance, 5}
    refute_received {:allowance, _}
    assert finished.tokens_in + finished.tokens_out == 40

    assert {:ok, %{usage_estimated: true, report_ready: false}} =
             SwarmAPI.get_run_status(run.public_id)
  end
end
