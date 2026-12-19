defmodule ApiaryWeb.API.RunURLTest do
  use ApiaryWeb.ConnCase, async: false

  alias ApiaryWeb.API.SwarmAPI

  setup do
    previous = Application.fetch_env(:apiary, :public_url)
    Application.delete_env(:apiary, :public_url)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:apiary, :public_url)
        {:ok, url} -> Application.put_env(:apiary, :public_url, url)
      end
    end)

    run =
      Apiary.Repo.insert!(%Apiary.Runs.Run{public_id: "urltest1", prompt: "URL", model: "test"})

    {:ok, run: run}
  end

  test "explicit caller base is honored with endpoint fallback", %{run: run} do
    assert {:ok, runs} = SwarmAPI.list_runs(base_url: "https://caller.test/path/")
    assert Enum.any?(runs, &(&1.url == "https://caller.test/path/runs/#{run.public_id}"))
    assert {:ok, status} = SwarmAPI.get_run_status(run.public_id)
    assert status.url == ApiaryWeb.Endpoint.url() <> "/runs/#{run.public_id}"
  end

  test "REST and MCP use request origin unless a public URL is set", %{conn: conn, run: run} do
    conn = %{conn | host: "internal.test", port: 4545, scheme: :http}

    assert SwarmAPI.base_url_from_conn(%{conn | scheme: :https, port: 443}) ==
             "https://internal.test"

    for override <- [nil, "https://public.test/app/"] do
      if override, do: Application.put_env(:apiary, :public_url, override)
      origin = override || "http://internal.test:4545"

      expected = String.trim_trailing(origin, "/") <> "/runs/#{run.public_id}"

      assert %{"url" => ^expected} = get(conn, "/api/runs/#{run.public_id}") |> json_response(200)

      payload = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "get_swarm_status", "arguments" => %{"run_id" => run.public_id}}
      }

      result =
        conn
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", Jason.encode!(payload))
        |> json_response(200)

      assert result["result"]["structuredContent"]["url"] == expected
    end
  end
end
