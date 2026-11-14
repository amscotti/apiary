defmodule Apiary.LLM do
  @moduledoc "Model access facade. Demo runs use the scripted model; live runs use the provider."

  defdelegate client_for(run), to: Apiary.LLM.Client
  defdelegate impl(), to: Apiary.LLM.Client
  defdelegate stream(request, on_delta), to: Apiary.LLM.Client

  @doc "The model name shown in the UI."
  def default_model do
    Application.get_env(:apiary, :llm, []) |> Keyword.get(:model, "deepseek-v4-flash")
  end
end
