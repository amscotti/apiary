defmodule Apiary.Swarm.RunTest do
  use Apiary.DataCase

  alias Apiary.Runs

  @prompt "Compare three approaches to durable orchestration and write a memo. Done means: a recommendation and two rejected options."

  test "a demo run plans, converses, searches, verifies and completes" do
    {:ok, run} = Runs.start_run(@prompt, mode: :demo)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    run = wait_for_status(run.public_id, [:complete, :failed, :capped], 20_000)

    assert run.status == :complete, "run ended as #{run.status}: #{inspect(run.error)}"

    messages = Runs.list_messages(run.id, 200)
    kinds = Enum.map(messages, & &1.kind)
    senders = messages |> Enum.map(& &1.sender_key) |> Enum.uniq()
    tasks = Runs.list_tasks(run.id)

    assert :search in kinds, "expected a search row on the board"
    assert :verify in kinds, "expected a verifier verdict"
    assert :summary in kinds, "expected a closing summary"

    assert length(senders) >= 4,
           "expected a conversation between at least four identities, got #{inspect(senders)}"

    assert Enum.any?(messages, fn m ->
             m.sender_key != "orchestra" and (m.recipients || []) != []
           end),
           "expected at least one agent messaging another agent"

    assert Enum.all?(tasks, &(&1.status == :done)),
           "expected every task done, got #{inspect(Enum.map(tasks, &{&1.key, &1.status}))}"

    assert run.message_count == length(messages)
    assert run.tokens_in + run.tokens_out > 0
  end

  test "refuses an empty prompt" do
    assert {:error, :empty_prompt} = Runs.start_run("   ")
  end

  test "proposal prose mentions do not wake awaiting_verify workers" do
    {:ok, run} = Runs.start_run(@prompt, mode: :demo)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    run = wait_for_status(run.public_id, [:complete, :failed, :capped], 20_000)
    assert run.status == :complete

    messages = Runs.list_messages(run.id, 200)
    proposals = Enum.filter(messages, &(&1.kind == :proposal))
    assert proposals != []

    for proposal <- proposals do
      assert proposal.task_key != "conversation" or proposal.kind == :question
    end
  end

  defp wait_for_status(public_id, statuses, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait(public_id, statuses, deadline)
  end

  defp do_wait(public_id, statuses, deadline) do
    run = Runs.get_run_by_public_id!(public_id)

    cond do
      run.status in statuses ->
        run

      System.monotonic_time(:millisecond) > deadline ->
        run

      true ->
        Process.sleep(50)
        do_wait(public_id, statuses, deadline)
    end
  end
end
