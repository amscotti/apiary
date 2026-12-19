import Config

config :apiary, Apiary.Repo,
  database: Path.expand("../apiary_test.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 1,
  journal_mode: :wal,
  busy_timeout: 5000

config :apiary, ApiaryWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "testSecretKeyBaseForApiaryOnly1234567890abcdefghijklmnopqrstuvwxyz",
  server: false

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime

config :apiary, :scripted, delay_ms: 0
config :apiary, :llm, client: Apiary.LLM.Scripted, api_key: nil, base_url: "http://127.0.0.1:0"
config :apiary, :search, provider: Apiary.Search.Stub
config :apiary, :artifacts_root, Path.join(System.tmp_dir!(), "apiary_test_artifacts")
config :apiary, :verify_backoff_ms, 50
config :apiary, :turn_retry_backoff_ms, 10
config :apiary, :plan_retry_delay_ms, 10
config :apiary, :llm_retry_delays_ms, [1, 1]
config :apiary, :run_reap_ms, 60_000
config :apiary, :reconcile_on_boot, false
config :apiary, :skip_migrations, true

config :phoenix_live_view, enable_expensive_runtime_checks: true
config :phoenix, sort_verified_routes_query_params: true
