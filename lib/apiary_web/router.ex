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

  if Application.compile_env(:apiary, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: ApiaryWeb.Telemetry
    end
  end
end
