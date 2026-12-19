defmodule Apiary.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      ApiaryWeb.Telemetry,
      Apiary.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:apiary, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:apiary, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Apiary.PubSub},
      {Registry, keys: :unique, name: Apiary.AgentRegistry},
      {Registry, keys: :unique, name: Apiary.RunRegistry},
      {Task.Supervisor, name: Apiary.TaskSupervisor},
      Apiary.Swarm.RunMonitor,
      {DynamicSupervisor, strategy: :one_for_one, name: Apiary.RunSupervisor},
      ApiaryWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: Apiary.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    ApiaryWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp skip_migrations? do
    System.get_env("SKIP_MIGRATIONS") == "true" or
      Application.get_env(:apiary, :skip_migrations, false)
  end
end
