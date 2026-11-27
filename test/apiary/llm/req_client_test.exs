defmodule Apiary.LLM.ReqClientTest do
  use ExUnit.Case, async: false

  alias Apiary.LLM.ReqClient

  setup do
    previous = Application.get_env(:apiary, :llm)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:apiary, :llm)
      else
        Application.put_env(:apiary, :llm, previous)
      end
    end)

    :ok
  end

  test "streams SSE chunks, collects usage, and notifies on_delta" do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      sse_body =
        [
          "data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}\n\n",
          "data: {\"choices\":[{\"delta\":{\"content\":\"world\",\"reasoning_content\":\"think\"}}]}\n\n",
          "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":5}}\n\n",
          "data: [DONE]\n\n"
        ]
        |> Enum.join()

      Plug.Conn.send_resp(conn, 200, sse_body)
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      api_key: "test-key",
      plug: {Req.Test, __MODULE__}
    )

    assert {:ok, result} =
             ReqClient.stream(%{model: "test-model", messages: []}, fn delta ->
               send(test_pid, {:delta, delta})
             end)

    assert result.text == "Hello world"
    assert result.reasoning == "think"
    assert result.finish_reason == "stop"
    assert result.usage == %{tokens_in: 12, tokens_out: 5}
    assert_received {:delta, "Hello "}
    assert_received {:delta, "world"}
  end

  test "preserves and redacts non-200 HTTP error bodies when streaming" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(429, ~s({"error":"rate limit hit for sk-1234567890abcdef"}))
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      api_key: "test-key",
      plug: {Req.Test, __MODULE__}
    )

    assert {:error, {:http, 429, message}} =
             ReqClient.stream(%{model: "test-model", messages: []}, nil)

    assert message =~ "rate limit hit"
    assert message =~ "sk-***"
    refute message =~ "sk-1234567890abcdef"
  end

  test "retries once with max_tokens 8192 when HTTP 400 is returned above 8192" do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      decoded = Jason.decode!(raw)
      send(parent, {:attempt, decoded["max_tokens"]})

      if decoded["max_tokens"] > 8192 do
        Plug.Conn.send_resp(conn, 400, ~s({"error":"max_tokens too large"}))
      else
        Plug.Conn.send_resp(
          conn,
          200,
          "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        )
      end
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      api_key: "test-key",
      plug: {Req.Test, __MODULE__}
    )

    assert {:ok, %{text: "ok"}} =
             ReqClient.stream(%{model: "test-model", messages: [], max_tokens: 16_384}, nil)

    assert_received {:attempt, 16_384}
    assert_received {:attempt, 8192}
  end

  test "surfaces mid-stream provider errors and flushes events without trailing blank line" do
    Req.Test.stub(__MODULE__, fn conn ->
      Plug.Conn.send_resp(
        conn,
        200,
        "data: {\"choices\":[{\"delta\":{\"content\":\"Partial\"}}]}\n\ndata: {\"error\":{\"message\":\"overloaded sk-secret1234567890\"}}"
      )
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      api_key: "test-key",
      plug: {Req.Test, __MODULE__}
    )

    assert {:error, {:stream_error, details}} =
             ReqClient.stream(%{model: "test-model", messages: []}, nil)

    assert details =~ "overloaded"
    refute details =~ "sk-secret1234567890"
  end

  test "treats an empty stream with no finish reason as an error" do
    Req.Test.stub(__MODULE__, fn conn ->
      Plug.Conn.send_resp(conn, 200, "")
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      api_key: "test-key",
      plug: {Req.Test, __MODULE__}
    )

    assert {:error, :empty_stream} =
             ReqClient.stream(%{model: "test-model", messages: []}, nil)
  end

  test "forwards optional reasoning_effort and json_mode when configured" do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(parent, {:payload, Jason.decode!(raw)})

      Plug.Conn.send_resp(
        conn,
        200,
        "data: {\"choices\":[{\"delta\":{\"content\":\"{}\"},\"finish_reason\":\"stop\"}]}"
      )
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      api_key: "test-key",
      reasoning_effort: "low",
      json_mode: true,
      plug: {Req.Test, __MODULE__}
    )

    assert {:ok, %{text: "{}"}} =
             ReqClient.stream(%{model: "test-model", messages: [], purpose: :steer}, nil)

    assert_received {:payload, payload}
    assert payload["reasoning_effort"] == "low"
    assert payload["response_format"] == %{"type" => "json_object"}
  end
end
