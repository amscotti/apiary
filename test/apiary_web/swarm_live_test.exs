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

  test "observatory renders constellation, pulse, signal tape, task spans and drops draft tokens",
       %{
         conn: conn
       } do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{public_id: "obs12345", prompt: "Observatory test", model: "test"})
      |> Repo.insert()

    {:ok, _coordinator} =
      Runs.create_agent(run.id, %{
        key: "coordinator",
        name: "Coordinator",
        role: :coordinator,
        model: "test",
        status: :working,
        current_activity: "Tracking progress"
      })

    {:ok, _scout} =
      Runs.create_agent(run.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "test",
        status: :working,
        current_activity: "Searching primary docs"
      })

    {:ok, _task} =
      Runs.create_task(run.id, %{
        key: "t1",
        title: "Verify primary sources",
        status: :running,
        assignee_key: "scout"
      })

    {:ok, _message} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :answer,
        recipients: ["coordinator"],
        body: "Collected primary evidence from benchmark release notes."
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/runs/#{run.public_id}")

    assert has_element?(view, "#observatory-header")
    assert has_element?(view, "#swarm-constellation")
    assert has_element?(view, "#executive-pulse")
    assert has_element?(view, "#task-spans")
    assert has_element?(view, "#signal-tape")
    assert has_element?(view, "#node-scout")
    assert has_element?(view, "#channel-scout-coordinator")
    assert has_element?(view, "#signal-1")

    send(view.pid, {:draft, "scout", "ephemeral_token_should_not_stream"})
    _ = :sys.get_state(view.pid)

    refute render(view) =~ "ephemeral_token_should_not_stream"
  end

  test "inspector modal opens for signals, agents, and channels, and motion toggles", %{
    conn: conn
  } do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{public_id: "obs12346", prompt: "Inspector modal test", model: "test"})
      |> Repo.insert()

    {:ok, _coordinator} =
      Runs.create_agent(run.id, %{
        key: "coordinator",
        name: "Coordinator",
        role: :coordinator,
        model: "test",
        status: :waiting,
        current_activity: "Monitoring swarm"
      })

    {:ok, _scout} =
      Runs.create_agent(run.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "test",
        status: :done,
        current_activity: "Completed source audit"
      })

    {:ok, _message} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :answer,
        recipients: ["coordinator"],
        body: "Detailed full payload inside inspector modal for verification."
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/runs/#{run.public_id}")

    assert has_element?(view, "#swarm-root[data-motion='active']")
    assert has_element?(view, "#inspector-dialog[data-open='false']")

    view |> element("#signal-1") |> render_click()
    assert has_element?(view, "#inspector-dialog[data-open='true']")
    assert has_element?(view, "#inspector-dialog", "Detailed full payload inside inspector modal")

    view |> element("#close-inspector-btn") |> render_click()
    assert has_element?(view, "#inspector-dialog[data-open='false']")

    view |> element("#node-scout") |> render_click()
    assert has_element?(view, "#inspector-dialog[data-open='true']")
    assert has_element?(view, "#inspector-dialog", "Completed source audit")

    view |> element("#channel-scout-coordinator") |> render_click()
    assert has_element?(view, "#inspector-dialog[data-open='true']")
    assert has_element?(view, "#inspector-dialog", "Channel: @scout")

    view |> element("#toggle-motion-btn") |> render_click()
    assert has_element?(view, "#swarm-root[data-motion='paused']")
  end
end
