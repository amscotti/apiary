defmodule ApiaryWeb.API.SwarmAPI do
  @moduledoc """
  Shared service and JSON serialization layer used by both the REST API
  (`/api/*`) and the Streamable HTTP MCP endpoint (`/mcp`).
  """

  alias Apiary.{Artifacts, Board, Runs}
  alias Apiary.Board.Mentions

  @kind_map %{
    "task" => :task,
    "question" => :question,
    "answer" => :answer,
    "proposal" => :proposal,
    "critique" => :critique,
    "artifact_ref" => :artifact_ref,
    "vote" => :vote,
    "status" => :status,
    "escalation" => :escalation,
    "approval" => :approval,
    "verify" => :verify,
    "summary" => :summary,
    "search" => :search,
    "system" => :system
  }

  @spec base_url_from_conn(Plug.Conn.t()) :: String.t()
  def base_url_from_conn(%Plug.Conn{} = conn) do
    Application.get_env(:apiary, :public_url) ||
      URI.to_string(%URI{scheme: Atom.to_string(conn.scheme), host: conn.host, port: conn.port})
  end

  @spec start_run(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def start_run(params, opts \\ []) when is_map(params) do
    prompt = string_field(params["prompt"])
    raw_mode = params["mode"]
    model = blank_to_nil(params["model"])

    with :ok <- if(prompt == "", do: {:error, :empty_prompt}, else: :ok),
         {:ok, mode} <- parse_mode(raw_mode),
         {:ok, run} <- Runs.start_run(prompt, mode: mode, model: model) do
      {:ok, serialize_run_summary(run, base_url(opts))}
    end
  end

  @spec list_runs(keyword()) :: {:ok, [map()]}
  def list_runs(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> parse_int(20) |> max(1) |> min(100)
    base = base_url(opts)
    runs = Runs.list_runs(limit) |> Enum.map(&serialize_run_summary(&1, base))
    {:ok, runs}
  end

  @spec get_run_status(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  def get_run_status(public_id, opts \\ []) when is_binary(public_id) do
    case Runs.get_run_by_public_id(public_id) do
      nil ->
        {:error, :not_found}

      run ->
        tasks = Runs.list_tasks(run.id) |> Enum.map(&serialize_task/1)

        agents =
          Runs.list_agents(run.id)
          |> Enum.reject(&(&1.role == :human))
          |> Enum.map(&serialize_agent/1)

        artifacts =
          Artifacts.list(run)
          |> Enum.map(&%{name: &1.name, size: &1.size})

        recent_messages =
          run.id
          |> Runs.list_messages(5)
          |> Enum.map(&serialize_message/1)

        meta = run.meta || %{}

        payload =
          run
          |> serialize_run_summary(base_url(opts))
          |> Map.merge(%{
            goal: Map.get(meta, "goal"),
            done_looks_like: Map.get(meta, "done_looks_like"),
            followup_request: Map.get(meta, "followup_request"),
            stage: Map.get(meta, "stage"),
            board_alive: Board.alive?(run.public_id),
            report_ready: match?({:ok, _}, resolve_report(run)),
            report_revision: Artifacts.revision(run),
            report_source: meta["report_source"],
            report_retained: meta["report_retained"] == true,
            usage_estimated:
              run.mode == :demo or meta["usage_estimated"] == true or
                Enum.any?(agents, & &1.usage_estimated),
            latest_seq: Board.latest_seq(run.id),
            tasks: tasks,
            agents: agents,
            artifacts: artifacts,
            recent_messages: recent_messages
          })

        {:ok, payload}
    end
  end

  @spec get_messages(String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | :invalid_kinds}
  def get_messages(public_id, opts \\ []) when is_binary(public_id) do
    with {:ok, kinds} <- parse_kinds(Keyword.get(opts, :kinds)),
         %{} = run <- Runs.get_run_by_public_id(public_id) || {:error, :not_found} do
      since_seq = opts |> Keyword.get(:since_seq, 0) |> parse_int(0) |> max(0)
      limit = opts |> Keyword.get(:limit, 50) |> parse_int(50) |> max(1) |> min(200)

      {messages, next_cursor} =
        Board.fetch_since(run.id, since_seq, limit: limit, kinds: kinds)

      {:ok,
       %{
         run_id: run.public_id,
         since_seq: since_seq,
         next_cursor: next_cursor,
         messages: Enum.map(messages, &serialize_message/1)
       }}
    end
  end

  @spec get_report(String.t()) ::
          {:ok, map()} | {:error, :not_found} | {:error, :report_not_ready, map()}
  def get_report(public_id) when is_binary(public_id) do
    case Runs.get_run_by_public_id(public_id) do
      nil ->
        {:error, :not_found}

      run ->
        case resolve_report(run) do
          {:ok, body} ->
            {:ok,
             %{
               run_id: run.public_id,
               title: run.title,
               status: Atom.to_string(run.status),
               ready: true,
               revision: Artifacts.revision(run),
               source: (run.meta || %{})["report_source"],
               format: "markdown",
               content: body
             }}

          :not_ready ->
            {:error, :report_not_ready, run}
        end
    end
  end

  @spec send_message(String.t(), term()) :: {:ok, map()} | {:error, term()}
  def send_message(public_id, body) when is_binary(public_id) do
    trimmed = string_field(body)

    with :ok <- if(trimmed == "", do: {:error, :empty_body}, else: :ok),
         %{} = run <- Runs.get_run_by_public_id(public_id) || {:error, :not_found},
         :ok <- ensure_resumable(run) do
      was_alive? = Board.alive?(run.public_id)

      with {:ok, _resumed} <- ensure_board_ready(run, was_alive?),
           {:ok, payload} <-
             Board.append(run.public_id, "you", %{
               kind: :question,
               body: trimmed,
               to: Mentions.parse(trimmed)
             }) do
        {:ok,
         %{
           run_id: run.public_id,
           resumed: not was_alive?,
           message: serialize_message(payload)
         }}
      end
    end
  end

  @spec stop_run(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found}
  def stop_run(public_id, opts \\ []) when is_binary(public_id) do
    case Runs.get_run_by_public_id(public_id) do
      nil ->
        {:error, :not_found}

      run ->
        Runs.stop_run(run)
        fresh = Runs.get_run_by_public_id(public_id) || run
        {:ok, serialize_run_summary(fresh, base_url(opts))}
    end
  end

  @spec resolve_report(map()) :: {:ok, String.t()} | :not_ready
  def resolve_report(%{meta: %{"report_retained" => true}}), do: :not_ready
  def resolve_report(%{status: :complete} = run), do: Artifacts.latest(run)
  def resolve_report(_run), do: :not_ready

  @spec serialize_run_summary(map(), String.t()) :: map()
  def serialize_run_summary(run, base \\ base_url([])) do
    %{
      run_id: run.public_id,
      title: run.title,
      prompt: run.prompt,
      status: Atom.to_string(run.status),
      mode: Atom.to_string(run.mode),
      model: run.model,
      tokens_in: run.tokens_in,
      tokens_out: run.tokens_out,
      usage_estimated: run.mode == :demo or (run.meta || %{})["usage_estimated"] == true,
      active_seconds: Runs.Run.active_seconds(run),
      message_count: run.message_count,
      error: run.error,
      url: "#{String.trim_trailing(base, "/")}/runs/#{run.public_id}",
      inserted_at: iso_dt(run.inserted_at),
      updated_at: iso_dt(run.updated_at),
      completed_at: iso_dt(run.completed_at)
    }
  end

  @spec serialize_task(map()) :: map()
  def serialize_task(task) do
    %{
      key: task.key,
      title: task.title,
      status: Atom.to_string(task.status),
      assignee: task.assignee_key,
      depends_on: List.wrap(task.depends_on || []),
      verify_attempts: task.verify_attempts,
      verification: Atom.to_string(Apiary.Swarm.Verification.outcome(task)),
      verification_note: (task.meta || %{})["verifier_caveat"],
      result_seq: task.result_seq,
      done_criteria: task.done_criteria
    }
  end

  @spec serialize_agent(map()) :: map()
  def serialize_agent(agent) do
    %{
      key: agent.key,
      name: agent.name,
      role: Atom.to_string(agent.role),
      role_chip: get_in(agent.meta || %{}, ["role_chip"]),
      model: agent.model,
      status: Atom.to_string(agent.status),
      current_activity: agent.current_activity,
      usage_estimated: (agent.meta || %{})["usage_estimated"] == true,
      turns_used: agent.turns_used,
      searches_used: agent.searches_used,
      tokens_in: agent.tokens_in,
      tokens_out: agent.tokens_out
    }
  end

  @spec serialize_message(map()) :: map()
  def serialize_message(msg) do
    kind = Map.get(msg, :kind)
    taint = Map.get(msg, :taint)
    meta = Map.get(msg, :meta) || %{}
    sender_role = Map.get(msg, :sender_role) || Map.get(meta, "sender_role")

    %{
      seq: Map.get(msg, :seq),
      sender_key: Map.get(msg, :sender_key),
      sender_name: Map.get(msg, :sender_name),
      sender_role:
        if(is_atom(sender_role) and not is_nil(sender_role),
          do: Atom.to_string(sender_role),
          else: sender_role
        ),
      kind: if(is_atom(kind) and not is_nil(kind), do: Atom.to_string(kind), else: kind),
      task_key: Map.get(msg, :task_key),
      in_reply_to: Map.get(msg, :in_reply_to),
      recipients: List.wrap(Map.get(msg, :recipients) || []),
      body: Map.get(msg, :body),
      taint: if(is_atom(taint) and not is_nil(taint), do: Atom.to_string(taint), else: taint),
      tokens_in: Map.get(msg, :tokens_in, 0),
      tokens_out: Map.get(msg, :tokens_out, 0),
      inserted_at: iso_dt(Map.get(msg, :inserted_at))
    }
  end

  @spec format_error(term()) :: {String.t(), String.t()}
  def format_error(:empty_prompt), do: {"empty_prompt", "Prompt cannot be empty."}

  def format_error(:invalid_mode),
    do: {"invalid_mode", "Mode must be \"live\" or \"demo\"."}

  def format_error(:empty_body), do: {"empty_body", "Message body cannot be empty."}
  def format_error(:body_too_long), do: {"body_too_long", "Message exceeds maximum length."}
  def format_error(:not_found), do: {"not_found", "Run not found."}

  def format_error(:run_closed),
    do: {"run_closed", "This run has ended and cannot accept follow-ups."}

  def format_error(:no_board),
    do: {"no_board", "Run board is not currently active."}

  def format_error({:not_resumable, status}),
    do: {"run_closed", "Run in status #{status} cannot be resumed."}

  def format_error(:invalid_kinds),
    do: {"invalid_kinds", "Unknown message kind in kinds filter."}

  def format_error(%Ecto.Changeset{} = changeset) do
    detail =
      Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
        Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
          opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
        end)
      end)
      |> Enum.map_join("; ", fn {field, errs} -> "#{field} #{Enum.join(errs, ", ")}" end)

    if detail == "",
      do: {"validation_error", "Validation failed."},
      else: {"validation_error", detail}
  end

  def format_error(other) do
    require Logger
    Logger.warning("API error mapped to internal_error: #{inspect(other)}")
    {"internal_error", "An unexpected error occurred."}
  end

  defp ensure_resumable(%{status: status}) when status in [:stopped, :failed, :capped],
    do: {:error, :run_closed}

  defp ensure_resumable(_run), do: :ok

  defp ensure_board_ready(_run, true), do: {:ok, :already_alive}

  defp ensure_board_ready(%{status: :complete} = run, false), do: Runs.resume_run(run)

  defp ensure_board_ready(run, false) do
    if Board.alive?(run.public_id), do: {:ok, run}, else: {:error, :no_board}
  end

  defp base_url(opts) do
    blank_to_nil(opts[:base_url]) || Application.get_env(:apiary, :public_url) ||
      ApiaryWeb.Endpoint.url()
  end

  defp parse_mode(nil), do: {:ok, :live}
  defp parse_mode(""), do: {:ok, :live}
  defp parse_mode("live"), do: {:ok, :live}
  defp parse_mode(:live), do: {:ok, :live}
  defp parse_mode("demo"), do: {:ok, :demo}
  defp parse_mode(:demo), do: {:ok, :demo}
  defp parse_mode(_), do: {:error, :invalid_mode}

  defp parse_kinds(nil), do: {:ok, nil}
  defp parse_kinds(""), do: {:error, :invalid_kinds}
  defp parse_kinds([]), do: {:error, :invalid_kinds}

  defp parse_kinds(raw) when is_binary(raw) do
    raw
    |> String.split(",", trim: true)
    |> parse_kinds()
  end

  defp parse_kinds(list) when is_list(list) do
    names = Enum.map(list, &(&1 |> to_string() |> String.trim() |> String.downcase()))

    if names == [] or Enum.any?(names, &(not Map.has_key?(@kind_map, &1))) do
      {:error, :invalid_kinds}
    else
      {:ok, names |> Enum.map(&Map.fetch!(@kind_map, &1)) |> Enum.uniq()}
    end
  end

  defp parse_kinds(_), do: {:error, :invalid_kinds}

  defp parse_int(val, _default) when is_integer(val), do: val

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} -> n
      _ -> default
    end
  end

  defp parse_int(_, default), do: default

  defp string_field(val) when is_binary(val), do: val |> String.replace("\0", "") |> String.trim()
  defp string_field(_), do: ""

  defp blank_to_nil(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp blank_to_nil(_), do: nil

  defp iso_dt(nil), do: nil
  defp iso_dt(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso_dt(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp iso_dt(other), do: to_string(other)
end
