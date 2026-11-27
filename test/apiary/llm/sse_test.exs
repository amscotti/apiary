defmodule Apiary.LLM.SSETest do
  use ExUnit.Case, async: true

  alias Apiary.LLM.SSE

  defp feed(chunks) do
    Enum.reduce(chunks, {[], SSE.new()}, fn chunk, {events, state} ->
      {new_events, new_state} = SSE.push(state, chunk)
      {events ++ new_events, new_state}
    end)
    |> elem(0)
  end

  test "parses a frame split mid-JSON" do
    events = feed(["data: {\"choices\":[{\"delta\":{\"content\":\"hel", "lo\"}}]}\n\n"])
    assert [{:data, %{"choices" => [%{"delta" => %{"content" => "hello"}}]}}] = events
  end

  test "handles CRLF and comments" do
    events = feed([": keep-alive\r\n", "data: {\"ok\":true}\r\n\r\n"])
    assert [{:data, %{"ok" => true}}] = events
  end

  test "recognises the DONE sentinel before JSON decoding" do
    events = feed(["data: [DONE]\n\n"])
    assert events == [:done]
  end

  test "joins multi-line data fields" do
    events = feed(["data: {\"a\":\ndata: 1}\n\n"])
    assert [{:data, %{"a" => 1}}] = events
  end

  test "buffers a trailing partial line until the next chunk" do
    {events, state} = SSE.push(SSE.new(), "data: {\"a\":1}")
    assert events == []
    assert state.buf == "data: {\"a\":1}"

    {events, _} = SSE.push(state, "\n\n")
    assert [{:data, %{"a" => 1}}] = events
  end

  test "flush emits trailing event when stream closes without a blank line" do
    {events, state} = SSE.push(SSE.new(), "data: {\"ok\":true}")
    assert events == []
    assert {[{:data, %{"ok" => true}}], _clean} = SSE.flush(state)
  end
end
