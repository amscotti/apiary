defmodule Apiary.Swarm.SourcesTest do
  use Apiary.DataCase

  alias Apiary.Runs.{Message, Run}
  alias Apiary.Search
  alias Apiary.Swarm.Sources

  defp run_id do
    Repo.insert!(%Run{public_id: Apiary.Runs.short_id(), prompt: "Research", model: "test"}).id
  end

  defp post(run_id, seq, sender, results, kind \\ :search) do
    Repo.insert!(%Message{
      run_id: run_id,
      seq: seq,
      sender_key: sender,
      kind: kind,
      body: "Not a source",
      meta: %{"results" => results}
    })
  end

  test "indexes all search metadata in first-seen order with stable citations and distinct agents" do
    run_id = run_id()
    shared = %{url: "https://example.org/shared", title: "Shared"}
    offline = %{url: nil, title: " Bulletin ", snippet: "Offline"}
    extra = for n <- 1..15, do: %{url: "https://example.org/#{n}", title: "Source #{n}"}

    post(run_id, 1, "scout", [shared, offline | extra])
    post(run_id, 2, "maker", [%{shared | title: "Different text"}, offline])
    post(run_id, 3, "scout", [shared])

    markdown = Sources.markdown(run_id)
    prompt = Search.to_prompt([offline, shared])
    assert [_, id] = Regex.run(~r/\[(S\w+)\] Shared/, prompt)
    assert [_, offline_id] = Regex.run(~r/\[(S\w+)\] \s*Bulletin/, prompt)
    assert ["## Sources", "", first, second | rest] = String.split(markdown, "\n")
    assert first == "- [#{id}] [Shared](https://example.org/shared) — @scout, @maker"
    assert second == "- [#{offline_id}] Bulletin — @scout, @maker"
    assert length(rest) == 15
    assert List.last(rest) =~ "Source 15"
  end

  test "ignores other runs, unrelated messages and empty or malformed metadata" do
    run_id = run_id()
    hit = %{title: "Ignored", url: "https://example.org"}
    post(run_id(), 1, "scout", [hit])
    post(run_id, 1, "scout", [hit], :proposal)
    post(run_id, 2, "scout", [nil, %{}, %{"title" => []}])
    post(run_id, 3, "scout", "not a list")
    assert Sources.markdown(run_id) == ""
  end

  test "renders a single line per result and only links web URLs" do
    run_id = run_id()

    post(run_id, 1, "scout", [
      %{title: "Title\n## Heading", url: "javascript:invalid"},
      %{title: "Report [PDF]", url: "https://example.org/test(1)?q=a%20b"}
    ])

    markdown = Sources.markdown(run_id)
    assert markdown =~ "Title ## Heading — @scout"
    refute markdown =~ "javascript:"
    assert markdown =~ "[Report (PDF)](https://example.org/test%281%29?q=a%20b)"
  end
end
