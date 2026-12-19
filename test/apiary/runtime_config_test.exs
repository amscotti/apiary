defmodule Apiary.RuntimeConfigTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @variables ~w(APIARY_LLM_PROVIDER APIARY_LLM_BASE_URL APIARY_MODEL APIARY_LLM_API_KEY
                DEEPSEEK_API_KEY APIARY_SEARCH APIARY_SEARCH_BASE_URL APIARY_SEARCH_API_KEY
                APIARY_PUBLIC_URL)

  setup %{tmp_dir: tmp_dir} do
    previous = Map.take(System.get_env(), @variables)
    Enum.each(@variables, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(@variables, &System.delete_env/1)
      System.put_env(previous)
    end)

    # Resolve ../.env relative to the test directory, never the developer's checkout.
    path = Path.join(tmp_dir, "config/runtime.exs")
    source = File.read!(Path.expand("../../config/runtime.exs", __DIR__))
    {:ok, read: fn -> Config.Reader.eval!(path, source, env: :dev)[:apiary] end}
  end

  test "a compatible model and DeepSeek search never inherit each other's keys", %{read: read} do
    System.put_env(%{
      "APIARY_LLM_PROVIDER" => "openai_compatible",
      "APIARY_LLM_BASE_URL" => "http://localhost:11434/v1",
      "APIARY_MODEL" => "local",
      "APIARY_LLM_API_KEY" => "chat"
    })

    config = read.()
    assert config[:llm][:api_key] == "chat"
    assert config[:search][:api_key] == nil

    System.put_env("APIARY_LLM_API_KEY", "  ")
    System.put_env("DEEPSEEK_API_KEY", "deepseek")
    config = read.()
    assert config[:llm][:api_key] == nil
    assert config[:search][:api_key] == "deepseek"

    System.put_env("APIARY_MODEL", "  ")
    assert_raise RuntimeError, ~r/requires APIARY_LLM_BASE_URL and APIARY_MODEL/, read
  end

  test "only default DeepSeek endpoints share credentials implicitly", %{read: read} do
    System.put_env("DEEPSEEK_API_KEY", "deepseek")
    config = read.()
    assert config[:llm][:api_key] == "deepseek"
    assert config[:search][:api_key] == "deepseek"

    System.delete_env("DEEPSEEK_API_KEY")
    System.put_env("APIARY_LLM_API_KEY", "chat")
    System.put_env("APIARY_LLM_BASE_URL", "https://api.deepseek.com/v1/")
    assert read.()[:search][:api_key] == "chat"

    System.put_env("APIARY_LLM_BASE_URL", "https://gateway.test/v1")
    assert read.()[:search][:api_key] == nil

    System.put_env("DEEPSEEK_API_KEY", "deepseek")
    System.put_env("APIARY_SEARCH_BASE_URL", "https://search.test/")
    assert read.()[:search][:api_key] == nil

    System.put_env("APIARY_SEARCH_API_KEY", "search")
    System.put_env("APIARY_SEARCH", "off")
    config = read.()
    assert config[:llm][:api_key] == "chat"
    assert config[:search][:api_key] == "search"
    assert config[:search][:base_url] == "https://search.test"
    refute config[:search][:enabled]
  end

  test "public URL accepts an absolute HTTP(S) base, including a path", %{read: read} do
    System.put_env("APIARY_PUBLIC_URL", "https://example.test:8443/research/")
    assert read.()[:public_url] == "https://example.test:8443/research"

    for invalid <- ["relative", "https://", "https://example.test/?q=1", "ftp://example.test"] do
      System.put_env("APIARY_PUBLIC_URL", invalid)
      assert_raise RuntimeError, ~r/APIARY_PUBLIC_URL/, read
    end
  end
end
