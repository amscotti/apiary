defmodule ApiaryWeb.ArtifactController do
  use ApiaryWeb, :controller

  alias Apiary.{Artifacts, Runs}

  def show(conn, %{"id" => id, "name" => name}) do
    safe_name = Path.basename(name)

    if safe_name != name or name in ["", ".", ".."] do
      conn |> put_status(400) |> text("invalid artifact name")
    else
      case Runs.get_run_by_public_id(id) do
        nil ->
          conn |> put_status(404) |> text("run not found")

        run ->
          case resolve_artifact(run, safe_name) do
            {:ok, body} ->
              conn
              |> put_resp_header("content-disposition", ~s(attachment; filename="#{safe_name}"))
              |> put_resp_content_type("text/markdown")
              |> send_resp(200, body)

            :not_found ->
              conn |> put_status(404) |> text("artifact not found")
          end
      end
    end
  end

  defp resolve_artifact(run, safe_name) do
    case Artifacts.read(run, safe_name) do
      {:ok, body} ->
        {:ok, body}

      {:error, :not_found}
      when safe_name == "report.md" and run.status in [:complete, :failed, :capped, :stopped] ->
        case Artifacts.draft_report(run) do
          nil -> :not_found
          body -> {:ok, body}
        end

      _ ->
        :not_found
    end
  end
end
