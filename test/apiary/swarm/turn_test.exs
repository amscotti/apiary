defmodule Apiary.Swarm.TurnTest do
  use ExUnit.Case, async: true

  alias Apiary.Swarm.Turn

  test "parses the full contract" do
    turn =
      Turn.parse("""
      {"say": "Here is my answer", "to": ["@critic"], "kind": "proposal",
       "task": "draft", "status": "done", "search": "phoenix liveview 1.2"}
      """)

    assert turn.say == "Here is my answer"
    assert turn.to == ["critic"]
    assert turn.kind == :proposal
    assert turn.task == "draft"
    assert turn.status == :done
    assert turn.search == "phoenix liveview 1.2"
    assert turn.parsed
  end

  test "falls back to prose when the model ignores the contract" do
    turn = Turn.parse("I could not parse this, but here is the answer.")

    assert turn.say == "I could not parse this, but here is the answer."
    assert turn.kind == :proposal
    assert turn.to == []
    refute turn.parsed
  end

  test "extracts verifier verdicts" do
    turn = Turn.parse(~s({"say":"ok","kind":"verify","verdicts":{"draft":"pass","risk":"fail"}}))
    assert turn.verdicts == %{"draft" => "pass", "risk" => "fail"}
  end

  test "unknown kinds default to proposal instead of crashing" do
    turn = Turn.parse(~s({"say":"x","kind":"telepathy"}))
    assert turn.kind == :proposal
  end

  test "strips markdown fences around JSON" do
    turn = Turn.parse("```json\n{\"say\":\"fenced\"}\n```")
    assert turn.say == "fenced"
    assert turn.parsed
  end

  test "preview shows prose while the JSON turn is still streaming" do
    partial = "{\"say\":\"Line one\\nLine two"
    assert Turn.preview_text(partial) == "Line one\nLine two"
  end

  test "bogus none searches are filtered" do
    for raw <- [
          ~s({"say":"evidence","search":"none — every numeral is already on-board #1748","status":"done"}),
          ~s({"say":"evidence","search":"Query: none","status":"done"}),
          ~s({"say":"evidence","search":"n/a","status":"done"})
        ] do
      turn = Turn.parse(raw)
      assert turn.searches == []
      assert turn.search == nil
    end
  end

  test "recovers truncated say and infers done" do
    truncated =
      ~s|{"task":"draft","kind":"proposal","status":"done","to":[],"search":[],"say":"**Status: done** findings that got cut off|

    turn = Turn.parse(truncated)
    assert turn.say =~ "Status: done"
    refute String.starts_with?(turn.say, "{")
    assert turn.status == :done
  end

  test "recovers unclosed say from old field order" do
    truncated = ~s|{"say":"findings that got cut off mid-sentence without closure|
    turn = Turn.parse(truncated)
    assert turn.say =~ "findings that got cut off"
    refute String.contains?(turn.say, "\"say\"")
  end

  test "extracts double-fullwidth DSML calls parameter array and strips raw markup" do
    raw = """
    <｜｜DSML｜｜ calls>
    <｜｜DSML｜｜ invoke name="search">
    <｜｜DSML｜｜ parameter name="search" string="false">["volvo xc60 iiihs safety rating 2025", "mazda cx-50 crash test"]</｜｜DSML｜｜ parameter>
    </｜｜DSML｜｜ invoke>
    </｜｜DSML｜｜ calls>
    """

    turn = Turn.parse(raw)
    assert turn.searches == ["volvo xc60 iiihs safety rating 2025", "mazda cx-50 crash test"]
    assert turn.search == "volvo xc60 iiihs safety rating 2025"
    assert turn.say == ""
  end

  test "extracts multiple JSON objects inside <search> blocks and clamps over-128-char queries" do
    long_query = String.duplicate("x", 160)

    raw =
      ~s|<search>[{"query": "alpha query"}, {"query": "#{long_query}"}]</search>\nHere is prose.|

    turn = Turn.parse(raw)
    assert Enum.at(turn.searches, 0) == "alpha query"
    assert String.length(Enum.at(turn.searches, 1)) == 128
    assert turn.say == "Here is prose."
  end
end
