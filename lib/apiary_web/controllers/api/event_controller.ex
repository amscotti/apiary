defmodule ApiaryWeb.API.EventController do
  use ApiaryWeb, :controller

  alias Apiary.{Board, Runs}
  alias ApiaryWeb.API.SwarmAPI

  @terminal_statuses [:complete, :failed, :capped, :stopped]

  def stream(conn, %{"id" => id} = params) do
    case Runs.get_run_by_public_id(id) do
      nil ->
        {code, message} = SwarmAPI.format_error(:not_found)

        conn
        |> put_status(404)
        |> json(%{error: code, message: message})

      initial_run ->
        topic = Board.topic(initial_run.public_id)
        Phoenix.PubSub.subscribe(Apiary.PubSub, topic)

        try do
          do_stream(conn, initial_run, params)
        after
          Phoenix.PubSub.unsubscribe(Apiary.PubSub, topic)
        end
    end
  end

  defp do_stream(conn, initial_run, params) do
    base_url = SwarmAPI.base_url_from_conn(conn)
    follow? = params["follow"] in ["true", "1"]
    since_seq = parse_since_seq(conn, params)

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")
      |> put_resp_header("x-accel-buffering", "no")
      |> send_chunked(200)

    {:ok, snapshot} = SwarmAPI.get_run_status(initial_run.public_id, base_url: base_url)
    fresh_run = Runs.get_run_by_public_id(initial_run.public_id) || initial_run

    with {:ok, conn} <- push_event(conn, "snapshot", snapshot),
         {:ok, conn, last_seq} <-
           maybe_replay_messages(conn, fresh_run.id, since_seq, snapshot.latest_seq || 0) do
      if fresh_run.status in @terminal_statuses and not follow? do
        case push_done(conn, fresh_run.public_id, fresh_run.status) do
          {:ok, conn} -> conn
          {:error, _} -> conn
        end
      else
        sse_loop(conn, %{
          run_id: fresh_run.id,
          public_id: fresh_run.public_id,
          follow?: follow?,
          last_seq: last_seq,
          heartbeat_ms: Application.get_env(:apiary, :sse_heartbeat_ms, 15_000)
        })
      end
    else
      {:error, _} -> conn
    end
  end

  @max_replay_messages 5_000

  defp maybe_replay_messages(conn, _run_id, nil, default_last_seq),
    do: {:ok, conn, default_last_seq}

  defp maybe_replay_messages(conn, run_id, since_seq, _default_last_seq) do
    do_replay_messages(conn, run_id, since_seq, 0)
  end

  defp do_replay_messages(conn, _run_id, cursor, total_sent)
       when total_sent >= @max_replay_messages do
    case push_event(conn, "replay_truncated", %{last_seq: cursor, cap: @max_replay_messages}) do
      {:ok, next_conn} -> {:ok, next_conn, cursor}
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_replay_messages(conn, run_id, cursor, total_sent) do
    page_limit = min(200, @max_replay_messages - total_sent)
    {messages, next_cursor} = Board.fetch_since(run_id, cursor, limit: page_limit)

    res =
      Enum.reduce_while(messages, {:ok, conn, cursor}, fn msg, {:ok, c, _seq} ->
        serialized = SwarmAPI.serialize_message(msg)

        case push_event(c, "message", serialized, msg.seq) do
          {:ok, next_c} -> {:cont, {:ok, next_c, msg.seq}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case res do
      {:error, reason} ->
        {:error, reason}

      {:ok, next_conn, last_seq} ->
        new_total = total_sent + length(messages)

        if length(messages) < page_limit do
          {:ok, next_conn, max(last_seq, next_cursor)}
        else
          do_replay_messages(next_conn, run_id, max(last_seq, next_cursor), new_total)
        end
    end
  end

  defp sse_loop(conn, state) do
    receive do
      {:message, payload} ->
        if is_integer(payload.seq) and payload.seq <= state.last_seq do
          sse_loop(conn, state)
        else
          serialized = SwarmAPI.serialize_message(payload)

          case push_event(conn, "message", serialized, payload.seq) do
            {:ok, next_conn} ->
              sse_loop(next_conn, %{state | last_seq: payload.seq || state.last_seq})

            {:error, _} ->
              conn
          end
        end

      {:run_status, status_payload} ->
        status = Map.get(status_payload, :status)

        event_payload = %{
          run_id: state.public_id,
          status: if(is_atom(status), do: Atom.to_string(status), else: status),
          stage: status_payload[:stage] && to_string(status_payload[:stage]),
          error: status_payload[:error]
        }

        case push_event(conn, "run_status", event_payload) do
          {:ok, next_conn} ->
            if status in @terminal_statuses and not state.follow? do
              case push_done(next_conn, state.public_id, status) do
                {:ok, done_conn} -> done_conn
                {:error, _} -> next_conn
              end
            else
              sse_loop(next_conn, state)
            end

          {:error, _} ->
            conn
        end

      :tasks_changed ->
        tasks = Runs.list_tasks(state.run_id) |> Enum.map(&SwarmAPI.serialize_task/1)

        case push_event(conn, "tasks_changed", %{run_id: state.public_id, tasks: tasks}) do
          {:ok, next_conn} -> sse_loop(next_conn, state)
          {:error, _} -> conn
        end

      :agents_changed ->
        agents =
          Runs.list_agents(state.run_id)
          |> Enum.reject(&(&1.role == :human))
          |> Enum.map(&SwarmAPI.serialize_agent/1)

        case push_event(conn, "agents_changed", %{run_id: state.public_id, agents: agents}) do
          {:ok, next_conn} -> sse_loop(next_conn, state)
          {:error, _} -> conn
        end

      {:agent_status, key, snap} ->
        snap_status = Map.get(snap, :status)

        payload = %{
          run_id: state.public_id,
          agent: key,
          status: if(is_atom(snap_status), do: Atom.to_string(snap_status), else: snap_status),
          activity: Map.get(snap, :activity),
          turns_used: Map.get(snap, :turns_used),
          searches_used: Map.get(snap, :searches_used)
        }

        case push_event(conn, "agent_status", payload) do
          {:ok, next_conn} -> sse_loop(next_conn, state)
          {:error, _} -> conn
        end

      {:draft, _key, _preview} ->
        sse_loop(conn, state)

      _other ->
        sse_loop(conn, state)
    after
      state.heartbeat_ms ->
        case Plug.Conn.chunk(conn, ": keepalive\n\n") do
          {:ok, next_conn} -> sse_loop(next_conn, state)
          {:error, _} -> conn
        end
    end
  end

  defp push_done(conn, public_id, status) do
    push_event(conn, "done", %{
      run_id: public_id,
      status: if(is_atom(status), do: Atom.to_string(status), else: status)
    })
  end

  defp push_event(conn, event_name, payload, id \\ nil) do
    id_line = if id != nil, do: "id: #{id}\n", else: ""
    frame = "#{id_line}event: #{event_name}\ndata: #{Jason.encode!(payload)}\n\n"
    Plug.Conn.chunk(conn, frame)
  end

  defp parse_since_seq(conn, params) do
    raw =
      case params["since_seq"] do
        val when is_binary(val) and val != "" -> val
        _ -> conn |> get_req_header("last-event-id") |> List.first()
      end

    case raw && Integer.parse(String.trim(raw)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end
end
