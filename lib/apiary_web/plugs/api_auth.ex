defmodule ApiaryWeb.Plugs.ApiAuth do
  @moduledoc """
  Optional bearer-token authentication for `/api/*` and `/mcp`.

  When `APIARY_API_TOKEN` is unset or empty, requests pass through without
  authentication (localhost dev mode). When configured, requests must send
  `Authorization: Bearer <token>`.
  """

  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case configured_token() do
      nil ->
        conn

      expected ->
        with [header | _] <- get_req_header(conn, "authorization"),
             {:ok, provided} <- extract_bearer(header),
             true <- Plug.Crypto.secure_compare(provided, expected) do
          conn
        else
          _ ->
            conn
            |> put_resp_header("www-authenticate", "Bearer")
            |> put_resp_content_type("application/json")
            |> send_resp(
              401,
              Jason.encode!(%{
                error: "unauthorized",
                message: "Missing or invalid bearer token."
              })
            )
            |> halt()
        end
    end
  end

  defp configured_token do
    case Application.get_env(:apiary, :api_token) do
      token when is_binary(token) ->
        trimmed = String.trim(token)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  defp extract_bearer(header) when is_binary(header) do
    case Regex.run(~r/\ABearer\s+(.+)\z/i, String.trim(header)) do
      [_, token] ->
        trimmed = String.trim(token)
        if trimmed == "", do: :error, else: {:ok, trimmed}

      _ ->
        :error
    end
  end
end
