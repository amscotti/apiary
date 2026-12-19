defmodule Apiary.LLM.Providers.DeepSeek do
  @moduledoc """
  DeepSeek chat completions: the OpenAI-compatible client with DeepSeek's host,
  `reasoning_content` field and 8192-token fallback preset.
  """

  @behaviour Apiary.LLM.Client
  @behaviour Apiary.LLM.Provider

  alias Apiary.LLM.Config
  alias Apiary.LLM.Providers.OpenAICompatible

  @impl Apiary.LLM.Provider
  def id, do: :deepseek

  @impl Apiary.LLM.Provider
  def label, do: "DeepSeek"

  @impl Apiary.LLM.Provider
  def default_model, do: "deepseek-flash"

  @impl Apiary.LLM.Provider
  def defaults do
    [
      base_url: "https://api.deepseek.com/v1",
      path: "/chat/completions",
      reasoning_field: "reasoning_content",
      max_tokens_fallback: 8192
    ]
  end

  @impl Apiary.LLM.Client
  def stream(request, on_delta) do
    if Config.present?(:api_key) do
      OpenAICompatible.stream_with(request, on_delta, OpenAICompatible.settings(defaults()))
    else
      {:error, :missing_api_key}
    end
  end
end
