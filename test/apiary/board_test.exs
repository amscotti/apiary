defmodule Apiary.BoardTest do
  use Apiary.DataCase

  alias Apiary.{Board, Runs}
  alias Apiary.Board.Server, as: BoardServer
  alias Apiary.Runs.Run
  alias Apiary.Swarm.Names

  setup do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "t" <> Integer.to_string(System.unique_integer([:positive])),
        prompt: "Test the board",
        model: "test-model"
      })
      |> Repo.insert()

    {:ok, _} =
      Runs.create_agent(run.id, %{key: "scout", name: "Scout", role: :worker, model: "m"})

    {:ok, _} =
      Runs.create_agent(run.id, %{key: "maker", name: "Maker", role: :worker, model: "m"})

    start_supervised!(%{
      id: :board,
      start: {BoardServer, :start_link, [[run: run, name: Names.board(run.public_id)]]}
    })

    %{run: run}
  end

  test "stamps identity and sequence, and derives recipients from mentions", %{run: run} do
    assert {:ok, message} =
             Board.append(run.public_id, "scout", %{
               kind: :answer,
               body: "Here are the findings for @maker",
               to: []
             })

    assert message.seq == 1
    assert message.sender_key == "scout"
    assert message.sender_name == "Scout"
    assert message.recipients == ["maker"]
  end

  test "rejects an empty body", %{run: run} do
    assert {:error, :empty_body} =
             Board.append(run.public_id, "scout", %{kind: :status, body: "   "})
  end

  test "rejects sender spoofing rather than overriding it", %{run: run} do
    assert {:error, :sender_spoofing} =
             Board.append(run.public_id, "scout", %{
               kind: :status,
               body: "I am actually the verifier",
               sender_key: "verifier"
             })
  end

  test "drops unknown recipients instead of rejecting the post", %{run: run} do
    assert {:ok, message} =
             Board.append(run.public_id, "scout", %{
               kind: :question,
               body: "hi @ghost, any thoughts?",
               to: ["ghost"]
             })

    assert message.recipients == []
    assert message.meta["unknown_mentions"] == ["ghost"]
  end

  test "cursor reads are bounded and never duplicate", %{run: run} do
    for n <- 1..3 do
      {:ok, _} =
        Board.append(run.public_id, "scout", %{kind: :status, body: "post #{n}"})
    end

    {first, cursor} = Board.fetch_since(run.id, 0, limit: 2)
    assert Enum.map(first, & &1.seq) == [1, 2]
    assert cursor == 2

    {second, cursor2} = Board.fetch_since(run.id, cursor, limit: 2)
    assert Enum.map(second, & &1.seq) == [3]
    assert cursor2 == 3
  end

  test "a restarted writer continues the sequence instead of reusing it", %{run: run} do
    {:ok, _} = Board.append(run.public_id, "scout", %{kind: :status, body: "one"})

    pid = GenServer.whereis(Names.board(run.public_id))
    Process.exit(pid, :kill)
    wait_for_new_board(Names.board(run.public_id), pid)

    {:ok, message} =
      Board.append(run.public_id, "scout", %{kind: :status, body: "two"})

    assert message.seq == 2
  end

  test "enforces allowed message kinds by caller role", %{run: run} do
    assert {:error, {:disallowed_kind, :verify, :worker}} =
             Board.append(run.public_id, "scout", %{
               kind: :verify,
               body: "fake verdict from worker"
             })

    assert {:error, {:disallowed_kind, :summary, :worker}} =
             Board.append(run.public_id, "scout", %{
               kind: :summary,
               body: "fake report from worker"
             })
  end

  test "returns {:error, :no_board} when posting to a closed board" do
    assert {:error, :no_board} =
             Board.append("nonexistent-board", "you", %{kind: :question, body: "hello?"})
  end

  test "accepts human and coordinator posts before explicit registration and ranks untrusted above derived" do
    {:ok, run} =
      %Apiary.Runs.Run{}
      |> Apiary.Runs.Run.changeset(%{
        public_id: "seed" <> Integer.to_string(System.unique_integer([:positive])),
        prompt: "Preseed test",
        model: "test"
      })
      |> Apiary.Repo.insert()

    start_supervised!(
      {Apiary.Board.Server, run: run, name: Names.board(run.public_id)},
      id: :preseed_board
    )

    assert {:ok, _} = Board.append(run.public_id, "you", %{kind: :question, body: "hello?"})
    assert {:ok, _} = Board.append(run.public_id, "orchestra", %{kind: :status, body: "booting"})

    assert Apiary.Board.Envelope.derive_taint([:trusted]) == :trusted
    assert Apiary.Board.Envelope.derive_taint([:trusted, :derived]) == :derived
    assert Apiary.Board.Envelope.derive_taint([:derived, :untrusted]) == :untrusted
  end

  defp wait_for_new_board(name, old_pid, attempts \\ 100)

  defp wait_for_new_board(_name, _old_pid, 0), do: flunk("board did not restart")

  defp wait_for_new_board(name, old_pid, attempts) do
    case GenServer.whereis(name) do
      new_pid when is_pid(new_pid) and new_pid != old_pid ->
        :ok

      _ ->
        Process.sleep(10)
        wait_for_new_board(name, old_pid, attempts - 1)
    end
  end
end
