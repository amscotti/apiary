defmodule Apiary.Swarm.Budget do
  @moduledoc """
  Hard caps enforced in code. A prompt may mention the budget; only this module
  and the scheduler can stop a run.
  """

  def limits do
    Application.get_env(:apiary, :limits, [])
    |> Keyword.put_new(:max_agents, 6)
    |> Keyword.put_new(:max_concurrency, 6)
    |> Keyword.put_new(:max_tokens_per_run, 600_000)
    |> Keyword.put_new(:max_tokens_per_agent, 150_000)
    |> Keyword.put_new(:max_messages, 400)
    |> Keyword.put_new(:max_turns_per_agent, 12)
    |> Keyword.put_new(:max_reply_depth, 12)
    |> Keyword.put_new(:max_searches_per_agent, 10)
  end

  def get(key), do: Keyword.fetch!(limits(), key)

  def run_exhausted?(run) do
    run.tokens_in + run.tokens_out >= get(:max_tokens_per_run)
  end

  def agent_exhausted?(agent) do
    agent.tokens_in + agent.tokens_out >= get(:max_tokens_per_agent)
  end

  def turns_exhausted?(agent) do
    agent.turns_used >= get(:max_turns_per_agent)
  end

  def messages_exhausted?(run) do
    run.message_count >= get(:max_messages)
  end

  def searches_exhausted?(agent) do
    agent.searches_used >= get(:max_searches_per_agent)
  end
end
