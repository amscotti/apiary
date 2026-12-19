defmodule ApiaryWeb.MCP.Server do
  @moduledoc """
  JSON-RPC 2.0 dispatcher implementing Model Context Protocol (MCP) tools and
  resources over `ApiaryWeb.API.SwarmAPI`.
  """

  alias Apiary.Runs
  alias ApiaryWeb.API.SwarmAPI

  @supported_versions ["2025-06-18", "2025-03-26", "2024-11-05"]
  @default_version "2025-03-26"

  @spec default_protocol_version() :: String.t()
  def default_protocol_version, do: @default_version

  @spec handle_message(term(), keyword()) :: :accepted | {:reply, map(), String.t()}
  def handle_message(msg, opts \\ [])

  def handle_message(%{"jsonrpc" => "2.0", "method" => method} = msg, opts)
      when is_binary(method) do
    params = Map.get(msg, "params")

    case Map.fetch(msg, "id") do
      :error ->
        :accepted

      {:ok, id} when is_binary(id) or is_integer(id) ->
        dispatch_request(id, method, params, opts)

      {:ok, _invalid_id} ->
        {:reply, error_response(nil, -32600, "Invalid Request: id must be a string or integer."),
         @default_version}
    end
  end

  def handle_message(_other, _opts) do
    {:reply, error_response(nil, -32600, "Invalid Request: expected JSON-RPC 2.0 object."),
     @default_version}
  end

  defp dispatch_request(id, "initialize", params, _opts) do
    requested = is_map(params) && Map.get(params, "protocolVersion")

    version =
      if is_binary(requested) and requested in @supported_versions,
        do: requested,
        else: @default_version

    result = %{
      protocolVersion: version,
      capabilities: %{
        tools: %{listChanged: false},
        resources: %{subscribe: false, listChanged: false}
      },
      serverInfo: %{
        name: "apiary",
        version: "0.1.0"
      },
      instructions:
        "Apiary coordinates asynchronous multi-agent research swarms. Call `start_swarm` " <>
          "(returns immediately with `run_id` and UI `url`), poll `get_swarm_status` until " <>
          "the run ends. Call `get_swarm_report` only if `report_ready` is true. Check each task’s `verification` before treating it as verified. Use `send_swarm_followup` to " <>
          "steer an active run or reopen a completed run to refine its report."
    }

    {:reply, ok_response(id, result), version}
  end

  defp dispatch_request(id, "ping", _params, _opts) do
    {:reply, ok_response(id, %{}), @default_version}
  end

  defp dispatch_request(id, "tools/list", _params, _opts) do
    {:reply, ok_response(id, %{tools: tools_list()}), @default_version}
  end

  defp dispatch_request(id, "tools/call", %{"name" => name} = params, opts)
       when is_binary(name) do
    args = Map.get(params, "arguments", %{})

    if is_map(args) do
      case call_tool(name, args, opts) do
        {:ok, tool_result} ->
          {:reply, ok_response(id, tool_result), @default_version}

        {:error, {:unknown_tool, unknown}} ->
          {:reply, error_response(id, -32602, "Unknown tool: #{unknown}"), @default_version}

        {:error, {:invalid_arguments, message}} ->
          {:reply, error_response(id, -32602, message), @default_version}
      end
    else
      {:reply, error_response(id, -32602, "Tool arguments must be a JSON object."),
       @default_version}
    end
  end

  defp dispatch_request(id, "tools/call", _params, _opts) do
    {:reply, error_response(id, -32602, "Missing tool name."), @default_version}
  end

  defp dispatch_request(id, "resources/list", _params, _opts) do
    resources =
      Runs.list_runs(25)
      |> Enum.filter(&match?({:ok, _}, SwarmAPI.resolve_report(&1)))
      |> Enum.map(fn run ->
        %{
          uri: "apiary://runs/#{run.public_id}/report",
          name: run.title || "Run #{run.public_id}",
          description: "Final Markdown report for swarm run #{run.public_id}",
          mimeType: "text/markdown"
        }
      end)

    {:reply, ok_response(id, %{resources: resources}), @default_version}
  end

  defp dispatch_request(id, "resources/templates/list", _params, _opts) do
    templates = [
      %{
        uriTemplate: "apiary://runs/{run_id}/report",
        name: "Swarm Report",
        description: "Final Markdown report produced by a swarm run.",
        mimeType: "text/markdown"
      },
      %{
        uriTemplate: "apiary://runs/{run_id}/status",
        name: "Swarm Status",
        description: "Live JSON snapshot of tasks, agents, and progress for a swarm run.",
        mimeType: "application/json"
      }
    ]

    {:reply, ok_response(id, %{resourceTemplates: templates}), @default_version}
  end

  defp dispatch_request(id, "resources/read", %{"uri" => uri}, opts) when is_binary(uri) do
    case read_resource(uri, opts) do
      {:ok, content} ->
        {:reply, ok_response(id, %{contents: [content]}), @default_version}

      {:error, message} ->
        {:reply, error_response(id, -32002, message), @default_version}
    end
  end

  defp dispatch_request(id, "resources/read", _params, _opts) do
    {:reply, error_response(id, -32602, "Missing resource URI."), @default_version}
  end

  defp dispatch_request(id, method, _params, _opts) do
    {:reply, error_response(id, -32601, "Method not found: #{method}"), @default_version}
  end

  defp call_tool("start_swarm", args, opts) do
    case SwarmAPI.start_run(args, opts) do
      {:ok, summary} -> {:ok, json_tool_result(summary)}
      {:error, reason} -> {:ok, tool_error(reason)}
    end
  end

  defp call_tool("list_swarms", args, opts) do
    {:ok, runs} = SwarmAPI.list_runs([limit: args["limit"]] ++ opts)
    {:ok, json_tool_result(%{runs: runs})}
  end

  defp call_tool("get_swarm_status", args, opts) do
    with {:ok, run_id} <- require_string(args, "run_id") do
      case SwarmAPI.get_run_status(run_id, opts) do
        {:ok, status} -> {:ok, json_tool_result(status)}
        {:error, reason} -> {:ok, tool_error(reason)}
      end
    end
  end

  defp call_tool("get_swarm_messages", args, _opts) do
    with {:ok, run_id} <- require_string(args, "run_id") do
      msg_opts = [
        since_seq: args["since_seq"],
        limit: args["limit"],
        kinds: args["kinds"]
      ]

      case SwarmAPI.get_messages(run_id, msg_opts) do
        {:ok, result} -> {:ok, json_tool_result(result)}
        {:error, reason} -> {:ok, tool_error(reason)}
      end
    end
  end

  defp call_tool("get_swarm_report", args, _opts) do
    with {:ok, run_id} <- require_string(args, "run_id") do
      case SwarmAPI.get_report(run_id) do
        {:ok, report} ->
          {:ok,
           %{
             content: [%{type: "text", text: report.content}],
             structuredContent: report,
             isError: false
           }}

        {:error, :report_not_ready, run} ->
          {:ok,
           %{
             content: [
               %{
                 type: "text",
                 text:
                   "Report for run #{run.public_id} is not ready yet (current status: #{run.status})."
               }
             ],
             structuredContent: %{
               error: "report_not_ready",
               run_id: run.public_id,
               status: Atom.to_string(run.status)
             },
             isError: true
           }}

        {:error, reason} ->
          {:ok, tool_error(reason)}
      end
    end
  end

  defp call_tool("send_swarm_followup", args, _opts) do
    with {:ok, run_id} <- require_string(args, "run_id"),
         {:ok, message} <- require_string(args, "message") do
      case SwarmAPI.send_message(run_id, message) do
        {:ok, result} -> {:ok, json_tool_result(result)}
        {:error, reason} -> {:ok, tool_error(reason)}
      end
    end
  end

  defp call_tool("stop_swarm", args, opts) do
    with {:ok, run_id} <- require_string(args, "run_id") do
      case SwarmAPI.stop_run(run_id, opts) do
        {:ok, summary} -> {:ok, json_tool_result(summary)}
        {:error, reason} -> {:ok, tool_error(reason)}
      end
    end
  end

  defp call_tool(unknown, _args, _opts), do: {:error, {:unknown_tool, unknown}}

  defp read_resource(uri, opts) do
    case Regex.run(~r/\Aapiary:\/\/runs\/([a-z0-9]+)\/(report|status)\z/, uri) do
      [_, run_id, "report"] ->
        case SwarmAPI.get_report(run_id) do
          {:ok, report} ->
            {:ok, %{uri: uri, mimeType: "text/markdown", text: report.content}}

          {:error, :not_found} ->
            {:error, "Run #{run_id} not found."}

          {:error, :report_not_ready, run} ->
            {:error, "Report for run #{run.public_id} is not ready yet (#{run.status})."}
        end

      [_, run_id, "status"] ->
        case SwarmAPI.get_run_status(run_id, opts) do
          {:ok, status} ->
            {:ok, %{uri: uri, mimeType: "application/json", text: Jason.encode!(status)}}

          {:error, :not_found} ->
            {:error, "Run #{run_id} not found."}
        end

      _ ->
        {:error, "Unknown resource URI: #{uri}"}
    end
  end

  defp require_string(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)

        if trimmed == "",
          do: {:error, {:invalid_arguments, "#{key} cannot be empty."}},
          else: {:ok, trimmed}

      _ ->
        {:error, {:invalid_arguments, "Missing required string parameter: #{key}"}}
    end
  end

  defp json_tool_result(data) do
    %{
      content: [%{type: "text", text: Jason.encode!(data, pretty: true)}],
      structuredContent: data,
      isError: false
    }
  end

  defp tool_error(reason) do
    {code, message} = SwarmAPI.format_error(reason)

    %{
      content: [%{type: "text", text: message}],
      structuredContent: %{error: code, message: message},
      isError: true
    }
  end

  defp ok_response(id, result), do: %{jsonrpc: "2.0", id: id, result: result}

  defp error_response(id, code, message) do
    %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}
  end

  defp tools_list do
    [
      %{
        name: "start_swarm",
        description:
          "Starts a multi-agent research swarm asynchronously and returns immediately with `run_id`, `status`, and the live UI `url`.",
        inputSchema: %{
          type: "object",
          properties: %{
            prompt: %{type: "string", description: "The question or task for the swarm."},
            mode: %{
              type: "string",
              enum: ["live", "demo"],
              description:
                "Live (default) uses your prompt. Demo plays a fixed offline decision memo and budget follow-up."
            },
            model: %{type: "string", description: "Optional model override."}
          },
          required: ["prompt"],
          additionalProperties: false
        }
      },
      %{
        name: "list_swarms",
        description: "Lists recent swarm runs and their statuses.",
        inputSchema: %{
          type: "object",
          properties: %{
            limit: %{
              type: "integer",
              minimum: 1,
              maximum: 100,
              description: "Maximum number of runs to return (default 20)."
            }
          },
          additionalProperties: false
        }
      },
      %{
        name: "get_swarm_status",
        description:
          "Returns current run status, per-task state, active agents, token/message counts, and whether the final report is ready.",
        inputSchema: %{
          type: "object",
          properties: %{
            run_id: %{type: "string", description: "Public run ID returned by `start_swarm`."}
          },
          required: ["run_id"],
          additionalProperties: false
        }
      },
      %{
        name: "get_swarm_messages",
        description:
          "Reads messages from the shared swarm board, optionally paginated after `since_seq`.",
        inputSchema: %{
          type: "object",
          properties: %{
            run_id: %{type: "string", description: "Public run ID."},
            since_seq: %{
              type: "integer",
              minimum: 0,
              description: "Return messages with seq greater than this cursor (default 0)."
            },
            limit: %{
              type: "integer",
              minimum: 1,
              maximum: 200,
              description: "Maximum number of messages to return (default 50)."
            },
            kinds: %{
              type: "array",
              items: %{type: "string"},
              description:
                "Optional message kinds filter (e.g. proposal, answer, verify, summary)."
            }
          },
          required: ["run_id"],
          additionalProperties: false
        }
      },
      %{
        name: "get_swarm_report",
        description:
          "Fetches the final Markdown deliverable (`report.md`) once a swarm completes.",
        inputSchema: %{
          type: "object",
          properties: %{
            run_id: %{type: "string", description: "Public run ID."}
          },
          required: ["run_id"],
          additionalProperties: false
        }
      },
      %{
        name: "send_swarm_followup",
        description:
          "Sends guidance to an active swarm or reopens a completed swarm so the orchestrator updates tasks and regenerates the report.",
        inputSchema: %{
          type: "object",
          properties: %{
            run_id: %{type: "string", description: "Public run ID."},
            message: %{type: "string", description: "Follow-up request or @mention guidance."}
          },
          required: ["run_id", "message"],
          additionalProperties: false
        }
      },
      %{
        name: "stop_swarm",
        description: "Stops an active swarm run.",
        inputSchema: %{
          type: "object",
          properties: %{
            run_id: %{type: "string", description: "Public run ID."}
          },
          required: ["run_id"],
          additionalProperties: false
        }
      }
    ]
  end
end
