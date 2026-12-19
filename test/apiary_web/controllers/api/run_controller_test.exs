defmodule ApiaryWeb.API.RunControllerTest do
  use ApiaryWeb.ConnCase, async: false

  alias Apiary.{Artifacts, Board, Repo, Runs, Secrets}
  alias Apiary.Runs.Run

  setup do
    tmp_root =
      Path.join(System.tmp_dir!(), "apiary_api_test_#{System.unique_integer([:positive])}")

    prev_artifacts = Application.get_env(:apiary, :artifacts_root)
    prev_token = Application.get_env(:apiary, :api_token)
    prev_scripted = Application.get_env(:apiary, :scripted)

    Application.put_env(:apiary, :artifacts_root, tmp_root)
    Application.put_env(:apiary, :scripted, delay_ms: 0)
    Application.delete_env(:apiary, :api_token)

    on_exit(fn ->
      File.rm_rf!(tmp_root)
      restore_env(:artifacts_root, prev_artifacts)
      restore_env(:api_token, prev_token)
      restore_env(:scripted, prev_scripted)
    end)

    {:ok, tmp_root: tmp_root}
  end

  defp restore_env(key, nil), do: Application.delete_env(:apiary, key)
  defp restore_env(key, val), do: Application.put_env(:apiary, key, val)

  defp json_conn(conn, token \\ nil) do
    conn =
      conn
      |> put_req_header("accept", "application/json")
      |> put_req_header("content-type", "application/json")

    if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
  end

  defp post_json(conn, path, payload) do
    post(conn, path, Jason.encode!(payload))
  end

  defp await_status(public_id, target) do
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(public_id))

    if Runs.get_run_by_public_id!(public_id).status == target do
      :ok
    else
      assert_receive {:run_status, %{status: ^target}}, 5_000
    end
  end

  test "optional APIARY_API_TOKEN guards /api/* while keeping /healthz open and redacting secret",
       %{conn: conn} do
    # Open when unset
    conn1 = conn |> json_conn() |> get("/api/runs")
    assert conn1.status == 200

    # Guarded when set
    token = "test-apiary-bearer-token-987654"
    Application.put_env(:apiary, :api_token, token)

    unauth = build_conn() |> json_conn() |> get("/api/runs")
    assert unauth.status == 401
    assert get_resp_header(unauth, "www-authenticate") == ["Bearer"]
    assert Jason.decode!(unauth.resp_body)["error"] == "unauthorized"

    wrong = build_conn() |> json_conn("wrong-token") |> get("/api/runs")
    assert wrong.status == 401

    ok = build_conn() |> json_conn(token) |> get("/api/runs")
    assert ok.status == 200

    health = build_conn() |> json_conn() |> get("/healthz")
    assert health.status == 200

    refute Secrets.redact("leaked #{token} value", 200) =~ token
  end

  test "POST /api/runs starts a demo run asynchronously, exposes status, messages, report, and follow-up",
       %{conn: conn} do
    # Validation errors
    empty =
      conn
      |> json_conn()
      |> post_json("/api/runs", %{"prompt" => "   "})

    assert empty.status == 422
    assert Jason.decode!(empty.resp_body)["error"] == "empty_prompt"

    bad_mode =
      build_conn()
      |> json_conn()
      |> post_json("/api/runs", %{"prompt" => "Valid", "mode" => "bogus"})

    assert bad_mode.status == 422
    assert Jason.decode!(bad_mode.resp_body)["error"] == "invalid_mode"

    # Start demo run
    created =
      build_conn()
      |> json_conn()
      |> post_json("/api/runs", %{"prompt" => "Compare caching strategies", "mode" => "demo"})

    assert created.status == 202
    body = Jason.decode!(created.resp_body)
    public_id = body["run_id"]
    on_exit(fn -> Runs.stop_run(public_id) end)

    assert is_binary(public_id)
    assert body["mode"] == "demo"
    assert body["url"] =~ "/runs/#{public_id}"
    assert get_resp_header(created, "location") == ["/api/runs/#{public_id}"]

    await_status(public_id, :complete)

    # Index & status
    index_res = build_conn() |> json_conn() |> get("/api/runs")
    assert index_res.status == 200
    assert Enum.any?(Jason.decode!(index_res.resp_body)["runs"], &(&1["run_id"] == public_id))

    show_res = build_conn() |> json_conn() |> get("/api/runs/#{public_id}")
    assert show_res.status == 200
    status_body = Jason.decode!(show_res.resp_body)
    assert status_body["status"] == "complete"
    assert status_body["report_ready"] == true
    assert status_body["tasks"] != []
    assert status_body["agents"] != []

    # Messages pagination
    msgs_res =
      build_conn()
      |> json_conn()
      |> get("/api/runs/#{public_id}/messages?since_seq=0&limit=3")

    assert msgs_res.status == 200
    msgs_body = Jason.decode!(msgs_res.resp_body)
    assert length(msgs_body["messages"]) == 3
    assert msgs_body["next_cursor"] == 3

    # Report JSON & raw Markdown
    report_json = build_conn() |> json_conn() |> get("/api/runs/#{public_id}/report")
    assert report_json.status == 200
    assert Jason.decode!(report_json.resp_body)["ready"] == true
    assert Jason.decode!(report_json.resp_body)["content"] =~ "Run closed"

    report_md =
      build_conn()
      |> put_req_header("accept", "text/markdown")
      |> get("/api/runs/#{public_id}/report")

    assert report_md.status == 200
    assert get_resp_header(report_md, "content-type") |> hd() =~ "text/markdown"
    assert report_md.resp_body =~ "Run closed"

    # Follow-up triggers orchestrator rework
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(public_id))

    followup =
      build_conn()
      |> json_conn()
      |> post_json("/api/runs/#{public_id}/messages", %{"body" => "Please refine the tradeoffs."})

    assert followup.status == 201
    followup_body = Jason.decode!(followup.resp_body)
    assert followup_body["message"]["body"] == "Please refine the tradeoffs."

    assert_receive {:run_status, %{status: :running}}, 3_000
    assert_receive {:run_status, %{status: :complete}}, 5_000
    run = Runs.get_run_by_public_id!(public_id)
    assert Enum.count(Runs.list_messages(run.id), &(&1.kind == :summary)) == 2
  end

  test "POST /api/runs/:id/messages auto-resumes reaped completed run and report returns 409 while active" do
    {:ok, active_run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "apirun01",
        prompt: "Pending report",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    pending_report =
      build_conn() |> json_conn() |> get("/api/runs/#{active_run.public_id}/report")

    assert pending_report.status == 409
    assert Jason.decode!(pending_report.resp_body)["error"] == "report_not_ready"

    {:ok, reaped_complete} =
      %Run{}
      |> Run.changeset(%{
        public_id: "apirun02",
        prompt: "Reaped completed run",
        model: "test",
        mode: :demo,
        status: :complete
      })
      |> Repo.insert()

    {:ok, _} =
      Runs.create_agent(reaped_complete.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "test",
        status: :done
      })

    {:ok, _} =
      Runs.create_task(reaped_complete.id, %{
        key: "research",
        title: "Research",
        status: :done,
        assignee_key: "scout"
      })

    Artifacts.write_report(reaped_complete, "# Cached Report")
    on_exit(fn -> Runs.stop_run(reaped_complete.public_id) end)

    refute Board.alive?(reaped_complete.public_id)

    res =
      build_conn()
      |> json_conn()
      |> post_json("/api/runs/#{reaped_complete.public_id}/messages", %{"body" => "Update focus"})

    assert res.status == 201
    payload = Jason.decode!(res.resp_body)
    assert payload["resumed"] == true
    assert payload["message"]["body"] == "Update focus"
    assert Board.alive?(reaped_complete.public_id)
  end

  test "POST /api/runs/:id/stop stops run and rejects subsequent messages with 409" do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "apistop1",
        prompt: "Stop via API",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    stopped = build_conn() |> json_conn() |> post("/api/runs/#{run.public_id}/stop")
    assert stopped.status == 200
    assert Jason.decode!(stopped.resp_body)["status"] == "stopped"

    after_stop =
      build_conn()
      |> json_conn()
      |> post_json("/api/runs/#{run.public_id}/messages", %{"body" => "Hello?"})

    assert after_stop.status == 409
    assert Jason.decode!(after_stop.resp_body)["error"] == "run_closed"

    missing = build_conn() |> json_conn() |> get("/api/runs/doesnotexist")
    assert missing.status == 404
  end

  test "rejects cross-site form posts, foreign Origin, and invalid kinds filter" do
    before_count = length(Runs.list_runs(100))

    form_api =
      build_conn()
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> put_req_header("origin", "https://evil.example")
      |> post("/api/runs", "prompt=Evil&mode=demo")

    assert form_api.status == 403

    form_no_origin =
      build_conn()
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post("/api/runs", "prompt=Evil&mode=demo")

    assert form_no_origin.status == 415

    form_mcp =
      build_conn()
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post("/mcp", "jsonrpc=2.0&id=1&method=ping")

    assert form_mcp.status == 415

    json_foreign_origin =
      build_conn()
      |> json_conn()
      |> put_req_header("origin", "https://evil.example")
      |> post_json("/api/runs", %{"prompt" => "Evil", "mode" => "demo"})

    assert json_foreign_origin.status == 403
    assert length(Runs.list_runs(100)) == before_count

    bad_kinds = build_conn() |> json_conn() |> get("/api/runs/anyid/messages?kinds=bogus")
    assert bad_kinds.status == 422
    assert Jason.decode!(bad_kinds.resp_body)["error"] == "invalid_kinds"
  end
end
