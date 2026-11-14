defmodule Apiary.Search.Stub do
  @moduledoc "Deterministic search results for tests and offline demos."

  @behaviour Apiary.Search

  @impl true
  def search(query, _opts \\ []) do
    {:ok,
     [
       %{
         title: "Coordination failures in multi-agent LLM systems",
         url: "https://arxiv.org/abs/2503.13657",
         snippet: "A taxonomy of 14 failure modes across seven frameworks.",
         summary:
           "Step repetition and unawareness of termination dominate; protocol design matters more than model choice.",
         site: "arXiv",
         date: "2025-03-18"
       },
       %{
         title: "How we built our multi-agent research system",
         url: "https://www.anthropic.com/engineering/multi-agent-research-system",
         snippet: "Orchestrator-worker with isolated context windows.",
         summary:
           "90.2% improvement over single-agent on the internal eval at roughly 15x chat token usage.",
         site: "Anthropic",
         date: "2025-06-13"
       },
       %{
         title: "Benchmarking multi-agent architectures",
         url: "https://www.langchain.com/blog/benchmarking-multi-agent-architectures",
         snippet: "Supervisor vs swarm on τ-bench.",
         summary: "Supervisor losses traced to paraphrasing; verbatim forwarding fixed the gap.",
         site: "LangChain",
         date: "2025-06-01"
       },
       %{
         title: "Search results for #{query}",
         url: "https://example.com/search?q=#{URI.encode_www_form(query)}",
         snippet: "Stub result.",
         summary: "Stub result used when search is disabled.",
         site: "example.com",
         date: nil
       }
     ]}
  end
end
