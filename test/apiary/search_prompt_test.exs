defmodule Apiary.SearchPromptTest do
  use ExUnit.Case, async: true

  alias Apiary.Search

  defp results(query) do
    for n <- 1..8 do
      %{title: "#{query}-#{n}", url: "https://example.org/#{query}/#{n}", snippet: "excerpt"}
    end
  end

  test "shares the prompt window between broad queries and a later targeted round" do
    broad = for query <- ~w(alpha beta gamma), do: {query, results(query)}
    first_prompt = Search.to_prompt(broad)
    targeted = results("targeted")
    prompt = Search.to_prompt([{"targeted", targeted} | broad])

    for query <- ~w(targeted alpha beta gamma) do
      assert prompt =~ "#{query}-3"
      refute prompt =~ "#{query}-4"
    end

    assert [_, "targeted-1"] = Regex.run(~r/\[S\w+\] (\S+)/, prompt)
    assert [_, id] = Regex.run(~r/\[(S\w+)\] alpha-1/, first_prompt)
    assert prompt =~ "[#{id}] alpha-1"
    refute prompt =~ "[#{id}] targeted-1"
  end

  test "duplicate hits do not consume slots or crowd out unique hits within a query" do
    [hit | rest] = results("recent")
    older = List.duplicate(%{hit | title: "old title"}, 12) ++ results("older")
    prompt = Search.to_prompt([{"recent", [hit | rest]}, {"older", older}])

    assert prompt =~ "recent-6"
    assert prompt =~ "older-6"
    refute prompt =~ "old title"
    assert length(Regex.scan(~r/\[S\w+\]/, prompt)) == 12
  end

  test "flat inputs deduplicate before the limit without conflating distinct URL-less hits" do
    first = %{title: "Bulletin", url: nil, snippet: "first excerpt"}
    second = %{first | snippet: "second excerpt", url: ""}
    prompt = Search.to_prompt(List.duplicate(first, 12) ++ [second])

    assert prompt =~ "first excerpt"
    assert prompt =~ "second excerpt"
    assert length(Regex.scan(~r/\[S\w+\]/, prompt) |> Enum.uniq()) == 2
  end
end
