defmodule ApiaryWeb.ArtifactControllerTest do
  use ApiaryWeb.ConnCase, async: false

  alias Apiary.{Artifacts, Repo, Runs}
  alias Apiary.Runs.{Message, Run}

  setup do
    tmp_root =
      Path.join(System.tmp_dir!(), "apiary_artifacts_#{System.unique_integer([:positive])}")

    previous = Application.get_env(:apiary, :artifacts_root)
    Application.put_env(:apiary, :artifacts_root, tmp_root)

    on_exit(fn ->
      File.rm_rf!(tmp_root)

      if is_nil(previous) do
        Application.delete_env(:apiary, :artifacts_root)
      else
        Application.put_env(:apiary, :artifacts_root, previous)
      end
    end)

    {:ok, tmp_root: tmp_root}
  end

  test "rejects path traversal in Artifacts.read/2" do
    run = %Run{public_id: "artpath1"}
    assert {:error, :invalid_name} = Artifacts.read(run, "../secret.md")
    assert {:error, :invalid_name} = Artifacts.read(run, "sub/file.md")
    assert {:error, :invalid_name} = Artifacts.read(run, "")
  end

  test "does not persist partial report.md while run is still running", %{
    conn: conn,
    tmp_root: tmp_root
  } do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "artrun01",
        prompt: "Active research",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    conn = get(conn, ~p"/runs/#{run.public_id}/artifacts/report.md")
    assert conn.status == 404
    refute File.exists?(Path.join([tmp_root, run.public_id, "report.md"]))
  end

  test "compiles and serves report.md for completed runs including caveats", %{conn: conn} do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "artrun02",
        title: "Completed Audit",
        prompt: "Audit database performance",
        model: "test",
        status: :complete,
        meta: %{"goal" => "Measure WAL throughput"}
      })
      |> Repo.insert()

    {:ok, _task} =
      Runs.create_task(run.id, %{
        key: "bench",
        title: "Benchmark WAL",
        status: :done,
        assignee_key: "scout",
        result_seq: 1,
        meta: %{
          "verified_with_caveats" => true,
          "verifier_caveat" => "Single-node benchmark only."
        }
      })

    {:ok, _msg} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :answer,
        body: "WAL achieved 18k writes/sec."
      })
      |> Repo.insert()

    conn = get(conn, ~p"/runs/#{run.public_id}/artifacts/report.md")
    assert conn.status == 200
    assert get_resp_header(conn, "content-disposition") == [~s(attachment; filename="report.md")]
    assert conn.resp_body =~ "# Completed Audit"
    assert conn.resp_body =~ "Measure WAL throughput"
    assert conn.resp_body =~ "WAL achieved 18k writes/sec."
    assert conn.resp_body =~ "Single-node benchmark only."
  end

  test "returns 404 for unknown run" do
    conn = build_conn() |> get(~p"/runs/missing99/artifacts/report.md")
    assert conn.status == 404
  end
end
