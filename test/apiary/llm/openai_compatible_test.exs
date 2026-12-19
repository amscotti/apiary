defmodule Apiary.LLM.Providers.OpenAICompatibleTest do
  use ExUnit.Case, async: false

  alias Apiary.LLM.Providers.{DeepSeek, OpenAICompatible}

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
      send(test_pid, {:authorization, Plug.Conn.get_req_header(conn, "authorization")})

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
             OpenAICompatible.stream(%{model: "test-model", messages: []}, fn delta ->
               send(test_pid, {:delta, delta})
             end)

    assert result.text == "Hello world"
    assert result.reasoning == "think"
    assert result.finish_reason == "stop"
    assert result.usage == %{tokens_in: 12, tokens_out: 5}
    assert_received {:authorization, ["Bearer test-key"]}
    assert_received {:delta, "Hello "}
    assert_received {:delta, "world"}
  end

  test "keyless local requests omit authorization and flag estimated usage" do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(
        parent,
        {:request, conn.host, conn.port, conn.request_path,
         Plug.Conn.get_req_header(conn, "authorization")}
      )

      Plug.Conn.send_resp(
        conn,
        200,
        ~s(data: {"choices":[{"delta":{"content":"abcdefgh"},"finish_reason":"stop"}]}\n\n)
      )
    end)

    for key <- [nil, "", "   "] do
      Application.put_env(:apiary, :llm,
        provider: :openai_compatible,
        base_url: "http://127.0.0.1:11434/v1/",
        api_key: key,
        plug: {Req.Test, __MODULE__}
      )

      request = %{model: "local", messages: [%{role: "user", content: "abcd"}]}
      assert {:ok, response} = Apiary.LLM.stream(request, nil)
      assert response.usage == %{tokens_in: 1, tokens_out: 2, estimated: true}
      assert_received {:request, "127.0.0.1", 11434, "/v1/chat/completions", []}
    end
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
             OpenAICompatible.stream(%{model: "test-model", messages: []}, nil)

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
             DeepSeek.stream(%{model: "test-model", messages: [], max_tokens: 16_384}, nil)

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
             OpenAICompatible.stream(%{model: "test-model", messages: []}, nil)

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
             OpenAICompatible.stream(%{model: "test-model", messages: []}, nil)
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
             OpenAICompatible.stream(%{model: "test-model", messages: [], purpose: :steer}, nil)

    assert_received {:payload, payload}
    assert payload["reasoning_effort"] == "low"
    assert payload["response_format"] == %{"type" => "json_object"}
  end

  test "retry reports the delay and honors a budget exhausted during backoff" do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, :attempt)
      Plug.Conn.send_resp(conn, 429, "rate limited")
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1",
      retry_delays_ms: [1],
      plug: {Req.Test, __MODULE__}
    )

    request = %{
      model: "test",
      messages: [],
      preflight: fn -> {:error, :run_cap} end,
      on_retry: fn reason, attempt, total, delay ->
        send(parent, {:retry, reason, attempt, total, delay})
      end
    }

    assert {:error, :run_cap} = OpenAICompatible.stream(request, nil)
    assert_received :attempt
    assert_received {:retry, {:http, 429, _}, 1, 1, 1}
    refute_received :attempt
  end

  test "retries transient HTTP 429 once, handles error: null, and rejects incomplete streams without [DONE] or finish_reason" do
    attempt = start_supervised!({Agent, fn -> 0 end})

    Req.Test.stub(__MODULE__, fn conn ->
      n = Agent.get_and_update(attempt, &{&1 + 1, &1 + 1})

      if n == 1 do
        Plug.Conn.send_resp(conn, 429, ~s({"error":"rate limited"}))
      else
        sse_body =
          "data: {\"error\":null,\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" <>
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"

        Plug.Conn.send_resp(conn, 200, sse_body)
      end
    end)

    Application.put_env(:apiary, :llm,
      base_url: "https://llm.test/v1/",
      api_key: "test-key",
      retry_delays_ms: [1],
      plug: {Req.Test, __MODULE__}
    )

    assert {:ok, %{text: "ok", usage: %{tokens_out: 1}}} =
             OpenAICompatible.stream(
               %{
                 model: "test-model",
                 messages: [%{role: "user", content: "hi"}],
                 purpose: :followup
               },
               nil
             )

    assert Agent.get(attempt, & &1) == 2

    Req.Test.stub(__MODULE__, fn conn ->
      Plug.Conn.send_resp(
        conn,
        200,
        "data: {\"choices\":[{\"delta\":{\"content\":\"cut\"}}]}\n\n"
      )
    end)

    assert {:error, :incomplete_stream} =
             OpenAICompatible.stream(%{model: "test-model", messages: []}, nil)
  end
end
