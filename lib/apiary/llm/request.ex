defmodule Apiary.LLM.Request do
  @moduledoc """
  Builds the provider-neutral request map handed to `Apiary.LLM.Client.stream/2`.
  It is a plain map so test doubles can pattern-match on `:purpose`, `:agent`
  and `:task`.
  """

  @defaults %{
    plan: [temperature: 0.2, max_tokens: 4_096],
    followup: [temperature: 0.2, max_tokens: 4_096],
    steer: [temperature: 0.2, max_tokens: 1_024],
    summary: [temperature: 0.2, max_tokens: 16_384],
    turn: [temperature: 0.5, max_tokens: 16_384]
  }

  @spec new(atom(), String.t(), [map()], keyword()) :: map()
  def new(purpose, model, messages, extra \\ []) do
    @defaults
    |> Map.get(purpose, [])
    |> Keyword.merge(extra)
    |> Map.new()
    |> Map.merge(%{model: model, messages: messages, purpose: purpose})
  end
end
