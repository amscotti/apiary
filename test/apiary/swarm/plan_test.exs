defmodule Apiary.Swarm.PlanTest do
  use ExUnit.Case, async: true

  alias Apiary.Swarm.Plan

  defp plan_json(overrides \\ %{}) do
    Jason.encode!(
      Map.merge(
        %{
          "swarm_name" => "Test swarm",
          "goal" => "Do the thing",
          "done_looks_like" => "A verified result",
          "tasks" => [
            %{
              "key" => "research",
              "agent" => "@scout",
              "role" => "RESEARCH",
              "title" => "Find evidence",
              "owns" => ["sources"],
              "must_not_touch" => ["the memo"],
              "done" => "three sources",
              "depends_on" => []
            },
            %{
              "key" => "draft",
              "agent" => "@maker",
              "role" => "WRITER",
              "title" => "Write the memo",
              "owns" => ["the memo"],
              "must_not_touch" => ["verification"],
              "done" => "a clear memo",
              "depends_on" => ["research"]
            }
          ],
          "verifier_covers" => ["draft"]
        },
        overrides
      )
    )
  end

  test "accepts a valid plan and always covers every worker task" do
    assert {:ok, plan, verify} = Plan.parse(plan_json(), 6)
    assert plan.swarm_name == "Test swarm"
    assert Enum.map(plan.tasks, & &1.key) == ["research", "draft"]
    assert plan.verifier_covers == ["research", "draft"]
    assert verify.key == "verify"
  end

  test "accepts JSON wrapped in a markdown fence" do
    fenced = "```json\n" <> plan_json() <> "\n```"
    assert {:ok, plan, _} = Plan.parse(fenced, 6)
    assert length(plan.tasks) == 2
  end

  test "rejects duplicate keys" do
    json =
      plan_json(%{
        "tasks" => [
          %{"key" => "same", "agent" => "@a", "title" => "One"},
          %{"key" => "same", "agent" => "@b", "title" => "Two"}
        ]
      })

    assert {:error, reasons} = Plan.parse(json, 6)
    assert Enum.any?(reasons, &String.contains?(&1, "duplicate"))
  end

  test "rejects dependencies on tasks that do not exist" do
    json =
      plan_json(%{
        "tasks" => [
          %{"key" => "draft", "agent" => "@maker", "title" => "Write", "depends_on" => ["ghost"]}
        ]
      })

    assert {:error, reasons} = Plan.parse(json, 6)
    assert Enum.any?(reasons, &String.contains?(&1, "ghost"))
  end

  test "rejects a plan above the agent cap" do
    tasks =
      for n <- 1..7 do
        %{"key" => "t#{n}", "agent" => "@a#{n}", "title" => "Task #{n}"}
      end

    assert {:error, reasons} = Plan.parse(plan_json(%{"tasks" => tasks}), 3)
    assert Enum.any?(reasons, &String.contains?(&1, "cap"))
  end

  test "rejects prose with no JSON object" do
    assert {:error, ["no JSON object found"]} = Plan.parse("I would rather not.", 6)
  end

  test "rescues a plan where every worker forbids the final ranking" do
    json =
      plan_json(%{
        "tasks" => [
          %{
            "key" => "research",
            "agent" => "@scout",
            "title" => "Find evidence",
            "owns" => ["sources"],
            "must_not_touch" => ["final ranking"],
            "done" => "three sources",
            "depends_on" => []
          },
          %{
            "key" => "draft",
            "agent" => "@maker",
            "title" => "Rank the options",
            "owns" => ["options"],
            "must_not_touch" => ["final ranking", "verification"],
            "done" => "a ranking",
            "depends_on" => ["research"]
          }
        ]
      })

    assert {:ok, plan, verify} = Plan.parse(json, 6)
    last = List.last(plan.tasks)
    assert "final synthesis and ranked recommendation" in last.owns
    refute Enum.any?(last.must_not_touch, &String.match?(&1, ~r/ranking/i))
    assert verify.owns == ["verdict", "evidence check"]
  end

  test "verifier task is sanitized to judging only" do
    json =
      plan_json(%{
        "tasks" => [
          %{
            "key" => "research",
            "agent" => "@scout",
            "title" => "Find evidence",
            "depends_on" => []
          },
          %{
            "key" => "verify",
            "agent" => "@verifier",
            "role" => "VERIFY",
            "title" => "Verify and rank",
            "owns" => ["verdict", "final ranking"],
            "must_not_touch" => ["rewriting the memo"],
            "done" => "a verdict and a ranking",
            "depends_on" => ["research"]
          }
        ]
      })

    assert {:ok, _plan, verify} = Plan.parse(json, 6)
    assert verify.owns == ["verdict", "evidence check"]
    assert verify.depends_on == ["research"]
  end

  test "rejects self-dependencies and cyclic task graphs" do
    self_json =
      plan_json(%{
        "tasks" => [
          %{"key" => "alpha", "agent" => "@scout", "title" => "A", "depends_on" => ["alpha"]}
        ]
      })

    assert {:error, reasons} = Plan.parse(self_json, 6)
    assert Enum.any?(reasons, &String.contains?(&1, "itself"))

    cycle_json =
      plan_json(%{
        "tasks" => [
          %{"key" => "alpha", "agent" => "@scout", "title" => "A", "depends_on" => ["beta"]},
          %{"key" => "beta", "agent" => "@maker", "title" => "B", "depends_on" => ["alpha"]}
        ]
      })

    assert {:error, cycle_reasons} = Plan.parse(cycle_json, 6)
    assert Enum.any?(cycle_reasons, &String.contains?(&1, "cycle"))
  end

  test "deduplicates verifier key if worker takes verify and strips reserved agent handles" do
    json =
      plan_json(%{
        "tasks" => [
          %{"key" => "draft", "agent" => "@you", "title" => "Draft"},
          %{
            "key" => "verify",
            "agent" => "@orchestra",
            "title" => "Check",
            "depends_on" => "draft"
          }
        ]
      })

    assert {:ok, plan, verify} = Plan.parse(json, 6)
    assert Enum.map(plan.tasks, & &1.agent) == ["draft", "verify"]
    refute "you" in Enum.map(plan.tasks, & &1.agent)
    refute "orchestra" in Enum.map(plan.tasks, & &1.agent)
    assert verify.key == "verify-work"
  end

  test "parses JSON followed by prose containing braces and respects worker-only cap" do
    raw =
      plan_json(%{
        "tasks" => [%{"key" => "research", "agent" => "@scout", "title" => "Solo"}]
      }) <> "\n\nNote: placeholders use {curly braces}."

    assert {:ok, plan, verify} = Plan.parse(raw, 1)
    assert length(plan.tasks) == 1
    assert verify.agent == "verifier"
  end
end
