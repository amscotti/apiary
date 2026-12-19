defmodule Apiary.LLM.ProviderTest do
  use ExUnit.Case, async: false

  alias Apiary.{LLM, Search}
  alias Apiary.LLM.{Client, Provider, Request}
  alias Apiary.LLM.Providers.{DeepSeek, OpenAICompatible}

  setup do
    previous_llm = Application.get_env(:apiary, :llm)
    previous_search = Application.get_env(:apiary, :search)

    on_exit(fn ->
      restore(:llm, previous_llm)
      restore(:search, previous_search)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:apiary, key)
  defp restore(key, value), do: Application.put_env(:apiary, key, value)

  test "the registered provider is used unless a :client override is set" do
    Application.put_env(:apiary, :llm, provider: :deepseek)
    assert Client.impl() == DeepSeek

    Application.put_env(:apiary, :llm, provider: :openai_compatible)
    assert Client.impl() == OpenAICompatible

    Application.put_env(:apiary, :llm, provider: :deepseek, client: Apiary.LLM.Scripted)
    assert Client.impl() == Apiary.LLM.Scripted
  end

  test "unknown providers raise with the known ids" do
    assert_raise ArgumentError, ~r/known:/, fn -> Provider.module(:nope) end
  end

  test "DeepSeek requires a nonblank key even with a custom endpoint" do
    for key <- [nil, "", "  "] do
      Application.put_env(:apiary, :llm,
        provider: :deepseek,
        base_url: "http://localhost:8080/v1",
        api_key: key,
        plug: {Req.Test, __MODULE__}
      )

      refute LLM.configured?()
      assert {:error, :missing_api_key} = LLM.stream(%{model: "m", messages: []}, nil)
    end

    Application.put_env(:apiary, :llm, api_key: "k")
    assert LLM.configured?()
  end

  test "OpenAI-compatible readiness requires a base URL and model but no API key" do
    opts = [provider: :openai_compatible, base_url: "http://localhost:11434/v1", model: "local"]
    Application.put_env(:apiary, :llm, opts)
    assert LLM.configured?()

    for key <- [:base_url, :model], missing <- [nil, "  "] do
      Application.put_env(:apiary, :llm, Keyword.put(opts, key, missing))
      refute LLM.configured?()
    end

    Application.put_env(:apiary, :llm, client: Apiary.LLM.Scripted)
    assert LLM.configured?()
  end

  test "DeepSeek defaults to the DeepSeek host and chat completions path" do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, {:request, conn.host, conn.request_path})

      Plug.Conn.send_resp(
        conn,
        200,
        "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
      )
    end)

    Application.put_env(:apiary, :llm, api_key: "k", plug: {Req.Test, __MODULE__})

    assert {:ok, %{text: "hi"}} = DeepSeek.stream(%{model: "m", messages: []}, nil)
    assert_received {:request, "api.deepseek.com", "/v1/chat/completions"}
  end

  test "the generic OpenAI-compatible provider needs an explicit base_url" do
    Application.put_env(:apiary, :llm, api_key: "k")

    assert {:error, :missing_base_url} =
             OpenAICompatible.stream(%{model: "m", messages: []}, nil)
  end

  test "model_for honours the verifier override" do
    Application.put_env(:apiary, :llm, verifier_model: "judge")
    assert LLM.model_for(:verifier, %{model: "m"}) == "judge"
    assert LLM.model_for(:worker, %{model: "m"}) == "m"

    Application.put_env(:apiary, :llm, [])
    assert LLM.model_for(:verifier, %{model: "m"}) == "m"
  end

  test "requests carry per-purpose defaults and accept overrides" do
    request = Request.new(:turn, "m", [])
    assert request.temperature == 0.5
    assert request.max_tokens == 16_384
    assert request.purpose == :turn

    assert Request.new(:plan, "m", []).max_tokens == 4_096
    assert Request.new(:turn, "m", [], max_tokens: 10).max_tokens == 10
  end

  test "configured API keys are redacted literally" do
    Application.put_env(:apiary, :llm, api_key: "abcd1234efgh")

    redacted = Apiary.Secrets.redact("failed with key abcd1234efgh and Bearer tok123", 200)

    refute redacted =~ "abcd1234efgh"
    refute redacted =~ "tok123"
  end

  test "live search requires an independent key; demo search only needs the switch" do
    Application.put_env(:apiary, :llm, api_key: "chat")
    Application.put_env(:apiary, :search, provider: Search.DeepSeek, api_key: " ", enabled: true)

    refute Search.configured?()
    refute Search.enabled?()
    refute Search.enabled?(%{mode: :live})
    assert {:error, :search_disabled} = Search.search("q")
    assert Search.enabled?(%{mode: :demo})
    assert Search.provider_for(%{mode: :demo}) == Search.Stub
    assert {:ok, [_ | _]} = Search.search_for(%{mode: :demo}, "q")

    Application.put_env(:apiary, :search, api_key: "search", enabled: false)
    assert Search.configured?()
    refute Search.enabled?()
    refute Search.enabled?(%{mode: :demo})
    assert {:error, :search_disabled} = Search.search_for(%{mode: :demo}, "q")

    Application.put_env(:apiary, :search, api_key: "search")
    assert Search.enabled?(%{mode: :live})

    Application.put_env(:apiary, :search, provider: Search.Stub)
    assert Search.enabled?()
  end
end
