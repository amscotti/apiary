import Config

# Load a local .env file when present (outside :test). Real environment variables
# always win, so exporting a key in the shell still overrides the file.
env_file = Path.expand("../.env", __DIR__)

if config_env() != :test and File.exists?(env_file) do
  env_file
  |> File.stream!()
  |> Enum.each(fn line ->
    line = String.trim(line)

    cond do
      line == "" or String.starts_with?(line, "#") ->
        :ok

      true ->
        line = String.replace_prefix(line, "export ", "")

        case String.split(line, "=", parts: 2) do
          [key, value] ->
            key = String.trim(key)

            value =
              value
              |> String.trim()
              |> String.trim("\"")
              |> String.trim("'")

            if key != "" and System.get_env(key) == nil do
              System.put_env(key, value)
            end

          _ ->
            :ok
        end
    end
  end)
end

if config_env() != :test do
  if System.get_env("PHX_SERVER") do
    config :apiary, ApiaryWeb.Endpoint, server: true
  end

  config :apiary, ApiaryWeb.Endpoint,
    http: [port: String.to_integer(System.get_env("PORT", "4000"))]
end

if config_env() == :dev do
  config :apiary, ApiaryWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        ~r"priv/gettext/.*\.po$"E,
        ~r"lib/apiary_web/router\.ex$"E,
        ~r"lib/apiary_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /var/lib/apiary/apiary.db
      """

  config :apiary, Apiary.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5"),
    journal_mode: :wal,
    busy_timeout: 5000

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :apiary, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :apiary, ApiaryWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
    secret_key_base: secret_key_base
end

parse_pos_int = fn name, value, default ->
  Apiary.Config.parse_pos_int!(name, value, default)
end

parse_limit = fn name, value ->
  Apiary.Config.parse_limit!(name, value)
end

env = fn name ->
  case String.trim(System.get_env(name, "")) do
    "" -> nil
    value -> value
  end
end

json_mode = System.get_env("APIARY_LLM_JSON_MODE") in ["on", "true", "1"]

# Supported providers live in Apiary.LLM.Provider; add new ids here when adding one.
llm_provider =
  case System.get_env("APIARY_LLM_PROVIDER", "deepseek") do
    "deepseek" ->
      :deepseek

    "openai_compatible" ->
      :openai_compatible

    other ->
      raise "Unknown APIARY_LLM_PROVIDER=#{inspect(other)} (supported: deepseek, openai_compatible)"
  end

llm_base_url = if url = env.("APIARY_LLM_BASE_URL"), do: String.trim_trailing(url, "/")
model = env.("APIARY_MODEL")

if config_env() != :test and llm_provider == :openai_compatible and
     (llm_base_url in [nil, ""] or is_nil(model)) do
  raise "APIARY_LLM_PROVIDER=openai_compatible requires APIARY_LLM_BASE_URL and APIARY_MODEL"
end

llm_base =
  [
    provider: llm_provider,
    model: model,
    verifier_model: env.("APIARY_MODEL_VERIFIER"),
    timeout_ms:
      parse_pos_int.("APIARY_LLM_TIMEOUT_MS", System.get_env("APIARY_LLM_TIMEOUT_MS"), 180_000),
    reasoning_effort: env.("APIARY_REASONING_EFFORT"),
    json_mode: json_mode
  ]

if config_env() != :test do
  deepseek_key = env.("DEEPSEEK_API_KEY")
  llm_key = env.("APIARY_LLM_API_KEY") || if(llm_provider == :deepseek, do: deepseek_key)
  config :apiary, :llm, llm_base ++ [base_url: llm_base_url, api_key: llm_key]

  # Only the default DeepSeek services may share credentials implicitly.
  search_base = "https://api.deepseek.com"
  search_url = String.trim_trailing(env.("APIARY_SEARCH_BASE_URL") || search_base, "/")

  search_key =
    cond do
      key = env.("APIARY_SEARCH_API_KEY") ->
        key

      search_url != search_base ->
        nil

      deepseek_key ->
        deepseek_key

      llm_provider == :deepseek and llm_base_url in [nil, search_base, search_base <> "/v1"] ->
        llm_key

      true ->
        nil
    end

  config :apiary, :search,
    provider: Apiary.Search.DeepSeek,
    base_url: search_url,
    api_key: search_key,
    enabled: System.get_env("APIARY_SEARCH", "on") != "off"

  if public_url = env.("APIARY_PUBLIC_URL") do
    case URI.new(public_url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        config :apiary, :public_url, String.trim_trailing(public_url, "/")

      _ ->
        raise "APIARY_PUBLIC_URL must be an HTTP(S) base URL without credentials, query or fragment"
    end
  end
else
  config :apiary, :llm, llm_base
end

artifacts_root =
  case System.get_env("APIARY_ARTIFACTS_ROOT") do
    dir when is_binary(dir) and dir != "" ->
      dir

    _ ->
      if config_env() == :prod and is_binary(System.get_env("DATABASE_PATH")) do
        Path.join(Path.dirname(System.get_env("DATABASE_PATH")), "artifacts")
      else
        nil
      end
  end

if artifacts_root do
  config :apiary, :artifacts_root, artifacts_root
end

if config_env() != :test do
  case System.get_env("APIARY_API_TOKEN") do
    token when is_binary(token) ->
      trimmed = String.trim(token)
      if trimmed != "", do: config(:apiary, :api_token, trimmed)

    _ ->
      :ok
  end
end

config :apiary, :limits,
  max_agents: parse_pos_int.("APIARY_MAX_AGENTS", System.get_env("APIARY_MAX_AGENTS"), 6),
  max_concurrency:
    parse_pos_int.("APIARY_MAX_CONCURRENCY", System.get_env("APIARY_MAX_CONCURRENCY"), 6),
  max_tokens_per_run:
    parse_limit.("APIARY_MAX_TOKENS_RUN", System.get_env("APIARY_MAX_TOKENS_RUN")),
  max_tokens_per_agent:
    parse_limit.("APIARY_MAX_TOKENS_AGENT", System.get_env("APIARY_MAX_TOKENS_AGENT")),
  max_messages: parse_limit.("APIARY_MAX_MESSAGES", System.get_env("APIARY_MAX_MESSAGES")),
  max_turns_per_agent:
    parse_limit.("APIARY_MAX_TURNS_AGENT", System.get_env("APIARY_MAX_TURNS_AGENT")),
  max_reply_depth: 12,
  max_searches_per_agent:
    parse_limit.("APIARY_MAX_SEARCHES_AGENT", System.get_env("APIARY_MAX_SEARCHES_AGENT"))
