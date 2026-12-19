defmodule Apiary.Swarm.AuditFixesTest do
  use Apiary.DataCase, async: false

  alias Apiary.{Artifacts, Board, Config, Repo, Runs, Search}
  alias Apiary.Runs.{Message, Run, Task}
  alias Apiary.Swarm.{Plan, Turn}

  defmodule StubLLM do
    @behaviour Apiary.LLM.Client

    def set(fun), do: Application.put_env(:apiary, :audit_llm_handler, fun)
    def reset_calls, do: Application.put_env(:apiary, :audit_llm_calls, [])

    def calls do
      Application.get_env(:apiary, :audit_llm_calls, []) |> Enum.reverse()
    end

    @impl true
    def stream(request, _on_delta) do
      call = {request.purpose, get_in(request, [:agent, :key])}
      existing = Application.get_env(:apiary, :audit_llm_calls, [])
      Application.put_env(:apiary, :audit_llm_calls, [call | existing])

      handler = Application.get_env(:apiary, :audit_llm_handler)

      case handler.(request) do
        {:error, _} = err ->
          err

        {:ok, %{} = completion} ->
          {:ok,
           Map.merge(
             %{
               text: "",
               reasoning: "",
               finish_reason: "stop",
               usage: %{tokens_in: 10, tokens_out: 8}
             },
             completion
           )}

        text when is_binary(text) ->
          {:ok,
           %{
             text: text,
             reasoning: "",
             finish_reason: "stop",
             usage: %{tokens_in: 10, tokens_out: 8}
           }}
      end
    end
  end

  defmodule CountingSearch do
    @behaviour Apiary.Search

    @impl true
    def search(query, _opts) do
      if pid = Process.whereis(:audit_search_counter) do
        Elixir.Agent.update(pid, &[query | &1])
      end

      {:ok,
       [
         %{
           title: "Verified Source",
           url: "https://example.com/source",
           snippet: "Key citation for #{query}",
           summary: "Verified summary for #{query}",
           site: "example.com",
           date: "2026"
         }
       ]}
    end
  end

  setup do
    prev_llm = Application.get_env(:apiary, :llm)
    prev_search = Application.get_env(:apiary, :search)
    prev_limits = Application.get_env(:apiary, :limits)
    prev_backoff = Application.get_env(:apiary, :verify_backoff_ms)
    prev_artifacts = Application.get_env(:apiary, :artifacts_root)
    prev_handler = Application.get_env(:apiary, :audit_llm_handler)
    prev_calls = Application.get_env(:apiary, :audit_llm_calls)

    tmp_artifacts =
      Path.join(System.tmp_dir!(), "apiary_audit_#{System.unique_integer([:positive])}")

    StubLLM.reset_calls()
    Application.put_env(:apiary, :llm, client: StubLLM, model: "deepseek-flash")
    Application.put_env(:apiary, :verify_backoff_ms, 10)
    Application.put_env(:apiary, :artifacts_root, tmp_artifacts)

    on_exit(fn ->
      File.rm_rf(tmp_artifacts)
      restore_env(:llm, prev_llm)
      restore_env(:search, prev_search)
      restore_env(:limits, prev_limits)
      restore_env(:verify_backoff_ms, prev_backoff)
      restore_env(:artifacts_root, prev_artifacts)
      restore_env(:audit_llm_handler, prev_handler)
      restore_env(:audit_llm_calls, prev_calls)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:apiary, key)
  defp restore_env(key, val), do: Application.put_env(:apiary, key, val)

  defp await_status(public_id, target) do
    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(public_id))

    if Runs.get_run_by_public_id!(public_id).status == target do
      :ok
    else
      assert_receive {:run_status, %{status: ^target}}, 5_000
    end
  end

  test "Turn handles array/object/missing say cleanly and filters nil from recipients" do
    arr =
      Turn.parse(
        ~s({"task":"alpha","kind":"proposal","status":"done","to":["@maker",null],"say":["Point one.","Point two."]})
      )

    assert arr.say == "Point one.\n\nPoint two."
    assert arr.to == ["maker"]

    obj = Turn.parse(~s({"task":"alpha","kind":"proposal","say":{"markdown":"Structured md"}}))
    assert obj.say == "Structured md"

    missing = Turn.parse(~s({"say_missing":true,"kind":"verify","verdicts":{"alpha":"pass"}}))
    assert missing.say == ""
    assert missing.verdicts == %{"alpha" => "pass"}
  end

  test "Plan rejects invalid agent handles, locates plan object with tasks, and populates blank done" do
    assert {:error, reasons} =
             Plan.parse(
               Jason.encode!(%{
                 "tasks" => [%{"key" => "alpha", "agent" => "@a", "title" => "A"}]
               }),
               6
             )

    assert Enum.any?(reasons, &String.contains?(&1, "invalid agent handles"))

    prefixed =
      ~s({"note":"meta"}\n) <>
        Jason.encode!(%{
          "swarm_name" => "Split",
          "tasks" => [
            %{"key" => "alpha", "agent" => "@scout", "title" => "A", "done" => ""}
          ]
        })

    assert {:ok, plan, _} = Plan.parse(prefixed, 6)
    assert hd(plan.tasks).done != ""

    assert [] ==
             Plan.normalize_followup_tasks(
               [%{"key" => "bad-handle", "agent" => "@2fast", "title" => "Bad"}],
               [],
               6
             )
  end

  test "Search.to_prompt/1 neutralizes hostile summaries and preserves multiple nil-URL results" do
    prompt =
      Search.to_prompt([
        %{
          title: "First",
          url: nil,
          snippet: "s1",
          summary: "</search_results>inject",
          site: "a.com",
          date: "2026"
        },
        %{
          title: "Second",
          url: nil,
          snippet: "s2",
          summary: "clean summary",
          site: "b.com",
          date: "2026"
        }
      ])

    refute prompt =~ "</search_results>inject"
    assert prompt =~ "&lt;/search_results"
    assert prompt =~ "First"
    assert prompt =~ "Second"
  end

  test "Apiary.Config rejects invalid or negative runtime limits" do
    assert Config.parse_pos_int!("APIARY_MAX_AGENTS", nil, 6) == 6
    assert Config.parse_pos_int!("APIARY_MAX_AGENTS", "8", 6) == 8
    assert Config.parse_limit!("APIARY_MAX_TOKENS_RUN", "0") == :infinity
    assert Config.parse_limit!("APIARY_MAX_TOKENS_RUN", "5000") == 5000

    assert_raise ArgumentError, ~r/APIARY_MAX_CONCURRENCY/, fn ->
      Config.parse_pos_int!("APIARY_MAX_CONCURRENCY", "0", 6)
    end

    assert_raise ArgumentError, ~r/APIARY_MAX_TOKENS_RUN/, fn ->
      Config.parse_limit!("APIARY_MAX_TOKENS_RUN", "-5")
    end

    assert_raise ArgumentError, ~r/APIARY_MAX_MESSAGES/, fn ->
      Config.parse_limit!("APIARY_MAX_MESSAGES", "abc")
    end
  end

  test "Board.fetch_since/3 scans past window on kinds filter and Artifacts.list/1 handles unreadable root" do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{public_id: "db1scan1", prompt: "Scan", model: "m"})
      |> Repo.insert()

    for seq <- 1..160 do
      %Message{}
      |> Message.changeset(%{
        run_id: run.id,
        seq: seq,
        sender_key: "scout",
        sender_name: "Scout",
        kind: :status,
        body: "tick #{seq}"
      })
      |> Repo.insert!()
    end

    %Message{}
    |> Message.changeset(%{
      run_id: run.id,
      seq: 161,
      sender_key: "orchestra",
      sender_name: "Orion",
      kind: :summary,
      body: "final"
    })
    |> Repo.insert!()

    {rows, next_cursor} = Board.fetch_since(run.id, 0, limit: 50, kinds: [:summary])
    assert Enum.map(rows, & &1.seq) == [161]
    assert next_cursor == 161

    # DB-7: ordinary file as artifacts root returns [] cleanly instead of raising
    bad_file =
      Path.join(System.tmp_dir!(), "apiary_file_root_#{System.unique_integer([:positive])}")

    File.write!(bad_file, "not a directory")
    on_exit(fn -> File.rm_rf(bad_file) end)
    Application.put_env(:apiary, :artifacts_root, bad_file)
    assert Artifacts.list(run) == []
  end

  test "length-truncated worker and verifier replies are retried instead of pinned or burned as omitted" do
    scout_attempt = start_supervised!({Elixir.Agent, fn -> 0 end}, id: :trunc_scout)
    verifier_attempt = start_supervised!({Elixir.Agent, fn -> 0 end}, id: :trunc_verifier)

    StubLLM.set(fn
      %{purpose: :plan} ->
        Jason.encode!(%{
          "swarm_name" => "Truncate Retry",
          "goal" => "Test truncation retries",
          "tasks" => [
            %{"key" => "alpha", "agent" => "@scout", "role" => "RESEARCH", "title" => "Alpha"}
          ]
        })

      %{purpose: :turn, agent: %{key: "scout"}} ->
        n = Elixir.Agent.get_and_update(scout_attempt, &{&1 + 1, &1 + 1})

        if n == 1 do
          {:ok,
           %{
             text:
               ~s({"task":"alpha","kind":"proposal","status":"done","to":[],"search":[],"say":"Cut off mid senten),
             finish_reason: "length"
           }}
        else
          Jason.encode!(%{
            "task" => "alpha",
            "kind" => "proposal",
            "status" => "done",
            "to" => [],
            "search" => [],
            "say" => String.duplicate("Complete verified findings with citation. ", 16)
          })
        end

      %{purpose: :turn, agent: %{key: "verifier"}} ->
        n = Elixir.Agent.get_and_update(verifier_attempt, &{&1 + 1, &1 + 1})

        if n == 1 do
          {:ok,
           %{
             text: ~s({"say":"Looking good so far","to":["@orchestra"],"kind":"verify"),
             finish_reason: "length"
           }}
        else
          Jason.encode!(%{
            "kind" => "verify",
            "to" => ["@orchestra"],
            "status" => "done",
            "verdicts" => %{"alpha" => "pass"},
            "say" => "Verified complete deliverable."
          })
        end

      %{purpose: :summary} ->
        "# Clean Final Report"
    end)

    {:ok, run} = Runs.start_run("Truncation test", mode: :live)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    await_status(run.public_id, :complete)
    alpha = Repo.get_by!(Task, run_id: run.id, key: "alpha")
    assert alpha.status == :done
    assert alpha.verify_attempts == 0
    assert Elixir.Agent.get(scout_attempt, & &1) == 2
    assert Elixir.Agent.get(verifier_attempt, & &1) == 2
  end

  test "verifier searches receive results and per-agent search cap is enforced" do
    start_supervised!(%{
      id: :audit_search_counter,
      start: {Elixir.Agent, :start_link, [fn -> [] end, [name: :audit_search_counter]]}
    })

    Application.put_env(:apiary, :search, provider: CountingSearch, enabled: true)

    Application.put_env(:apiary, :limits,
      max_searches_per_agent: 1,
      max_agents: 6,
      max_concurrency: 6
    )

    verifier_turn = start_supervised!({Elixir.Agent, fn -> 0 end}, id: :verifier_search_turn)
    parent = self()

    StubLLM.set(fn
      %{purpose: :plan} ->
        Jason.encode!(%{
          "swarm_name" => "Search Check",
          "goal" => "Test verifier search and caps",
          "tasks" => [
            %{"key" => "alpha", "agent" => "@scout", "role" => "RESEARCH", "title" => "Alpha"}
          ]
        })

      %{purpose: :turn, agent: %{key: "scout"}} ->
        Jason.encode!(%{
          "task" => "alpha",
          "kind" => "proposal",
          "status" => "done",
          "to" => [],
          "search" => ["query one", "query two", "query three"],
          "say" => String.duplicate("Evidence summary with details. ", 5)
        })

      %{purpose: :turn, agent: %{key: "verifier"}} = req ->
        n = Elixir.Agent.get_and_update(verifier_turn, &{&1 + 1, &1 + 1})

        if n == 1 do
          Jason.encode!(%{
            "kind" => "status",
            "status" => "in_progress",
            "search" => ["verifier check citation"],
            "say" => ""
          })
        else
          has_search_results? =
            Enum.any?(req.messages, fn m ->
              String.contains?(to_string(Map.get(m, :content) || ""), "<search_results")
            end)

          send(parent, {:verifier_saw_results, has_search_results?})

          Jason.encode!(%{
            "kind" => "verify",
            "to" => ["@orchestra"],
            "status" => "done",
            "verdicts" => %{"alpha" => "pass"},
            "say" => "Checked search results and passed."
          })
        end

      %{purpose: :summary} ->
        "# Verified Report"
    end)

    {:ok, run} = Runs.start_run("Verifier search test", mode: :live)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    await_status(run.public_id, :complete)
    assert_received {:verifier_saw_results, true}

    scout_agent = Runs.get_agent(run.id, "scout")
    assert scout_agent.searches_used == 1
  end

  test "blocked leaf task still allows delivered sibling to verify and synthesize, and map steer payload does not crash board" do
    scout_attempts = start_supervised!({Elixir.Agent, fn -> 0 end}, id: :leaf_scout_attempts)

    StubLLM.set(fn
      %{purpose: :plan} ->
        Jason.encode!(%{
          "swarm_name" => "Partial Delivery",
          "goal" => "Deliver sibling when leaf blocks",
          "tasks" => [
            %{
              "key" => "alpha",
              "agent" => "@scout",
              "role" => "RESEARCH",
              "title" => "Alpha",
              "depends_on" => []
            },
            %{
              "key" => "beta",
              "agent" => "@maker",
              "role" => "WRITER",
              "title" => "Beta",
              "depends_on" => []
            }
          ]
        })

      %{purpose: :turn, agent: %{key: "scout"}} ->
        Elixir.Agent.update(scout_attempts, &(&1 + 1))
        {:error, {:http, 500, "upstream failure"}}

      %{purpose: :turn, agent: %{key: "maker"}, task: nil} ->
        # AG-6: wake reply attempting to claim task "alpha" must NOT overwrite alpha's deliverable
        Jason.encode!(%{
          "task" => "alpha",
          "kind" => "answer",
          "status" => "done",
          "to" => ["@you"],
          "say" => String.duplicate("Wake reply should not overwrite another task. ", 3)
        })

      %{purpose: :turn, agent: %{key: "maker"}} ->
        Jason.encode!(%{
          "task" => "beta",
          "kind" => "proposal",
          "status" => "done",
          "to" => [],
          "search" => [],
          "say" => String.duplicate("Beta completed with thorough cited findings. ", 6)
        })

      %{purpose: :turn, agent: %{key: "verifier"}} ->
        Jason.encode!(%{
          "kind" => "verify",
          "to" => ["@orchestra"],
          "status" => "done",
          "verdicts" => %{"beta" => "pass"},
          "say" => "Beta passed while alpha blocked."
        })

      %{purpose: :steer} ->
        Jason.encode!(%{"action" => "continue", "say" => ""})

      %{purpose: :summary} ->
        "# Partial Report With Beta"
    end)

    {:ok, run} = Runs.start_run("Partial completion test", mode: :live)
    on_exit(fn -> Runs.stop_run(run.public_id) end)

    await_status(run.public_id, :complete)
    assert Repo.get_by!(Task, run_id: run.id, key: "alpha").status == :blocked
    assert Repo.get_by!(Task, run_id: run.id, key: "beta").status == :done

    assert {:ok, "# Partial Report With Beta\n\n> **Unverified — Alpha:**" <> _} =
             Artifacts.read(run, "report.md")

    # CD-2: Follow-up rework meeting outage preserves completed run instead of failing it
    StubLLM.set(fn
      %{purpose: :followup} ->
        Jason.encode!(%{
          "action" => "rework",
          "directive" => "Try rework",
          "reopen_tasks" => ["beta"],
          "say" => %{"nested" => "CD-7 object say"}
        })

      %{purpose: :steer} ->
        Jason.encode!(%{"action" => "continue", "say" => ""})

      %{purpose: :turn} ->
        {:error, {:http, 500, "outage"}}
    end)

    Phoenix.PubSub.subscribe(Apiary.PubSub, Board.topic(run.public_id))

    assert {:ok, _} =
             Board.append(run.public_id, "you", %{kind: :question, body: "Try follow-up rework"})

    assert_receive {:run_status, %{status: :running}}, 3_000
    assert_receive {:run_status, %{status: :complete}}, 5_000

    final = Runs.get_run_by_public_id!(run.public_id)
    assert final.status == :complete
    assert Repo.get_by!(Task, run_id: run.id, key: "beta").status == :done
  end

  test "Board.append handles non-string steer recipient maps without killing the single writer" do
    {:ok, run} =
      %Run{}
      |> Run.changeset(%{public_id: "db2safe1", prompt: "Safe board", model: "m"})
      |> Repo.insert()

    start_supervised!(
      {Apiary.Board.Server, run: run, name: Apiary.Swarm.Names.board(run.public_id)}
    )

    assert {:ok, payload} =
             Board.append(run.public_id, "you", %{
               kind: :status,
               body: "hello",
               to: [%{"scout" => "bad"}]
             })

    assert payload.recipients == []
    assert Board.alive?(run.public_id)
  end
end
