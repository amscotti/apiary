defmodule Apiary.LLM.Client do
  @moduledoc """
  Provider boundary. Anything implementing this behaviour can drive an agent:
  the real OpenAI-compatible client, the scripted demo model, or a test double.
  """

  @type usage :: %{tokens_in: non_neg_integer(), tokens_out: non_neg_integer()}
  @type result :: %{
          text: String.t(),
          reasoning: String.t(),
          finish_reason: String.t() | nil,
          usage: usage()
        }

  @callback stream(request :: map(), on_delta :: (String.t() -> any())) ::
              {:ok, result()} | {:error, term()}

  def impl do
    Application.get_env(:apiary, :llm, [])
    |> Keyword.get(:client, Apiary.LLM.ReqClient)
  end

  @doc "Demo runs always use the scripted model, whatever the environment says."
  def client_for(%{mode: :demo}), do: Apiary.LLM.Scripted
  def client_for(_run), do: impl()

  def stream(request, on_delta) do
    impl().stream(request, on_delta)
  end
end
