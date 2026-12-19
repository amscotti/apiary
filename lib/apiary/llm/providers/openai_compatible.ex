defmodule Apiary.LLM.Providers.OpenAICompatible do
  @moduledoc """
  OpenAI-compatible chat completions over SSE, using Req's `:into` callback.
  Parser state lives in `resp.private` because the callback is a pure function.

  Works with any API that speaks `POST {base_url}/chat/completions` (OpenAI,
  OpenRouter, Together, vLLM, Ollama, ...). Other providers reuse
  `stream_with/3` with their own defaults (see `Apiary.LLM.Providers.DeepSeek`).

  Settings read by `stream_with/3`: `:base_url`, `:api_key`, `:timeout_ms`,
  `:path`, `:reasoning_field`, `:max_tokens_fallback`, `:reasoning_effort`,
  `:json_mode`, `:plug`.
  """

  @behaviour Apiary.LLM.Client
  @behaviour Apiary.LLM.Provider

  alias Apiary.LLM.{Config, Error, SSE}
  alias Apiary.Secrets

  @impl Apiary.LLM.Provider
  def id, do: :openai_compatible

  @impl Apiary.LLM.Provider
  def label, do: "OpenAI-compatible"

  @impl Apiary.LLM.Provider
  def default_model, do: nil

  @impl Apiary.LLM.Provider
  def defaults do
    [path: "/chat/completions", reasoning_field: "reasoning_content", max_tokens_fallback: nil]
  end

  @impl Apiary.LLM.Client
  def stream(request, on_delta) do
    stream_with(request, on_delta, settings(defaults()))
  end

  @doc "Provider defaults overlaid with the non-nil values of `config :apiary, :llm`."
  def settings(defaults) do
    Keyword.merge(defaults, Enum.reject(Config.all(), fn {_k, v} -> is_nil(v) end))
  end

  @doc "Runs one streamed chat completion; keyless endpoints receive no Authorization header."
  def stream_with(request, on_delta, settings) do
    base_url = String.trim(settings[:base_url] || "")
    api_key = String.trim(settings[:api_key] || "")
    timeout = Keyword.get(settings, :timeout_ms, 180_000)
    req_opts = Keyword.take(settings, [:plug])
    headers = [{"accept", "text/event-stream"}]

    ctx = %{
      url:
        String.trim_trailing(base_url, "/") <> Keyword.get(settings, :path, "/chat/completions"),
      headers:
        if(api_key == "", do: headers, else: [{"authorization", "Bearer " <> api_key} | headers]),
      timeout: timeout,
      req_opts: req_opts,
      reasoning_field: Keyword.get(settings, :reasoning_field, "reasoning_content"),
      max_tokens_fallback: Keyword.get(settings, :max_tokens_fallback)
    }

    if base_url == "" do
      {:error, :missing_base_url}
    else
      reasoning_effort =
        Map.get(request, :reasoning_effort) || Keyword.get(settings, :reasoning_effort)

      json_mode? =
        Keyword.get(settings, :json_mode, false) == true and
          Map.get(request, :purpose) in [:plan, :followup, :steer, :turn]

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

      delays =
        Keyword.get(
          settings,
          :retry_delays_ms,
          Application.get_env(:apiary, :llm_retry_delays_ms, [300, 900])
        )

      ctx =
        Map.merge(ctx, %{
          preflight: request[:preflight],
          on_retry: request[:on_retry],
          retries: length(delays)
        })

      stream_with_retries(ctx, body, request.messages, on_delta, delays)
    end
  end

  defp stream_with_retries(ctx, body, messages, on_delta, delays) do
    case run_attempt(ctx, body, messages, on_delta) do
      {:retry, reason, retry_after_ms} when delays != [] ->
        [delay | rest] = delays
        wait_ms = min(max(delay, retry_after_ms || 0), 5_000)

        if ctx.on_retry,
          do: ctx.on_retry.(reason, ctx.retries - length(rest), ctx.retries, wait_ms)

        if wait_ms > 0, do: Process.sleep(wait_ms)

        with {:ok, body} <- retry_body(ctx, body) do
          stream_with_retries(ctx, body, messages, on_delta, rest)
        end

      {:retry, reason, _retry_after_ms} ->
        {:error, reason}

      other ->
        other
    end
  end

  defp retry_body(%{preflight: nil}, body), do: {:ok, body}

  defp retry_body(ctx, body) do
    with {:ok, remaining} <- ctx.preflight.() do
      {:ok, %{body | max_tokens: min(body.max_tokens, remaining)}}
    end
  end

  defp run_attempt(ctx, body, messages, on_delta) do
    fallback = ctx.max_tokens_fallback

    case do_stream(ctx, body, messages, on_delta) do
      {:error, {:http, 400, err_body} = reason, _meta} ->
        if is_integer(fallback) and body.max_tokens > fallback and max_tokens_error?(err_body) do
          if ctx.on_retry, do: ctx.on_retry.(reason, 1, 1, 0)

          with {:ok, body} <- retry_body(ctx, %{body | max_tokens: fallback}) do
            do_stream(ctx, body, messages, on_delta) |> unwrap_attempt()
          end
        else
          {:error, reason}
        end

      {:error, reason, %{emitted?: false, retry_after_ms: retry_after_ms}} ->
        if Error.retryable?(reason), do: {:retry, reason, retry_after_ms}, else: {:error, reason}

      {:error, reason, _meta} ->
        {:error, reason}

      {:ok, result} ->
        {:ok, result}
    end
  end

  defp unwrap_attempt({:ok, result}), do: {:ok, result}
  defp unwrap_attempt({:error, reason, _meta}), do: {:error, reason}

  defp max_tokens_error?(body) do
    down = body |> to_string() |> String.downcase()
    String.contains?(down, "max_tokens") or String.contains?(down, "max_completion_tokens")
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp do_stream(ctx, body, messages, on_delta) do
    %{url: url, headers: headers, timeout: timeout, req_opts: req_opts} = ctx
    field = ctx.reasoning_field
    Process.put(:apiary_delta_emitted, false)

    wrapped_delta = fn chunk ->
      Process.put(:apiary_delta_emitted, true)
      if is_function(on_delta, 1), do: on_delta.(chunk)
    end

    init = %{
      text: "",
      reasoning: "",
      usage: %{tokens_in: 0, tokens_out: 0},
      finish: nil,
      saw_done?: false,
      error: nil
    }

    try do
      opts =
        [
          json: body,
          headers: headers,
          retry: false,
          receive_timeout: timeout,
          into: fn {:data, chunk}, {req, resp} ->
            if resp.status == 200 do
              {events, sse} = SSE.push(Map.get(resp.private, :sse, SSE.new()), chunk)

              {state, _} =
                Enum.reduce(events, {Map.get(resp.private, :acc, init), :ok}, fn event, acc ->
                  absorb(event, acc, wrapped_delta, field)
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

      response = Req.post!(url, opts)
      emitted? = Process.get(:apiary_delta_emitted, false)

      case response do
        %Req.Response{status: 200, private: private} ->
          sse = Map.get(private, :sse, SSE.new())
          acc = Map.get(private, :acc, init)
          {tail_events, _} = SSE.flush(sse)

          {acc, _} =
            Enum.reduce(tail_events, {acc, :ok}, fn event, state_acc ->
              absorb(event, state_acc, wrapped_delta, field)
            end)

          emitted? = Process.get(:apiary_delta_emitted, emitted?)

          cond do
            acc.error != nil ->
              {:error, {:stream_error, redact(acc.error)},
               %{emitted?: emitted?, retry_after_ms: nil}}

            acc.text == "" and acc.reasoning == "" and is_nil(acc.finish) ->
              {:error, :empty_stream, %{emitted?: false, retry_after_ms: nil}}

            is_nil(acc.finish) and not acc.saw_done? ->
              {:error, :incomplete_stream, %{emitted?: emitted?, retry_after_ms: nil}}

            true ->
              {:ok,
               %{
                 text: acc.text,
                 reasoning: acc.reasoning,
                 finish_reason: acc.finish,
                 usage: ensure_usage(acc.usage, messages, acc.text, acc.reasoning)
               }}
          end

        %Req.Response{status: status, private: private, body: resp_body} = resp ->
          error_body = Map.get(private, :error_body)
          raw = if is_binary(error_body) and error_body != "", do: error_body, else: resp_body

          {:error, {:http, status, redact(raw)},
           %{emitted?: false, retry_after_ms: parse_retry_after(resp)}}
      end
    rescue
      e in Req.TransportError ->
        {:error, {:transport, redact(Exception.message(e))},
         %{emitted?: Process.get(:apiary_delta_emitted, false), retry_after_ms: nil}}

      e ->
        {:error, {:exception, redact(Exception.message(e))},
         %{emitted?: Process.get(:apiary_delta_emitted, false), retry_after_ms: nil}}
    after
      Process.delete(:apiary_delta_emitted)
    end
  end

  defp absorb(:done, {acc, _}, _on_delta, _field), do: {%{acc | saw_done?: true}, :done}

  defp absorb({:data, %{"error" => err}}, {acc, _}, _on_delta, _field) when not is_nil(err) do
    {%{acc | error: err}, :error}
  end

  defp absorb({:data, chunk}, {acc, _}, on_delta, field) when is_map(chunk) do
    choice = get_in(chunk, ["choices", Access.at(0)]) || %{}
    delta = choice["delta"] || %{}
    content = delta["content"] || ""
    reasoning = delta[field] || ""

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

  defp absorb(_other, acc, _on_delta, _field), do: acc

  defp ensure_usage(%{tokens_in: 0, tokens_out: 0}, messages, text, reasoning)
       when text != "" or reasoning != "" do
    in_chars =
      Enum.reduce(messages || [], 0, fn m, sum ->
        content = Map.get(m, :content) || Map.get(m, "content") || ""
        sum + String.length(to_string(content))
      end)

    out_chars = String.length(text) + String.length(reasoning)

    %{
      tokens_in: max(1, div(in_chars, 4)),
      tokens_out: max(1, div(out_chars, 4)),
      estimated: true
    }
  end

  defp ensure_usage(usage, _messages, _text, _reasoning), do: usage

  defp parse_retry_after(resp) do
    case Req.Response.get_header(resp, "retry-after") do
      [val | _] ->
        case Integer.parse(String.trim(val)) do
          {secs, ""} when secs > 0 -> min(secs * 1000, 5_000)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp merge_usage(usage, nil), do: usage

  defp merge_usage(usage, remote) do
    %{
      tokens_in: remote["prompt_tokens"] || usage.tokens_in,
      tokens_out: remote["completion_tokens"] || usage.tokens_out
    }
  end

  defp redact(term), do: Secrets.redact(term, 800)
end
