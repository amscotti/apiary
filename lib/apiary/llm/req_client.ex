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
    req_opts = Keyword.take(config, [:plug])

    cond do
      is_nil(api_key) or api_key == "" ->
        {:error, :missing_api_key}

      true ->
        reasoning_effort =
          Map.get(request, :reasoning_effort) || Keyword.get(config, :reasoning_effort)

        json_mode? =
          Keyword.get(config, :json_mode, false) == true and
            Map.get(request, :purpose) in [:plan, :steer, :turn]

        body =
          %{
            model: request.model,
            messages: request.messages,
            stream: true,
            stream_options: %{include_usage: true},
            temperature: Map.get(request, :temperature, 0.4),
            max_tokens: Map.get(request, :max_tokens, 2400)
          }
          |> maybe_put(:reasoning_effort, reasoning_effort)
          |> maybe_put(
            :response_format,
            if(json_mode?, do: %{type: "json_object"}, else: nil)
          )

        case do_stream(base_url, api_key, timeout, body, on_delta, req_opts) do
          {:error, {:http, 400, _}} when body.max_tokens > 8192 ->
            do_stream(base_url, api_key, timeout, %{body | max_tokens: 8192}, on_delta, req_opts)

          other ->
            other
        end
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp do_stream(base_url, api_key, timeout, body, on_delta, req_opts) do
    init = %{
      text: "",
      reasoning: "",
      usage: %{tokens_in: 0, tokens_out: 0},
      finish: nil,
      error: nil
    }

    try do
      opts =
        [
          json: body,
          headers: [
            {"authorization", "Bearer " <> api_key},
            {"accept", "text/event-stream"}
          ],
          finch: [receive_timeout: timeout],
          retry: false,
          receive_timeout: timeout,
          into: fn {:data, chunk}, {req, resp} ->
            if resp.status == 200 do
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
            else
              private =
                Map.update(resp.private, :error_body, chunk, fn existing -> existing <> chunk end)

              {:cont, {req, %{resp | private: private}}}
            end
          end
        ] ++ req_opts

      response = Req.post!(base_url <> "/chat/completions", opts)

      case response do
        %Req.Response{status: 200, private: private} ->
          sse = Map.get(private, :sse, SSE.new())
          acc = Map.get(private, :acc, init)
          {tail_events, _} = SSE.flush(sse)

          {acc, _} =
            Enum.reduce(tail_events, {acc, :ok}, fn event, state_acc ->
              absorb(event, state_acc, on_delta)
            end)

          cond do
            acc.error != nil ->
              {:error, {:stream_error, redact(acc.error)}}

            acc.text == "" and acc.reasoning == "" and is_nil(acc.finish) ->
              {:error, :empty_stream}

            true ->
              {:ok,
               %{
                 text: acc.text,
                 reasoning: acc.reasoning,
                 finish_reason: acc.finish,
                 usage: acc.usage
               }}
          end

        %Req.Response{status: status, private: private, body: resp_body} ->
          error_body = Map.get(private, :error_body)
          raw = if is_binary(error_body) and error_body != "", do: error_body, else: resp_body
          {:error, {:http, status, redact(raw)}}
      end
    rescue
      e in Req.TransportError -> {:error, {:transport, redact(Exception.message(e))}}
      e -> {:error, {:exception, redact(Exception.message(e))}}
    end
  end

  defp absorb(:done, {acc, _}, _on_delta), do: {acc, :done}

  defp absorb({:data, %{"error" => err}}, {acc, _}, _on_delta) do
    {%{acc | error: err}, :error}
  end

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
