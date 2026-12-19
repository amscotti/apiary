defmodule ApiaryWeb.API.RunController do
  use ApiaryWeb, :controller

  alias ApiaryWeb.API.SwarmAPI

  def index(conn, params) do
    opts = [
      limit: params["limit"],
      base_url: SwarmAPI.base_url_from_conn(conn)
    ]

    {:ok, runs} = SwarmAPI.list_runs(opts)
    json(conn, %{runs: runs})
  end

  def create(conn, params) do
    opts = [base_url: SwarmAPI.base_url_from_conn(conn)]

    case SwarmAPI.start_run(params, opts) do
      {:ok, run_summary} ->
        conn
        |> put_status(202)
        |> put_resp_header("location", "/api/runs/#{run_summary.run_id}")
        |> json(run_summary)

      {:error, reason} ->
        render_error(conn, 422, reason)
    end
  end

  def show(conn, %{"id" => id}) do
    case SwarmAPI.get_run_status(id, base_url: SwarmAPI.base_url_from_conn(conn)) do
      {:ok, payload} ->
        json(conn, payload)

      {:error, :not_found} ->
        render_error(conn, 404, :not_found)
    end
  end

  def messages(conn, %{"id" => id} = params) do
    opts = [
      since_seq: params["since_seq"],
      limit: params["limit"],
      kinds: params["kinds"]
    ]

    case SwarmAPI.get_messages(id, opts) do
      {:ok, payload} ->
        json(conn, payload)

      {:error, :invalid_kinds} ->
        render_error(conn, 422, :invalid_kinds)

      {:error, :not_found} ->
        render_error(conn, 404, :not_found)
    end
  end

  def create_message(conn, %{"id" => id} = params) do
    body = params["body"] || params["message"]

    case SwarmAPI.send_message(id, body) do
      {:ok, payload} ->
        conn
        |> put_status(201)
        |> json(payload)

      {:error, :not_found} ->
        render_error(conn, 404, :not_found)

      {:error, reason} when reason in [:run_closed, :no_board] ->
        render_error(conn, 409, reason)

      {:error, {:not_resumable, _} = reason} ->
        render_error(conn, 409, reason)

      {:error, reason} ->
        render_error(conn, 422, reason)
    end
  end

  def report(conn, %{"id" => id} = params) do
    case SwarmAPI.get_report(id) do
      {:ok, report_payload} ->
        if wants_markdown?(conn, params) do
          conn
          |> put_resp_content_type("text/markdown")
          |> send_resp(200, report_payload.content)
        else
          json(conn, report_payload)
        end

      {:error, :not_found} ->
        render_error(conn, 404, :not_found)

      {:error, :report_not_ready, run} ->
        conn
        |> put_status(409)
        |> json(%{
          error: "report_not_ready",
          message: "Report is not ready yet.",
          run_id: run.public_id,
          status: Atom.to_string(run.status)
        })
    end
  end

  def stop(conn, %{"id" => id}) do
    case SwarmAPI.stop_run(id, base_url: SwarmAPI.base_url_from_conn(conn)) do
      {:ok, summary} ->
        json(conn, summary)

      {:error, :not_found} ->
        render_error(conn, 404, :not_found)
    end
  end

  defp wants_markdown?(conn, params) do
    cond do
      params["format"] == "markdown" ->
        true

      params["format"] == "json" ->
        false

      true ->
        accept = conn |> get_req_header("accept") |> Enum.join(",") |> String.downcase()

        String.contains?(accept, "text/markdown") and
          not String.contains?(accept, "application/json")
    end
  end

  defp render_error(conn, status, reason) do
    {code, message} = SwarmAPI.format_error(reason)

    conn
    |> put_status(status)
    |> json(%{error: code, message: message})
  end
end
