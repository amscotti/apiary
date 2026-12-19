defmodule Apiary.Search.DeepSeek do
  @moduledoc "DeepSeek's Search API: same bearer key as chat, $0.75 per 1k requests."

  @behaviour Apiary.Search

  @impl true
  def search(query, opts \\ []) do
    config = Application.get_env(:apiary, :search, [])
    base_url = Keyword.get(config, :base_url, "https://api.deepseek.com")
    api_key = Keyword.get(config, :api_key)
    count = Keyword.get(opts, :count, 8)
    need_content = Keyword.get(opts, :need_content, false)
    retry_delay_ms = Keyword.get(opts, :retry_delay_ms, 150)
    req_opts = Keyword.take(config, [:plug])

    if is_nil(api_key) or api_key == "" do
      {:error, :missing_api_key}
    else
      body = %{query: query, count: count, need_content: need_content}
      post_with_retry(base_url, api_key, body, req_opts, retry_delay_ms, 0)
    end
  end

  defp post_with_retry(base_url, api_key, body, req_opts, retry_delay_ms, attempt) do
    opts =
      [
        json: body,
        headers: [{"authorization", "Bearer " <> api_key}],
        receive_timeout: 20_000,
        retry: false
      ] ++ req_opts

    case Req.post(base_url <> "/v1/tools/search", opts) do
      {:ok, %Req.Response{status: 200, body: %{"results" => results}}} when is_list(results) ->
        {:ok,
         results
         |> Enum.filter(&is_map/1)
         |> Enum.map(&normalize/1)
         |> Enum.uniq_by(&(&1.url || {:no_url, &1.title, &1.snippet}))}

      {:ok, %Req.Response{status: 200, body: resp_body}} ->
        {:error, {:unexpected_response, redact(resp_body)}}

      {:ok, %Req.Response{status: status, body: resp_body}}
      when status in [408, 429] or status >= 500 ->
        maybe_retry(
          base_url,
          api_key,
          body,
          req_opts,
          retry_delay_ms,
          attempt,
          {:http, status, redact(resp_body)}
        )

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:http, status, redact(resp_body)}}

      {:error, reason} ->
        maybe_retry(
          base_url,
          api_key,
          body,
          req_opts,
          retry_delay_ms,
          attempt,
          {:transport, redact(reason)}
        )
    end
  end

  defp maybe_retry(base_url, api_key, body, req_opts, retry_delay_ms, attempt, _error)
       when attempt < 2 do
    if retry_delay_ms > 0, do: Process.sleep(retry_delay_ms * (attempt + 1))
    post_with_retry(base_url, api_key, body, req_opts, retry_delay_ms, attempt + 1)
  end

  defp maybe_retry(_base_url, _api_key, _body, _req_opts, _retry_delay_ms, _attempt, error) do
    {:error, error}
  end

  defp normalize(r) do
    %{
      title: Map.get(r, "title") || "(untitled)",
      url: Map.get(r, "url"),
      snippet: Map.get(r, "snippet") || "",
      summary: Map.get(r, "summary") || Map.get(r, "snippet") || "",
      site: Map.get(r, "site_name"),
      date: Map.get(r, "date"),
      authority: Map.get(r, "authority"),
      score: Map.get(r, "rerank_score")
    }
  end

  defp redact(reason), do: Apiary.Secrets.redact(reason, 400)
end
