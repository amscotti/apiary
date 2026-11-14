defmodule ApiaryWeb.SwarmLiveTest do
  use ApiaryWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Apiary.Runs
  alias Apiary.Repo
  alias Apiary.Runs.{Message, Run}

  test "landing renders the composer", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ "Give the swarm a job."
    assert html =~ "Describe the job."
  end

  test "starting a demo run patches to the run view", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> form("form[phx-submit='start']", %{prompt: "Test the swarm", demo: "false"})
    |> render_submit()

    assert_patch(view)
  end

  test "run view renders existing board posts", %{conn: conn} do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{public_id: "web12345", prompt: "Render this", model: "test"})
      |> Repo.insert()

    {:ok, _agent} =
      Runs.create_agent(run.id, %{key: "scout", name: "Scout", role: :worker, model: "test"})

    {:ok, _message} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :answer,
        body: "hello board"
      })
      |> Repo.insert()

    {:ok, _view, html} = live(conn, ~p"/runs/#{run.public_id}")
    assert html =~ "Scout"
    assert html =~ "hello board"
  end

  test "agent rows expose their status without relying on color", %{conn: conn} do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{public_id: "web12346", prompt: "Render this", model: "test"})
      |> Repo.insert()

    {:ok, _} =
      Runs.create_agent(run.id, %{
        key: "maker",
        name: "Maker",
        role: :worker,
        model: "test",
        status: :waiting,
        current_activity: "Waiting on the board"
      })

    {:ok, _view, html} = live(conn, ~p"/runs/#{run.public_id}")
    assert html =~ "Waiting"
  end
end
