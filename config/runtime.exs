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

if System.get_env("PHX_SERVER") do
  config :apiary, ApiaryWeb.Endpoint, server: true
end

config :apiary, ApiaryWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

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

parse_pos_int = fn value, default ->
  case value && Integer.parse(String.trim(value)) do
    {n, ""} when n > 0 -> n
    _ -> default
  end
end

parse_limit = fn value ->
  case value && String.trim(value) do
    nil ->
      :infinity

    "" ->
      :infinity

    lower when lower in ["0", "infinity", "unlimited"] ->
      :infinity

    other ->
      case Integer.parse(other) do
        {n, ""} when n > 0 -> n
        _ -> :infinity
      end
  end
end

llm_key = System.get_env("APIARY_LLM_API_KEY") || System.get_env("DEEPSEEK_API_KEY")
reasoning_effort = System.get_env("APIARY_REASONING_EFFORT")
json_mode = System.get_env("APIARY_LLM_JSON_MODE") in ["on", "true", "1"]

llm_base =
  [
    model: System.get_env("APIARY_MODEL") || "deepseek-flash",
    verifier_model: System.get_env("APIARY_MODEL_VERIFIER"),
    timeout_ms: parse_pos_int.(System.get_env("APIARY_LLM_TIMEOUT_MS"), 180_000),
    reasoning_effort:
      if(is_binary(reasoning_effort) and reasoning_effort != "", do: reasoning_effort),
    json_mode: json_mode
  ]

if config_env() != :test do
  config :apiary,
         :llm,
         llm_base ++
           [
             client: Apiary.LLM.ReqClient,
             base_url: System.get_env("APIARY_LLM_BASE_URL") || "https://api.deepseek.com/v1",
             api_key: llm_key
           ]

  config :apiary, :search,
    provider: Apiary.Search.DeepSeek,
    base_url: System.get_env("APIARY_SEARCH_BASE_URL") || "https://api.deepseek.com",
    api_key: llm_key,
    enabled: System.get_env("APIARY_SEARCH", "on") != "off"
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

config :apiary, :limits,
  max_agents: parse_pos_int.(System.get_env("APIARY_MAX_AGENTS"), 6),
  max_concurrency: parse_pos_int.(System.get_env("APIARY_MAX_CONCURRENCY"), 6),
  max_tokens_per_run: parse_limit.(System.get_env("APIARY_MAX_TOKENS_RUN")),
  max_tokens_per_agent: parse_limit.(System.get_env("APIARY_MAX_TOKENS_AGENT")),
  max_messages: parse_limit.(System.get_env("APIARY_MAX_MESSAGES")),
  max_turns_per_agent: parse_limit.(System.get_env("APIARY_MAX_TURNS_AGENT")),
  max_reply_depth: 12,
  max_searches_per_agent: parse_limit.(System.get_env("APIARY_MAX_SEARCHES_AGENT"))
