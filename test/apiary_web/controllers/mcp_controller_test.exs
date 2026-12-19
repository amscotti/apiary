defmodule ApiaryWeb.McpControllerTest do
  use ApiaryWeb.ConnCase, async: false

  alias Apiary.{Board, Runs}

  setup do
    tmp_root =
      Path.join(System.tmp_dir!(), "apiary_mcp_test_#{System.unique_integer([:positive])}")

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

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:apiary, key)
  defp restore_env(key, val), do: Application.put_env(:apiary, key, val)

  defp mcp_post(payload, token \\ nil) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    post(conn, "/mcp", Jason.encode!(payload))
  end

  defp await_status(public_id, target) do
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(public_id))

    if Runs.get_run_by_public_id!(public_id).status == target do
      :ok
    else
      assert_receive {:run_status, %{status: ^target}}, 5_000
    end
  end

  test "enforces optional bearer auth and handles Streamable HTTP GET/DELETE/notifications" do
    get_res = build_conn() |> get("/mcp")
    assert get_res.status == 405
    assert get_resp_header(get_res, "allow") == ["POST, DELETE"]

    del_res = build_conn() |> delete("/mcp")
    assert del_res.status == 204

    notif_res = mcp_post(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    assert notif_res.status == 202

    Application.put_env(:apiary, :api_token, "mcp-bearer-secret")
    denied = mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
    assert denied.status == 401

    allowed = mcp_post(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"}, "mcp-bearer-secret")
    assert allowed.status == 200
    assert Jason.decode!(allowed.resp_body) == %{"jsonrpc" => "2.0", "id" => 1, "result" => %{}}
  end

  test "initialize, tools/list, tools/call lifecycle, resources, and error codes" do
    init_res =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => "2025-03-26",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "test-client", "version" => "1.0"}
        }
      })

    assert init_res.status == 200
    assert get_resp_header(init_res, "mcp-protocol-version") == ["2025-03-26"]
    init_body = Jason.decode!(init_res.resp_body)
    assert init_body["result"]["serverInfo"]["name"] == "apiary"
    assert init_body["result"]["protocolVersion"] == "2025-03-26"

    list_res = mcp_post(%{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"})
    assert list_res.status == 200
    tool_names = Jason.decode!(list_res.resp_body)["result"]["tools"] |> Enum.map(& &1["name"])

    for name <-
          ~w(start_swarm list_swarms get_swarm_status get_swarm_messages get_swarm_report send_swarm_followup stop_swarm) do
      assert name in tool_names
    end

    # Start swarm via MCP tool
    start_res =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 3,
        "method" => "tools/call",
        "params" => %{
          "name" => "start_swarm",
          "arguments" => %{"prompt" => "Compare consensus algorithms", "mode" => "demo"}
        }
      })

    assert start_res.status == 200
    start_result = Jason.decode!(start_res.resp_body)["result"]
    refute start_result["isError"]
    run_id = start_result["structuredContent"]["run_id"]
    on_exit(fn -> Runs.stop_run(run_id) end)

    await_status(run_id, :complete)

    # Read report via MCP tool
    report_res =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 4,
        "method" => "tools/call",
        "params" => %{"name" => "get_swarm_report", "arguments" => %{"run_id" => run_id}}
      })

    report_result = Jason.decode!(report_res.resp_body)["result"]
    refute report_result["isError"]
    assert report_result["structuredContent"]["content"] =~ "Run closed"
    assert hd(report_result["content"])["text"] =~ "Run closed"

    # Resources list & read
    res_list = mcp_post(%{"jsonrpc" => "2.0", "id" => 5, "method" => "resources/list"})
    uris = Jason.decode!(res_list.resp_body)["result"]["resources"] |> Enum.map(& &1["uri"])
    assert "apiary://runs/#{run_id}/report" in uris

    res_read =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 6,
        "method" => "resources/read",
        "params" => %{"uri" => "apiary://runs/#{run_id}/report"}
      })

    assert hd(Jason.decode!(res_read.resp_body)["result"]["contents"])["text"] =~ "Run closed"

    # Follow-up via MCP tool
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run_id))

    followup_res =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 7,
        "method" => "tools/call",
        "params" => %{
          "name" => "send_swarm_followup",
          "arguments" => %{"run_id" => run_id, "message" => "Add latency trade-offs"}
        }
      })

    refute Jason.decode!(followup_res.resp_body)["result"]["isError"]
    assert_receive {:run_status, %{status: :running}}, 3_000
    assert_receive {:run_status, %{status: :complete}}, 5_000

    # Protocol & domain error shapes
    missing_tool =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 8,
        "method" => "tools/call",
        "params" => %{"name" => "nonexistent", "arguments" => %{}}
      })

    assert Jason.decode!(missing_tool.resp_body)["error"]["code"] == -32602

    unknown_run =
      mcp_post(%{
        "jsonrpc" => "2.0",
        "id" => 9,
        "method" => "tools/call",
        "params" => %{"name" => "get_swarm_status", "arguments" => %{"run_id" => "missing99"}}
      })

    assert Jason.decode!(unknown_run.resp_body)["result"]["isError"] == true

    unknown_method =
      mcp_post(%{"jsonrpc" => "2.0", "id" => 10, "method" => "unknown/method"})

    assert Jason.decode!(unknown_method.resp_body)["error"]["code"] == -32601
  end
end
