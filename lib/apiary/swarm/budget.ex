defmodule Apiary.Swarm.Budget do
  @moduledoc """
  Soft limits, tracked for telemetry. Token, turn, search and message budgets
  default to unlimited (`:infinity`) so work is not abandoned on a counter.
  An operator may set `APIARY_MAX_*` to an integer to re-enable a hard cap;
  only then will the predicates return true.
  """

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
