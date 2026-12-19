defmodule Apiary.Swarm.Verification do
  @moduledoc """
  Bounded review policy. Task completion is a scheduling decision, not proof
  of verification. Only explicit passes with a pinned deliverable count.
  """

  @max_questions 2
  @max_revisions 2

  def questions_left?(count), do: count < @max_questions

  def for_dispatch(%{assignee_key: "verifier"} = task, count) do
    %{task | meta: Map.put(task.meta || %{}, "require_verdict", not questions_left?(count))}
  end

  def for_dispatch(task, _), do: task

  def deliverable?(%{kind: kind, body: body} = post, turn)
      when kind in [:proposal, :answer, :critique] and is_binary(body) do
    Map.get(turn, :parsed, true) and get_in(Map.get(post, :meta) || %{}, ["truncated"]) != true and
      not Regex.match?(
        ~r/^[[:space:]]*(?:(?:task )?(?:done|completed?|finished)|ok)?[.![:space:]]*$/i,
        body
      )
  end

  def deliverable?(_, _), do: false

  def outcome(%{assignee_key: "verifier"}), do: :not_applicable
  def outcome(%{result_seq: nil}), do: :unverified
  def outcome(%{status: :done, meta: %{"verification" => "unverified"}}), do: :unverified

  def outcome(%{status: :done, meta: %{"verified_with_caveats" => true}}),
    do: :accepted_with_caveats

  def outcome(%{status: :done}), do: :verified
  def outcome(_), do: :unverified

  def review(%{status: status}, _, _) when status in [:done, :blocked, :failed], do: :keep

  def review(%{result_seq: seq} = task, "pass", _) when is_integer(seq) do
    {:resolve, %{status: :done, meta: Map.delete(task.meta || %{}, "turn_nudge")}}
  end

  def review(task, verdict, feedback) do
    attempts = (task.verify_attempts || 0) + 1
    meta = Map.delete(task.meta || %{}, "turn_nudge")
    missing? = is_nil(verdict)

    reason =
      cond do
        is_nil(task.result_seq) and verdict != "fail" ->
          "No substantive deliverable. Post your complete answer as a proposal or answer."

        missing? ->
          "Verifier omitted a verdict after #{attempts} reviews."

        true ->
          String.slice(feedback || "Verifier rejected the deliverable.", 0, 600)
      end

    cond do
      attempts <= @max_revisions and missing? ->
        {:retry, %{status: :awaiting_verify, verify_attempts: attempts}}

      attempts <= @max_revisions ->
        {:rework,
         %{
           status: :ready,
           result_seq: nil,
           verify_attempts: attempts,
           meta: Map.put(meta, "verifier_feedback", reason)
         }}

      is_nil(task.result_seq) ->
        {:resolve, %{status: :failed, verify_attempts: attempts}}

      true ->
        meta =
          Map.merge(meta, %{
            "verified_with_caveats" => true,
            "verifier_caveat" => reason,
            "verification" => if(missing?, do: "accepted_with_caveats", else: "unverified")
          })

        {:resolve, %{status: :done, verify_attempts: attempts, meta: meta}}
    end
  end
end
