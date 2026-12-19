defmodule Apiary.LLM.Client do
  @moduledoc """
  Provider boundary. Anything implementing this behaviour can drive an agent:
  a registered provider (`Apiary.LLM.Provider`), the scripted demo model, or a
  test double.

  The active client is `config :apiary, :llm, client: Module` when set (tests and
  harnesses use this override), otherwise the module registered for
  `config :apiary, :llm, provider: id`.
  """

  alias Apiary.LLM.{Config, Provider}

  @type usage :: %{
          required(:tokens_in) => non_neg_integer(),
          required(:tokens_out) => non_neg_integer(),
          optional(:estimated) => true
        }
  @type result :: %{
          text: String.t(),
          reasoning: String.t(),
          finish_reason: String.t() | nil,
          usage: usage()
        }

  @callback stream(request :: map(), on_delta :: (String.t() -> any())) ::
              {:ok, result()} | {:error, term()}

  def impl do
    Config.get(:client) || Provider.module(Config.provider())
  end

  @doc "Demo runs always use the scripted model, whatever the environment says."
  def client_for(%{mode: :demo}), do: Apiary.LLM.Scripted
  def client_for(_run), do: impl()

  def stream(request, on_delta) do
    impl().stream(request, on_delta)
  end
end
