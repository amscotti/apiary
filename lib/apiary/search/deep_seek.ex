defmodule Apiary.Search.DeepSeek do
  @moduledoc "DeepSeek's Search API: same bearer key as chat, $0.75 per 1k requests."

  @behaviour Apiary.Search

  @impl true
  def search(query, opts \\ []) do
    config = Application.get_env(:apiary, :search, [])
    base_url = Keyword.get(config, :base_url, "https://api.deepseek.com")
    api_key = Keyword.get(config, :api_key)
    count = Keyword.get(opts, :count, 8)
    need_content = Keyword.get(opts, :need_content, true)

    if is_nil(api_key) or api_key == "" do
      {:error, :missing_api_key}
    else
      body = %{query: query, count: count, need_content: need_content}

      case Req.post(base_url <> "/v1/tools/search",
             json: body,
             headers: [{"authorization", "Bearer " <> api_key}],
             receive_timeout: 20_000,
             retry: false
           ) do
        {:ok, %Req.Response{status: 200, body: %{"results" => results}}} ->
          {:ok, results |> Enum.map(&normalize/1) |> Enum.uniq_by(& &1.url)}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, {:http, status, redact(body)}}

        {:error, reason} ->
          {:error, {:transport, redact(reason)}}
      end
    end
  end

  defp normalize(r) do
    %{
      title: r["title"] || "(untitled)",
      url: r["url"],
      snippet: r["snippet"] || "",
      summary: r["summary"] || r["snippet"] || "",
      site: r["site_name"],
      date: r["date"],
      authority: r["authority"],
      score: r["rerank_score"]
    }
  end

  defp redact(reason) do
    reason
    |> inspect()
    |> String.replace(~r/sk-[A-Za-z0-9_-]{10,}/, "sk-***")
    |> String.slice(0, 400)
  end
end
