import Config

config :apiary, Apiary.Repo,
  database: Path.expand("../apiary_dev.db", __DIR__),
  pool_size: 1,
  journal_mode: :wal,
  busy_timeout: 5000,
  stacktrace: true,
  show_sensitive_data_on_connection_error: true

config :apiary, ApiaryWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4000],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "jXeRylFM16JkQV8rI0vob6CesFdNBupGzMEo3KxoneSXGIcHwmvZMoycZlYuzw22",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:apiary, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:apiary, ~w(--watch)]}
  ]

config :apiary, dev_routes: true

config :logger, :default_formatter, format: "[$level] $message\n"

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  debug_heex_annotations: true,
  debug_attributes: false,
  enable_expensive_runtime_checks: true
