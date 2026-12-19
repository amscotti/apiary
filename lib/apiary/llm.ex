defmodule Apiary.LLM do
  @moduledoc """
  Model access facade. Demo runs use the scripted model; live runs use the
  configured provider (see `Apiary.LLM.Provider`).
  """

  alias Apiary.LLM.{Config, Provider}
  alias Apiary.LLM.Providers.{DeepSeek, OpenAICompatible}

  defdelegate client_for(run), to: Apiary.LLM.Client
  defdelegate impl(), to: Apiary.LLM.Client
  defdelegate stream(request, on_delta), to: Apiary.LLM.Client

  @doc "Whether the live client has its required settings, without making a request."
  @spec configured?() :: boolean()
  def configured? do
    case impl() do
      DeepSeek -> Config.present?(:api_key)
      OpenAICompatible -> Config.present?(:base_url) and Config.present?(:model)
      _custom -> true
    end
  end

  @doc "Runs one non-streaming-to-the-UI completion for `run`."
  def complete(run, request) do
    client_for(run).stream(request, fn _ -> :ok end)
  end

  @doc "The model for an agent role: the verifier may use its own."
  def model_for(:verifier, run), do: Config.verifier_model() || run.model
  def model_for(_role, run), do: run.model

  @doc "The model name shown in the UI."
  defdelegate default_model(), to: Config

  @doc "The provider name shown in the UI."
  def provider_label do
    case Config.get(:client) do
      nil -> Provider.label(Config.provider())
      client -> if client in Provider.all(), do: client.label(), else: "Custom"
    end
  end
end
