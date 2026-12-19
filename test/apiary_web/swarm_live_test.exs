defmodule ApiaryWeb.SwarmLiveTest do
  use ApiaryWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Apiary.Runs
  alias Apiary.Repo
  alias Apiary.Runs.{Message, Run}

  test "landing renders the composer with clean title", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ "Give the swarm a job."
    assert html =~ "Describe the job."
    assert page_title_text(html) == "Apiary"
  end

  test "starting a demo run patches to the run view", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#toggle-demo-btn") |> render_click()

    assert has_element?(view, "#demo-scenario", Apiary.LLM.Scripted.example_prompt())

    view
    |> form("#start-run-form")
    |> render_submit()

    path = assert_patch(view)
    public_id = Path.basename(path)
    on_exit(fn -> Runs.stop_run(public_id) end)
    Phoenix.PubSub.subscribe(Apiary.PubSub, Apiary.Board.topic(public_id))
    run = Runs.get_run_by_public_id!(public_id)
    assert run.prompt == Apiary.LLM.Scripted.example_prompt()
    if run.status != :complete, do: assert_receive({:run_status, %{status: :complete}}, 5_000)
    assert has_element?(view, "#run-demo-label", "Scripted demo")
    assert has_element?(view, "#token-usage", "Est.")
    assert has_element?(view, "#report-ready-banner", "Scripted report v1")
    view |> element("#banner-read-report-btn") |> render_click()
    assert has_element?(view, "#report-label", "Scripted report v1")
    view |> element("#close-inspector-btn") |> render_click()
    view |> element("#demo-followup-btn") |> render_click()
    assert_receive {:run_status, %{status: :running}}, 5_000
    assert_receive {:message, %{kind: :summary, meta: %{"report_revision" => 2}}}, 5_000
    assert_receive {:run_status, %{status: :complete}}, 5_000
    view |> element("#header-report-btn") |> render_click()
    assert has_element?(view, "#report-label", "Scripted report v2")
    assert has_element?(view, "#report-archives a[download]", "report-v1.md")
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

  test "switching runs unsubscribes from previous run topic and terminal runs stop ticking", %{
    conn: conn
  } do
    {:ok, run1} =
      %Run{}
      |> Run.changeset(%{
        public_id: "navrun01",
        prompt: "First run",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    {:ok, run2} =
      %Run{}
      |> Run.changeset(%{
        public_id: "navrun02",
        prompt: "Second run",
        model: "test",
        status: :complete
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/runs/#{run1.public_id}")

    %{socket: %{assigns: assigns1}} = :sys.get_state(view.pid)
    assert assigns1.subscribed_topic == Apiary.Board.topic(run1.public_id)
    assert is_reference(assigns1.tick_ref)

    send(view.pid, {:run_status, %{status: :complete}})
    _ = :sys.get_state(view.pid)

    %{socket: %{assigns: completed_assigns}} = :sys.get_state(view.pid)
    assert completed_assigns.tick_ref == nil

    render_patch(view, ~p"/runs/#{run2.public_id}")

    %{socket: %{assigns: assigns2}} = :sys.get_state(view.pid)
    assert assigns2.subscribed_topic == Apiary.Board.topic(run2.public_id)
    assert assigns2.tick_ref == nil

    # Broadcasting on run1 after patching away should not insert into run2's view.
    Phoenix.PubSub.broadcast(
      Apiary.PubSub,
      Apiary.Board.topic(run1.public_id),
      {:message,
       %{
         id: 999,
         seq: 99,
         sender_key: "scout",
         sender_name: "Scout",
         sender_role: :worker,
         kind: :answer,
         task_key: nil,
         in_reply_to: nil,
         recipients: [],
         body: "stale run1 leak",
         taint: :trusted,
         tokens_in: 0,
         tokens_out: 0,
         meta: %{},
         inserted_at: DateTime.utc_now()
       }}
    )

    _ = :sys.get_state(view.pid)
    refute render(view) =~ "stale run1 leak"
  end

  test "stopping a run shows explanation instead of crashing when submitting guidance", %{
    conn: conn
  } do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "stopui01",
        prompt: "Stop test",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    Process.flag(:trap_exit, true)
    {:ok, view, _html} = live(conn, ~p"/runs/#{run.public_id}")

    view |> element("#stop-run-btn") |> render_click()
    assert has_element?(view, "#composer-input[disabled]")
    assert has_element?(view, "#guidance-closed-note")

    render_submit(view, "send", %{"body" => "still there?"})

    assert Process.alive?(view.pid)
    assert has_element?(view, "#guidance-error")
    assert render(view) =~ "Start a new run"
  end

  test "over-long guidance preserves draft and renders error banner", %{conn: conn} do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "longmsg1",
        prompt: "Long message test",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    # Start a live Board.Server so Board.append evaluates Envelope.build body length limit
    start_supervised!(
      {Apiary.Board.Server, run: run, name: Apiary.Swarm.Names.board(run.public_id)}
    )

    {:ok, _human} =
      Runs.create_agent(run.id, %{key: "you", name: "You", role: :human, model: "test"})
      |> then(fn {:ok, agent} ->
        Apiary.Board.register_agent(run.public_id, agent)
        {:ok, agent}
      end)

    {:ok, view, _html} = live(conn, ~p"/runs/#{run.public_id}")

    too_long = String.duplicate("x", 64_001)
    view |> form("#steer-swarm-form", %{body: too_long}) |> render_submit()

    assert has_element?(view, "#guidance-error")
    %{socket: %{assigns: assigns}} = :sys.get_state(view.pid)
    assert assigns.draft_text == too_long
  end

  test "RESEARCH chip is not truncated, reviews filter uses word boundaries, and empty failed run has no Report button",
       %{conn: conn} do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "uicheck1",
        prompt: "UI checks",
        model: "test",
        status: :failed
      })
      |> Repo.insert()

    {:ok, _scout} =
      Runs.create_agent(run.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "test",
        meta: %{"role_chip" => "RESEARCH"}
      })

    {:ok, _msg} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :status,
        body: "Reviewing capital allocation metrics today."
      })
      |> Repo.insert()

    {:ok, view, html} = live(conn, ~p"/runs/#{run.public_id}")

    assert html =~ "RESEARCH"
    refute html =~ ">RESEARC<"
    refute has_element?(view, "#header-report-btn")
    refute has_element?(view, "#open-report-btn")

    view |> element("#tab-reviews") |> render_click()
    refute render(view) =~ "Reviewing capital allocation"
  end

  test "over-long prompt shows human-readable validation error", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> form("#start-run-form", %{prompt: String.duplicate("a", 20_001)})
    |> render_submit()

    html = render(view)
    assert html =~ "20000"
    refute html =~ "%{count}"
  end

  test "completed run with reaped board keeps composer active and resumes on submit", %{
    conn: conn
  } do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "compui01",
        prompt: "Completed run follow-up",
        model: "test",
        mode: :demo,
        status: :complete,
        meta: %{"goal" => "Test resume from UI", "done_looks_like" => "Updated summary"}
      })
      |> Repo.insert()

    {:ok, _} =
      Runs.create_agent(run.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "test",
        status: :done,
        current_activity: "Run complete"
      })

    {:ok, _} =
      Runs.create_task(run.id, %{
        key: "research",
        title: "Gather evidence",
        status: :done,
        assignee_key: "scout"
      })

    {:ok, _} =
      Runs.create_agent(run.id, %{
        key: "verifier",
        name: "Vera",
        role: :verifier,
        model: "test",
        status: :done
      })

    {:ok, _} =
      Runs.create_task(run.id, %{
        key: "verify",
        title: "Review evidence",
        status: :done,
        assignee_key: "verifier",
        depends_on: ["research"]
      })

    on_exit(fn -> Runs.stop_run(run.public_id) end)

    refute Apiary.Board.alive?(run.public_id)
    Phoenix.PubSub.subscribe(Apiary.PubSub, Apiary.Board.topic(run.public_id))

    {:ok, view, _html} = live(conn, ~p"/runs/#{run.public_id}")

    assert has_element?(view, "#composer-input:not([disabled])")
    refute has_element?(view, "#guidance-closed-note")

    view
    |> form("#steer-swarm-form", %{body: "Focus on newer options"})
    |> render_submit()

    assert_push_event(view, "clear_composer", %{})
    assert Apiary.Board.alive?(run.public_id)
    assert_receive {:run_status, %{status: :complete}}, 5_000
    assert Enum.any?(Runs.list_messages(run.id), &(&1.body =~ "Focus on newer options"))
  end

  test "signal highlight toggles, title updates, and aria-pressed booleans",
       %{conn: conn} do
    {:ok, landing_view, landing_html} = live(conn, ~p"/")
    refute landing_html =~ "data-suffix"
    assert has_element?(landing_view, "#toggle-demo-btn[aria-pressed='false']")
    landing_view |> element("#toggle-demo-btn") |> render_click()
    assert has_element?(landing_view, "#toggle-demo-btn[aria-pressed='true']")

    {:ok, run} =
      %Run{}
      |> Run.changeset(%{
        public_id: "uipolish1",
        prompt: "UI polish test",
        model: "test",
        status: :running
      })
      |> Repo.insert()

    {:ok, _} =
      Runs.create_agent(run.id, %{
        key: "scout",
        name: "Scout",
        role: :worker,
        model: "test",
        status: :working
      })

    {:ok, _} =
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: 1,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :answer,
        body: "Highlight test signal body."
      })
      |> Repo.insert()

    {:ok, view, _html} = live(conn, ~p"/runs/#{run.public_id}")

    refute has_element?(view, "#signal-1.bg-accent-soft\\/40")
    view |> element("#signal-1") |> render_click()
    assert has_element?(view, "#signal-1.bg-accent-soft\\/40")

    view |> element("#close-inspector-btn") |> render_click()
    refute has_element?(view, "#signal-1.bg-accent-soft\\/40")

    send(view.pid, {:run_status, %{status: :running, title: "Updated Swarm Name"}})
    _ = :sys.get_state(view.pid)
    assert page_title(view) == "Updated Swarm Name · Apiary"
  end

  test "a missing provider is explicit and demo mode needs no credentials", %{conn: conn} do
    previous = Application.fetch_env!(:apiary, :llm)
    on_exit(fn -> Application.put_env(:apiary, :llm, previous) end)
    Application.put_env(:apiary, :llm, provider: :deepseek, api_key: "")
    {:ok, view, _} = live(conn, ~p"/")
    assert has_element?(view, "#provider-needed")
    view |> element("#toggle-demo-btn") |> render_click()
    refute has_element?(view, "#provider-needed")
    assert has_element?(view, "#demo-scenario")
  end

  test "one pending review does not hide active research or count exceptions as verified", %{
    conn: conn
  } do
    run =
      Repo.insert!(
        Run.changeset(%Run{}, %{
          public_id: "stages01",
          prompt: "Review",
          model: "test",
          status: :running
        })
      )

    for {key, status, meta} <- [
          {"early", :awaiting_verify, %{}},
          {"late", :running, %{}},
          {"partial", :done, %{"verified_with_caveats" => true}},
          {"rejected", :done, %{"verification" => "unverified"}}
        ] do
      {:ok, _} =
        Runs.create_task(run.id, %{
          key: key,
          title: key,
          status: status,
          assignee_key: key,
          result_seq: 1,
          meta: meta
        })
    end

    Repo.insert!(
      Message.changeset(%Message{}, %{
        run_id: run.id,
        seq: 1,
        sender_key: "orchestra",
        sender_name: "Orion",
        kind: :summary,
        body: "First version"
      })
    )

    {:ok, view, _} = live(conn, ~p"/runs/#{run.public_id}")
    assert has_element?(view, "#observatory-header[data-stage=research]")
    assert has_element?(view, "#task-spans", "0/4 verified")
    assert has_element?(view, "#task-span-partial", "Accepted with caveats")
    assert has_element?(view, "#task-span-rejected", "Unverified")
    refute has_element?(view, "#report-ready-banner")
    assert has_element?(view, "#header-report-btn", "Previous report")
    view |> element("#header-report-btn") |> render_click()
    assert has_element?(view, "#report-label", "Previous report v1")
  end

  defp page_title_text(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.filter("title")
    |> LazyHTML.text()
    |> String.trim()
  end
end
