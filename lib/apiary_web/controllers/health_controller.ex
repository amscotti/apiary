defmodule ApiaryWeb.HealthController do
  use ApiaryWeb, :controller

  def show(conn, _params) do
    json(conn, %{ok: true, version: "0.1.0"})
  end
end
