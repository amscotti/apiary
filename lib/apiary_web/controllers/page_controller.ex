defmodule ApiaryWeb.PageController do
  use ApiaryWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end
end
