defmodule Apiary.LLM.Provider do
  @moduledoc """
  Registry and contract for chat-completion providers.

  A provider module implements both `Apiary.LLM.Client` (the `stream/2` call the
  swarm uses) and this behaviour (metadata the UI and config layer use).

  ## Adding a provider

    1. Create `lib/apiary/llm/providers/my_provider.ex` implementing
       `Apiary.LLM.Client` and `Apiary.LLM.Provider`. For any OpenAI-compatible
       API, build your settings and call
       `Apiary.LLM.Providers.OpenAICompatible.stream_with/3`; for a different wire
       format, write the HTTP/stream handling yourself and return the same
       `{:ok, %{text:, reasoning:, finish_reason:, usage:}}` result.
    2. Add the module to `@providers` below.
    3. Map its environment variables in `config/runtime.exs` (the
       `APIARY_LLM_PROVIDER` case) and document them in the README.
    4. Add a `Req.Test` stub test next to `test/apiary/llm/provider_test.exs`.
  """

  @callback id() :: atom()
  @callback label() :: String.t()
  @callback default_model() :: String.t() | nil
  @callback defaults() :: keyword()

  @providers [Apiary.LLM.Providers.DeepSeek, Apiary.LLM.Providers.OpenAICompatible]

  @doc "All registered provider modules."
  def all, do: @providers

  def known_ids, do: Enum.map(@providers, & &1.id())

  @doc "The module for a provider id; raises with the known ids when unknown."
  def module(id) do
    Enum.find(@providers, &(&1.id() == id)) ||
      raise ArgumentError,
            "unknown LLM provider #{inspect(id)} (known: #{inspect(known_ids())})"
  end

  def label(id), do: module(id).label()

  def default_model(id), do: module(id).default_model()
end
