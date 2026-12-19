defmodule ApiaryWeb.RunHistoryTest do
  use ApiaryWeb.ConnCase

  import Phoenix.LiveViewTest
  alias Apiary.{Artifacts, Repo, Runs}
  alias Apiary.Runs.{Message, Run}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    original = Application.fetch_env!(:apiary, :artifacts_root)
    Application.put_env(:apiary, :artifacts_root, tmp_dir)
    on_exit(fn -> Application.put_env(:apiary, :artifacts_root, original) end)
  end

  test "history pages, searches beyond page one and clamps after deleting the last result", %{
    conn: conn
  } do
    target = run("work0001", title: "Orchid", prompt: "Old 25%_forecast")
    for n <- 2..21, do: run("work#{n}")

    {:ok, view, _} = live(conn, ~p"/")
    refute has_element?(view, "#delete-run-work0001")
    click(view, "#history-next")
    assert has_element?(view, "#run-history a[href='/runs/work0001']")
    click(view, "#history-prev")

    for term <- ["OrCHID", "25%_", "WORK0001"] do
      view |> form("#history-search", query: term) |> render_change()
      assert has_element?(view, "#delete-run-work0001")
      refute has_element?(view, "#history-next")
      refute has_element?(view, "#delete-run-work21")
    end

    view |> form("#history-search", query: "missing") |> render_change()
    assert has_element?(view, "#history-empty")
    view |> form("#history-search", query: "work") |> render_change()
    click(view, "#history-next")
    click(view, "#delete-run-work0001")
    click(view, "#confirm-delete")
    refute Runs.get_run_by_public_id(target.public_id)
    assert has_element?(view, "#delete-run-work21")
    refute has_element?(view, "#history-next")
  end

  test "only the confirmed run and its children, artifacts and revisions are deleted", %{
    conn: conn
  } do
    target = run("target01")
    other = run("sibling1", status: :stopped)

    {:ok, _} =
      Runs.create_agent(target.id, %{key: "scout", name: "Scout", role: :worker, model: "test"})

    {:ok, _} = Runs.create_task(target.id, %{key: "one", title: "One"})
    Repo.insert!(%Message{run_id: target.id, seq: 1, sender_key: "scout", body: "Record"})
    Artifacts.write_report(target, "target report")
    Artifacts.write_report(other, "other report")
    path = Artifacts.dir(target.public_id)
    File.write!(Path.join(path, "report-v1.md"), "previous report")

    {:ok, view, _} = live(conn, ~p"/")
    render_click(view, "confirm_delete", %{"id" => target.public_id})
    assert Runs.get_run_by_public_id(target.public_id)
    click(view, "#delete-run-target01")
    click(view, "#cancel-delete")
    refute has_element?(view, "#confirm-delete")
    assert Runs.get_run_by_public_id(target.public_id)
    click(view, "#delete-run-target01")
    render_click(view, "confirm_delete", %{"id" => other.public_id})
    assert Runs.get_run_by_public_id(other.public_id)
    assert File.dir?(path)
    click(view, "#confirm-delete")

    refute has_element?(view, "#delete-run-target01")
    refute Runs.get_run_by_public_id(target.public_id)
    assert Runs.list_messages(target.id) == []
    assert Runs.list_agents(target.id) == []
    assert Runs.list_tasks(target.id) == []
    refute File.exists?(path)
    assert {:ok, "other report"} = Artifacts.read(other, "report.md")
  end

  test "active runs, unsafe paths, stale confirmations and resumed boards cannot be deleted", %{
    conn: conn
  } do
    for status <- [:running, :planning] do
      assert {:error, :active} = Runs.delete_run(run(to_string(status), status: status))
    end

    assert {:error, :active} = Runs.delete_run(run("nested/other"))
    target = run("stale001", status: :capped)
    complete = run("resume01")
    Artifacts.write_report(complete, "keep")
    {:ok, view, _} = live(conn, ~p"/")
    refute has_element?(view, "#delete-run-running")
    refute has_element?(view, "#delete-run-planning")

    click(view, "#delete-run-stale001")
    {:ok, _} = Runs.set_status(target, :running)
    click(view, "#confirm-delete")
    assert Runs.get_run_by_public_id(target.public_id).status == :running

    click(view, "#delete-run-resume01")

    start_supervised!(
      {Apiary.Board.Server, run: complete, name: Apiary.Swarm.Names.board(complete.public_id)}
    )

    click(view, "#confirm-delete")
    assert Runs.get_run_by_public_id(complete.public_id)
    assert {:ok, "keep"} = Artifacts.read(complete, "report.md")
    refute has_element?(view, "#delete-run-resume01")
  end

  test "an unexpected artifact path rolls back the database deletion" do
    run = run("unexpected", status: :failed)
    path = Artifacts.dir(run.public_id)
    File.write!(path, "not a run directory")

    assert {:error, :artifacts} = Runs.delete_run(run)
    assert Runs.get_run_by_public_id(run.public_id)
    assert File.read!(path) == "not a run directory"
  end

  defp run(id, opts \\ []) do
    attrs =
      Map.merge(%{public_id: id, prompt: "Job", model: "test", status: :complete}, Map.new(opts))

    %Run{} |> Run.changeset(attrs) |> Repo.insert!()
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()
end
