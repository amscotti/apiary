defmodule Apiary.LLM.Config do
  @moduledoc """
  The only reader of `config :apiary, :llm`. Everything else asks this module,
  so provider settings stay in one place.
  """

  alias Apiary.LLM.Provider

  @doc "The raw keyword list."
  def all, do: Application.get_env(:apiary, :llm, [])

  def get(key, default \\ nil), do: Keyword.get(all(), key, default)

  def present?(key) do
    value = get(key)
    is_binary(value) and String.trim(value) != ""
  end

  @doc "The configured provider id (`:deepseek` unless changed)."
  def provider, do: get(:provider, :deepseek)

  @doc "The model used when a run does not name one."
  def default_model do
    get(:model) || Provider.default_model(provider()) || "deepseek-flash"
  end

  def verifier_model, do: get(:verifier_model)
end
