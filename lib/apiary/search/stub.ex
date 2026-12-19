defmodule Apiary.Search.Stub do
  @moduledoc "Deterministic search results for tests and offline demos."

  @behaviour Apiary.Search

  @sources %{
    mast: %{
      title: "Why Do Multi-Agent LLM Systems Fail?",
      url: "https://arxiv.org/abs/2503.13657",
      snippet: "The MAST taxonomy identifies 14 failure modes across seven frameworks.",
      summary:
        "Failures include repeated steps, misalignment between agents and missed stopping conditions.",
      site: "arXiv",
      date: "2025-03-18"
    },
    handoffs: %{
      title: "Benchmarking multi-agent architectures",
      url: "https://www.langchain.com/blog/benchmarking-multi-agent-architectures",
      snippet: "A supervisor can lose details when relaying a worker's answer.",
      summary:
        "Forwarding the original answer helped close the gap in a supervisor vs. swarm benchmark.",
      site: "LangChain",
      date: nil
    },
    tokens: %{
      title: "How we built our multi-agent research system",
      url: "https://www.anthropic.com/engineering/multi-agent-research-system",
      snippet: "Anthropic reports roughly 15× the tokens of a typical chat interaction.",
      summary:
        "Parallel research helped with broad questions, but token usage was about 15× that of chat.",
      site: "Anthropic",
      date: "2025-06-13"
    }
  }

  def url(key), do: Map.fetch!(@sources, key).url

  @impl true
  def search(query, _opts \\ []) do
    results =
      cond do
        String.contains?(query, "token") -> [@sources.tokens]
        String.contains?(query, "coordination") -> [@sources.mast, @sources.handoffs]
        true -> [@sources.mast, @sources.handoffs, @sources.tokens]
      end

    {:ok, results}
  end
end
