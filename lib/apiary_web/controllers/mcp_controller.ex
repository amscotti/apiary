defmodule ApiaryWeb.McpController do
  @moduledoc """
  Streamable HTTP MCP endpoint (`POST /mcp`, `GET /mcp`, `DELETE /mcp`) with no
  stdio shim required.
  """

  use ApiaryWeb, :controller

  alias ApiaryWeb.API.SwarmAPI
  alias ApiaryWeb.MCP.Server

  def handle(conn, _params) do
    opts = [base_url: SwarmAPI.base_url_from_conn(conn)]

    case conn.body_params do
      %Plug.Conn.Unfetched{} ->
        send_invalid_request(conn)

      %{"_json" => batch} when is_list(batch) ->
        handle_batch(conn, batch, opts)

      payload when is_map(payload) and map_size(payload) > 0 ->
        case Server.handle_message(payload, opts) do
          :accepted ->
            send_resp(conn, 202, "")

          {:reply, response, version} ->
            conn
            |> put_resp_header("mcp-protocol-version", version)
            |> json(response)
        end

      _other ->
        send_invalid_request(conn)
    end
  end

  def method_not_allowed(conn, _params) do
    conn
    |> put_resp_header("allow", "POST, DELETE")
    |> put_status(405)
    |> json(%{
      error: "method_not_allowed",
      message: "Use POST /mcp for Streamable HTTP MCP JSON-RPC requests."
    })
  end

  def delete_session(conn, _params) do
    send_resp(conn, 204, "")
  end

  defp handle_batch(conn, [], _opts), do: send_invalid_request(conn)

  defp handle_batch(conn, batch, opts) do
    {replies, version} =
      Enum.reduce(batch, {[], Server.default_protocol_version()}, fn item, {acc, ver} ->
        case Server.handle_message(item, opts) do
          :accepted -> {acc, ver}
          {:reply, reply, v} -> {[reply | acc], v}
        end
      end)

    case Enum.reverse(replies) do
      [] ->
        send_resp(conn, 202, "")

      list ->
        conn
        |> put_resp_header("mcp-protocol-version", version)
        |> json(list)
    end
  end

  defp send_invalid_request(conn) do
    conn
    |> put_status(400)
    |> json(%{
      jsonrpc: "2.0",
      id: nil,
      error: %{code: -32600, message: "Invalid Request: expected JSON-RPC 2.0 payload."}
    })
  end
end
