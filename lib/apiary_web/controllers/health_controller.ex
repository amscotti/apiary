defmodule ApiaryWeb.HealthController do
  use ApiaryWeb, :controller

  def show(conn, _params) do
    version = Application.spec(:apiary, :vsn) |> to_string()
    json(conn, %{ok: true, version: version})
  end
end
