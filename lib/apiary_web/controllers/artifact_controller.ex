defmodule ApiaryWeb.ArtifactController do
  use ApiaryWeb, :controller

  alias Apiary.{Artifacts, Runs}

  def show(conn, %{"id" => id, "name" => name}) do
    case Runs.get_run_by_public_id(id) do
      nil ->
        conn |> put_status(404) |> text("run not found")

      run ->
        artifacts = Artifacts.ensure!(run)

        case Enum.find(artifacts, &(&1.name == name)) do
          nil ->
            conn |> put_status(404) |> text("artifact not found")

          artifact ->
            {:ok, body} = File.read(artifact.path)

            conn
            |> put_resp_header("content-disposition", ~s(attachment; filename="#{name}"))
            |> put_resp_content_type("text/markdown")
            |> send_resp(200, body)
        end
    end
  end
end
