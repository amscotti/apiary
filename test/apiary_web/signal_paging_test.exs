defmodule ApiaryWeb.SignalPagingTest do
  use ApiaryWeb.ConnCase

  import Phoenix.LiveViewTest
  alias Apiary.{Board, Repo, Runs}
  alias Apiary.Runs.{Message, Run}

  setup %{conn: conn} do
    run = Repo.insert!(%Run{public_id: Runs.short_id(), prompt: "Long board", model: "test"})
    now = DateTime.utc_now()

    rows =
      for seq <- 1..410 do
        {kind, body} =
          case seq do
            1 -> {:status, "Blocked by upstream"}
            2 -> {:search, "Search from the first page"}
            3 -> {:verify, "First verification"}
            n when n < 210 -> {:status, "Capital allocation"}
            _ -> {:answer, "Answer #{seq}"}
          end

        %{
          run_id: run.id,
          seq: seq,
          sender_key: "scout",
          sender_name: "Scout",
          kind: kind,
          body: body,
          inserted_at: now
        }
      end

    for group <- Enum.chunk_every(rows, 100), do: Repo.insert_all(Message, group)
    {:ok, view, _} = live(conn, ~p"/runs/#{run.public_id}")
    %{view: view, run: run}
  end

  test "older pages stay anchored during live arrivals and Latest restores the bounded stream", %{
    view: view,
    run: run
  } do
    assert has_element?(view, "#signal-410")
    assert has_element?(view, "#signal-211")
    refute has_element?(view, "#signal-210")
    click(view, "#signals-older")
    refute has_element?(view, "#signal-211")
    assert has_element?(view, "#signal-210")
    assert has_element?(view, "#signal-11")
    click(view, "#signals-older")
    assert has_element?(view, "#signal-1")
    refute has_element?(view, "#signals-older")
    append(view, run, 411)
    refute has_element?(view, "#signal-411")
    click(view, "#signals-newer")
    assert has_element?(view, "#signal-210")
    refute has_element?(view, "#signal-211")
    click(view, "#signals-latest")
    assert has_element?(view, "#signal-411")
    refute has_element?(view, "#signals-newer")
    click(view, "#signal-212")
    append(view, run, 412)
    assert has_element?(view, "#signal-412")
    refute has_element?(view, "#signal-212")
    assert map_size(assigns_for(view).tape.by_seq) == 200
    assert has_element?(view, "#inspector-msg-time-212")
    click(view, "#inspector-dialog [phx-value-direction='prev']")
    assert has_element?(view, "#inspector-msg-time-211")
  end

  test "sparse filters scan older batches and inspection crosses matching page boundaries", %{
    view: view
  } do
    click(view, "#tab-reviews")
    assert has_element?(view, "#signal-1")
    assert has_element?(view, "#signal-3")
    refute has_element?(view, "#signal-2")
    refute has_element?(view, "#signal-209")
    refute has_element?(view, "#signals-older")
    click(view, "#tab-deliverables")
    click(view, "#signal-211")
    click(view, "#inspector-dialog [phx-value-direction='prev']")
    assert has_element?(view, "#inspector-msg-time-210")
    assert has_element?(view, "#signal-210")
    refute has_element?(view, "#signal-209")
    refute has_element?(view, "#signal-211")
    click(view, "#inspector-dialog [phx-value-direction='next']")
    assert has_element?(view, "#inspector-msg-time-211")
    click(view, "#close-inspector-btn")
    click(view, "#tab-searches")
    click(view, "#signal-2")
    click(view, "#inspector-dialog [phx-click='quote']")
    assert has_element?(view, "#composer-input", "Search from the first page")
  end

  test "direct inspection never injects off-page rows; switching runs clears cursor and filter",
       %{view: view} do
    click(view, "#tab-deliverables")
    for seq <- 1..25, do: render_click(view, "select_message", %{"seq" => seq})
    assert has_element?(view, "#inspector-msg-time-25")
    click(view, "#close-inspector-btn")
    refute has_element?(view, "#signal-25")
    assert map_size(assigns_for(view).messages_by_seq) == 200
    click(view, "#signals-older")
    next = Repo.insert!(%Run{public_id: Runs.short_id(), prompt: "Next", model: "test"})
    render_patch(view, ~p"/runs/#{next.public_id}")
    assert has_element?(view, "#tab-all[aria-selected='true']")
    refute has_element?(view, "#signals-newer")
    refute has_element?(view, "#signal-210")
  end

  defp append(view, run, seq) do
    Repo.insert!(%Message{
      run_id: run.id,
      seq: seq,
      sender_key: "scout",
      kind: :answer,
      body: "New"
    })

    send(view.pid, {:message, Board.get_payload(run.id, seq)})
  end

  defp assigns_for(view), do: :sys.get_state(view.pid).socket.assigns
  defp click(view, selector), do: view |> element(selector) |> render_click()
end
