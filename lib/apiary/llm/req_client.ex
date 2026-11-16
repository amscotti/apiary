defmodule Apiary.LLM.ReqClient do
  @moduledoc """
  OpenAI-compatible chat completions over SSE, using Req's `:into` callback.
  Parser state lives in `resp.private` because the callback is a pure function.
  """

  @behaviour Apiary.LLM.Client

  alias Apiary.LLM.SSE

  @impl true
  def stream(request, on_delta) do
    config = Application.get_env(:apiary, :llm, [])
    base_url = Keyword.get(config, :base_url, "https://api.deepseek.com/v1")
    api_key = Keyword.get(config, :api_key)
    timeout = Keyword.get(config, :timeout_ms, 180_000)

    cond do
      is_nil(api_key) or api_key == "" ->
        {:error, :missing_api_key}

      true ->
        body = %{
          model: request.model,
          messages: request.messages,
          stream: true,
          stream_options: %{include_usage: true},
          temperature: Map.get(request, :temperature, 0.4),
          max_tokens: Map.get(request, :max_tokens, 2400)
        }

        case do_stream(base_url, api_key, timeout, body, on_delta) do
          {:error, {:http, 400, _}} when body.max_tokens > 8192 ->
            do_stream(base_url, api_key, timeout, %{body | max_tokens: 8192}, on_delta)

          other ->
            other
        end
    end
  end

  defp do_stream(base_url, api_key, timeout, body, on_delta) do
    init = %{text: "", reasoning: "", usage: %{tokens_in: 0, tokens_out: 0}, finish: nil}

    try do
      response =
        Req.post!(base_url <> "/chat/completions",
          json: body,
          headers: [
            {"authorization", "Bearer " <> api_key},
            {"accept", "text/event-stream"}
          ],
          finch: [receive_timeout: timeout],
          retry: false,
          receive_timeout: timeout,
          into: fn {:data, chunk}, {req, resp} ->
            {events, sse} = SSE.push(Map.get(resp.private, :sse, SSE.new()), chunk)

            {state, _} =
              Enum.reduce(events, {Map.get(resp.private, :acc, init), :ok}, fn event, acc ->
                absorb(event, acc, on_delta)
              end)

            private =
              resp.private
              |> Map.put(:sse, sse)
              |> Map.put(:acc, state)

            {:cont, {req, %{resp | private: private}}}
          end
        )

      case response do
        %Req.Response{status: 200, private: private} ->
          acc = Map.get(private, :acc, init)

          {:ok,
           %{
             text: acc.text,
             reasoning: acc.reasoning,
             finish_reason: acc.finish,
             usage: acc.usage
           }}

        %Req.Response{status: status, body: body} ->
          {:error, {:http, status, redact(body)}}
      end
    rescue
      e in Req.TransportError -> {:error, {:transport, redact(Exception.message(e))}}
      e -> {:error, {:exception, redact(Exception.message(e))}}
    end
  end

  defp absorb(:done, {acc, _}, _on_delta), do: {acc, :done}

  defp absorb({:data, chunk}, {acc, _}, on_delta) do
    choice = get_in(chunk, ["choices", Access.at(0)]) || %{}
    delta = choice["delta"] || %{}
    content = delta["content"] || ""
    reasoning = delta["reasoning_content"] || ""

    if content != "" and is_function(on_delta, 1), do: on_delta.(content)

    acc = %{
      acc
      | text: acc.text <> content,
        reasoning: acc.reasoning <> reasoning,
        finish: choice["finish_reason"] || acc.finish,
        usage: merge_usage(acc.usage, chunk["usage"])
    }

    {acc, :ok}
  end

  defp absorb(_other, acc, _on_delta), do: acc

  defp merge_usage(usage, nil), do: usage

  defp merge_usage(usage, remote) do
    %{
      tokens_in: remote["prompt_tokens"] || usage.tokens_in,
      tokens_out: remote["completion_tokens"] || usage.tokens_out
    }
  end

  defp redact(nil), do: nil

  defp redact(term) when is_binary(term) do
    term
    |> String.replace(~r/sk-[A-Za-z0-9_-]{10,}/, "sk-***")
    |> String.slice(0, 800)
  end

  defp redact(term), do: term |> inspect() |> redact()
end
