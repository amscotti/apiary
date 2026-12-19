defmodule Apiary.Swarm.Budget do
  @moduledoc """
  Soft limits, tracked for telemetry. Token, turn, search and message budgets
  default to unlimited (`:infinity`). Check again at the point of use:
  search continuations, retries and synthesis all consume tokens. Input
  usage and concurrent requests can exceed the remaining allowance.
  """

  alias Apiary.{LLM, Runs}

  @type limit_key ::
          :max_agents
          | :max_concurrency
          | :max_tokens_per_run
          | :max_tokens_per_agent
          | :max_messages
          | :max_turns_per_agent
          | :max_reply_depth
          | :max_searches_per_agent

  @type cap :: non_neg_integer() | :infinity
  @type limits :: [{limit_key(), cap()}]

  @max_searches_per_turn 4

  def complete(run, request) do
    key = get_in(request, [:agent, :key]) || "orchestra"
    preflight = fn -> allowance(run.id, key, request.max_tokens) end

    on_retry = fn reason, attempt, retries, delay ->
      Apiary.Board.append(run.public_id, key, %{
        kind: :status,
        body:
          "#{LLM.Error.describe(reason) || "Request failed"}. Retry #{attempt}/#{retries} in #{delay} ms."
      })
    end

    with {:ok, limit} <- preflight.(),
         request =
           Map.merge(request, %{max_tokens: limit, preflight: preflight, on_retry: on_retry}),
         {:ok, %{usage: usage} = response} <- LLM.complete(run, request) do
      Runs.add_tokens(run.id, usage.tokens_in, usage.tokens_out)

      if agent = Runs.get_agent(run.id, key) do
        Runs.add_agent_tokens(agent, usage, usage[:estimated] || run.mode == :demo)
      end

      {:ok, response}
    end
  end

  defp allowance(run_id, key, max_tokens) do
    current = Runs.get_run!(run_id)
    agent = Runs.get_agent(run_id, key)

    cond do
      run_exhausted?(current) or messages_exhausted?(current) ->
        {:error, :run_cap}

      agent && agent_exhausted?(agent) ->
        {:error, :agent_cap}

      true ->
        limit =
          max_tokens
          |> remaining(current, get(:max_tokens_per_run))
          |> remaining(agent, get(:max_tokens_per_agent))

        {:ok, limit}
    end
  end

  defp remaining(limit, nil, _), do: limit
  defp remaining(limit, _, :infinity), do: limit
  defp remaining(limit, stats, cap), do: min(limit, cap - stats.tokens_in - stats.tokens_out)

  @spec limits() :: limits()
  def limits do
    Application.get_env(:apiary, :limits, [])
    |> Keyword.put_new(:max_agents, 6)
    |> Keyword.put_new(:max_concurrency, 6)
    |> Keyword.put_new(:max_tokens_per_run, :infinity)
    |> Keyword.put_new(:max_tokens_per_agent, :infinity)
    |> Keyword.put_new(:max_messages, :infinity)
    |> Keyword.put_new(:max_turns_per_agent, :infinity)
    |> Keyword.put_new(:max_reply_depth, 12)
    |> Keyword.put_new(:max_searches_per_agent, :infinity)
  end

  @spec get(limit_key()) :: cap()
  def get(key), do: Keyword.fetch!(limits(), key)

  @spec max_searches_per_turn() :: pos_integer()
  def max_searches_per_turn, do: @max_searches_per_turn

  @spec run_exhausted?(%{tokens_in: integer(), tokens_out: integer()}) :: boolean()
  def run_exhausted?(run) do
    exhausted?(run.tokens_in + run.tokens_out, get(:max_tokens_per_run))
  end

  @spec agent_exhausted?(%{tokens_in: integer(), tokens_out: integer()}) :: boolean()
  def agent_exhausted?(agent) do
    exhausted?(agent.tokens_in + agent.tokens_out, get(:max_tokens_per_agent))
  end

  @spec turns_exhausted?(%{turns_used: integer()}) :: boolean()
  def turns_exhausted?(agent) do
    exhausted?(agent.turns_used, get(:max_turns_per_agent))
  end

  @spec messages_exhausted?(%{message_count: integer()}) :: boolean()
  def messages_exhausted?(run) do
    exhausted?(run.message_count, get(:max_messages))
  end

  @spec searches_exhausted?(%{searches_used: integer()}) :: boolean()
  def searches_exhausted?(agent) do
    exhausted?(agent.searches_used, get(:max_searches_per_agent))
  end

  @spec turn_searches_exhausted?(non_neg_integer()) :: boolean()
  def turn_searches_exhausted?(count), do: count >= @max_searches_per_turn

  defp exhausted?(_used, :infinity), do: false
  defp exhausted?(used, cap) when is_integer(cap), do: used >= cap
  defp exhausted?(_, _), do: false
end
