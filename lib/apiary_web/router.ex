defmodule ApiaryWeb.Router do
  use ApiaryWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {ApiaryWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :api_auth do
    plug ApiaryWeb.Plugs.ApiGuard
    plug ApiaryWeb.Plugs.ApiAuth
  end

  scope "/", ApiaryWeb do
    pipe_through :browser

    live "/", SwarmLive, :index
    live "/runs/:id", SwarmLive, :run

    get "/runs/:id/artifacts/:name", ArtifactController, :show
  end

  scope "/", ApiaryWeb do
    pipe_through :api

    get "/healthz", HealthController, :show
  end

  scope "/api", ApiaryWeb.API do
    pipe_through [:api_auth, :api]

    get "/runs", RunController, :index
    post "/runs", RunController, :create
    get "/runs/:id", RunController, :show
    get "/runs/:id/messages", RunController, :messages
    post "/runs/:id/messages", RunController, :create_message
    post "/runs/:id/stop", RunController, :stop
  end

  scope "/api", ApiaryWeb.API do
    pipe_through [:api_auth]

    get "/runs/:id/report", RunController, :report
    get "/runs/:id/events", EventController, :stream
  end

  scope "/mcp", ApiaryWeb do
    pipe_through [:api_auth]

    post "/", McpController, :handle
    get "/", McpController, :method_not_allowed
    delete "/", McpController, :delete_session
  end

  if Application.compile_env(:apiary, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: ApiaryWeb.Telemetry
    end
  end
end
