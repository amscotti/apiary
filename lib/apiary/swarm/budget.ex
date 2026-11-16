defmodule Apiary.Swarm.Budget do
  @moduledoc """
  Soft limits, tracked for telemetry. Token, turn, search and message budgets
  default to unlimited (`:infinity`) so work is not abandoned on a counter.
  An operator may set `APIARY_MAX_*` to an integer to re-enable a hard cap;
  only then will the predicates return true.
  """

  @max_searches_per_turn 4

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

  def get(key), do: Keyword.fetch!(limits(), key)

  def max_searches_per_turn, do: @max_searches_per_turn

  def run_exhausted?(run) do
    exhausted?(run.tokens_in + run.tokens_out, get(:max_tokens_per_run))
  end

  def agent_exhausted?(agent) do
    exhausted?(agent.tokens_in + agent.tokens_out, get(:max_tokens_per_agent))
  end

  def turns_exhausted?(agent) do
    exhausted?(agent.turns_used, get(:max_turns_per_agent))
  end

  def messages_exhausted?(run) do
    exhausted?(run.message_count, get(:max_messages))
  end

  def searches_exhausted?(agent) do
    exhausted?(agent.searches_used, get(:max_searches_per_agent))
  end

  def turn_searches_exhausted?(count), do: count >= @max_searches_per_turn

  defp exhausted?(_used, :infinity), do: false
  defp exhausted?(used, cap) when is_integer(cap), do: used >= cap
  defp exhausted?(_, _), do: false
end
