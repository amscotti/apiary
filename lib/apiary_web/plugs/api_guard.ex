defmodule ApiaryWeb.Plugs.ApiGuard do
  @moduledoc """
  Guards `/api/*` and `/mcp` against cross-site browser requests (`Origin`)
  and non-JSON mutating payloads (such as cross-site `<form>` submissions).
  """

  import Plug.Conn

  @behaviour Plug

  @mutating_methods ["POST", "PUT", "PATCH"]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with :ok <- check_origin(conn),
         :ok <- check_content_type(conn) do
      conn
    else
      {:error, status, code, message} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(%{error: code, message: message}))
        |> halt()
    end
  end

  defp check_origin(conn) do
    case get_req_header(conn, "origin") do
      [] ->
        :ok

      [raw_origin | _] ->
        if origin_allowed?(raw_origin, conn) do
          :ok
        else
          {:error, 403, "forbidden_origin", "Cross-origin requests are not allowed."}
        end
    end
  end

  defp origin_allowed?(raw_origin, conn) do
    uri = URI.parse(String.trim(raw_origin))
    origin_host = uri.host && String.downcase(uri.host)
    req_host = String.downcase(conn.host || "")
    origin_port = uri.port || default_port(uri.scheme)

    host_match? =
      origin_host != nil and
        (origin_host == req_host or
           (origin_host in ["localhost", "127.0.0.1"] and req_host in ["localhost", "127.0.0.1"]))

    host_match? and origin_port == conn.port
  end

  defp default_port("http"), do: 80
  defp default_port("https"), do: 443
  defp default_port(_), do: nil

  defp check_content_type(%{method: method} = conn) when method in @mutating_methods do
    case get_req_header(conn, "content-type") do
      [] ->
        if has_body_params?(conn.body_params) do
          {:error, 415, "unsupported_media_type", "Content-Type must be application/json."}
        else
          :ok
        end

      [ct | _] ->
        if json_media_type?(ct) do
          :ok
        else
          {:error, 415, "unsupported_media_type", "Content-Type must be application/json."}
        end
    end
  end

  defp check_content_type(_conn), do: :ok

  defp has_body_params?(%Plug.Conn.Unfetched{}), do: false
  defp has_body_params?(params) when is_map(params), do: map_size(params) > 0
  defp has_body_params?(_), do: false

  defp json_media_type?(raw) when is_binary(raw) do
    mime = raw |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()
    mime == "application/json" or String.ends_with?(mime, "+json")
  end
end
