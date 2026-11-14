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
end
