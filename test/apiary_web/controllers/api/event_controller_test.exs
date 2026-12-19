defmodule ApiaryWeb.API.EventControllerTest do
  use ApiaryWeb.ConnCase, async: false

  alias Apiary.{Repo, Runs}
  alias Apiary.Runs.{Message, Run}

  setup do
    prev_token = Application.get_env(:apiary, :api_token)
    prev_scripted = Application.get_env(:apiary, :scripted)
    Application.delete_env(:apiary, :api_token)
    Application.put_env(:apiary, :scripted, delay_ms: 0)

    on_exit(fn ->
      restore_env(:api_token, prev_token)
      restore_env(:scripted, prev_scripted)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:apiary, key)
  defp restore_env(key, val), do: Application.put_env(:apiary, key, val)

  test "GET /api/runs/:id/events enforces auth, 404, and streams snapshot + replay + done for completed runs",
       %{conn: conn} do
    missing = get(conn, "/api/runs/missing99/events")
    assert missing.status == 404

    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "ssecomp1",
        prompt: "Completed SSE test",
        model: "test",
        status: :complete
      })
      |> Repo.insert()

    {:ok, _msg} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :answer,
        body: "Replayed SSE finding"
      })
      |> Repo.insert()

    # Check auth guard
    Application.put_env(:apiary, :api_token, "sse-secret-token")
    unauth = build_conn() |> get("/api/runs/#{run.public_id}/events")
    assert unauth.status == 401
    Application.delete_env(:apiary, :api_token)

    sse =
      build_conn()
      |> put_req_header("accept", "text/event-stream")
      |> put_req_header("last-event-id", "0")
      |> get("/api/runs/#{run.public_id}/events")

    assert sse.status == 200
    assert get_resp_header(sse, "content-type") |> hd() =~ "text/event-stream"
    assert sse.resp_body =~ "event: snapshot\n"
    assert sse.resp_body =~ "event: message\n"
    assert sse.resp_body =~ "Replayed SSE finding"
    assert sse.resp_body =~ "event: done\n"
  end

  test "GET /api/runs/:id/events streams live PubSub events from an active demo run until completion",
       %{conn: conn} do
    {:ok, run} = Runs.start_run("Live SSE streaming test", mode: :demo)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    sse =
      conn
      |> put_req_header("accept", "text/event-stream")
      |> get("/api/runs/#{run.public_id}/events?since_seq=0")

    assert sse.status == 200
    assert sse.resp_body =~ "event: snapshot\n"
    assert sse.resp_body =~ "event: message\n"
    assert sse.resp_body =~ "event: run_status\n"
    assert sse.resp_body =~ "event: done\n"
    assert sse.resp_body =~ ~s("status":"complete")
  end

  test "GET /api/runs/:id/events replays more than 200 messages cleanly", %{conn: _conn} do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "ssereplay205",
        prompt: "Long replay test",
        model: "test",
        status: :complete
      })
      |> Repo.insert()

    for seq <- 1..205 do
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: seq,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :status,
        body: "msg #{seq}"
      })
      |> Repo.insert!()
    end

    sse =
      build_conn()
      |> put_req_header("accept", "text/event-stream")
      |> put_req_header("last-event-id", "0")
      |> get("/api/runs/#{run.public_id}/events")

    assert sse.status == 200
    assert sse.resp_body =~ "id: 205\nevent: message"
    assert sse.resp_body =~ "event: done\n"
  end
end
