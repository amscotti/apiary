defmodule Apiary.Board.Envelope do
  @moduledoc """
  The one shape every board post takes. Validation happens at a single ingress
  (Board.Server), which stamps identity and sequence number.
  """

  @enforce_keys [:run_id, :seq, :sender_key, :kind, :body]
  defstruct [
    :id,
    :run_id,
    :seq,
    :sender_key,
    :sender_name,
    :sender_role,
    :kind,
    :task_key,
    :in_reply_to,
    :recipients,
    :body,
    :taint,
    :tokens_in,
    :tokens_out,
    :meta,
    :created_at
  ]

  @kinds Apiary.Runs.Message.kinds()
  @max_body 64_000

  @type kind ::
          :task
          | :question
          | :answer
          | :proposal
          | :critique
          | :artifact_ref
          | :vote
          | :status
          | :escalation
          | :approval
          | :verify
          | :summary
          | :search
          | :system

  @type taint :: :trusted | :untrusted | :derived

  @type build_error ::
          :missing_kind
          | {:unknown_kind, term()}
          | {:disallowed_kind, kind(), atom() | nil}
          | :missing_body
          | :empty_body
          | :body_too_long
          | :sender_spoofing
          | :capabilities_not_supported

  @type caller :: %{
          optional(:key) => String.t(),
          optional(:name) => String.t(),
          optional(:role) => atom(),
          optional(atom()) => any()
        }

  @type t :: %__MODULE__{
          id: String.t() | nil,
          run_id: pos_integer(),
          seq: non_neg_integer(),
          sender_key: String.t(),
          sender_name: String.t() | nil,
          sender_role: atom() | nil,
          kind: kind(),
          task_key: String.t() | nil,
          in_reply_to: non_neg_integer() | nil,
          recipients: [String.t()],
          body: String.t(),
          taint: taint(),
          tokens_in: non_neg_integer(),
          tokens_out: non_neg_integer(),
          meta: map(),
          created_at: DateTime.t() | nil
        }

  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  Builds a validated envelope. `caller` is a roster entry resolved by the board
  from the calling process's registered key — never from the payload.
  """
  @spec build(map(), caller(), map(), non_neg_integer()) :: {:ok, t()} | {:error, build_error()}
  def build(attrs, caller, roster, seq) do
    with {:ok, kind} <- fetch_kind(attrs),
         :ok <- validate_kind_for_role(kind, caller[:role]),
         {:ok, body} <- fetch_body(attrs),
         :ok <- reject_sender(attrs),
         {:ok, recipients, explicit_known, unknown} <- recipients(attrs, body, roster),
         :ok <- validate_capabilities(attrs) do
      meta =
        (attrs[:meta] || %{})
        |> Map.put("explicit_to", explicit_known)

      meta =
        if unknown == [] do
          meta
        else
          Map.put(meta, "unknown_mentions", unknown)
        end

      {:ok,
       %__MODULE__{
         id: Ecto.UUID.generate(),
         run_id: attrs.run_id,
         seq: seq,
         sender_key: caller.key,
         sender_name: caller.name,
         sender_role: caller.role,
         kind: kind,
         task_key: attrs[:task_key],
         in_reply_to: attrs[:in_reply_to],
         recipients: recipients,
         body: body,
         taint: attrs[:taint] || :trusted,
         tokens_in: attrs[:tokens_in] || 0,
         tokens_out: attrs[:tokens_out] || 0,
         meta: meta
       }}
    end
  end

  defp fetch_kind(attrs) do
    case attrs[:kind] do
      nil -> {:error, :missing_kind}
      kind when kind in @kinds -> {:ok, kind}
      other -> {:error, {:unknown_kind, other}}
    end
  end

  defp validate_kind_for_role(_kind, nil), do: :ok

  defp validate_kind_for_role(kind, :coordinator)
       when kind in [:task, :status, :summary, :system, :question, :answer, :escalation],
       do: :ok

  defp validate_kind_for_role(kind, :verifier)
       when kind in [:verify, :status, :search, :question, :critique, :answer],
       do: :ok

  defp validate_kind_for_role(kind, :worker)
       when kind in [
              :proposal,
              :answer,
              :critique,
              :question,
              :status,
              :search,
              :artifact_ref,
              :vote,
              :escalation
            ],
       do: :ok

  defp validate_kind_for_role(kind, :human)
       when kind in [:question, :answer, :critique, :approval, :status],
       do: :ok

  defp validate_kind_for_role(kind, role), do: {:error, {:disallowed_kind, kind, role}}

  defp fetch_body(attrs) do
    body = attrs[:body]

    cond do
      not is_binary(body) -> {:error, :missing_body}
      String.trim(body) == "" -> {:error, :empty_body}
      String.length(body) > @max_body -> {:error, :body_too_long}
      true -> {:ok, body}
    end
  end

  # Identity is runtime-stamped. A payload that tries to set it is rejected
  # rather than silently overridden, so the attempt is visible in logs/tests.
  defp reject_sender(attrs) do
    if Map.has_key?(attrs, :sender_key) or Map.has_key?(attrs, :sender_name) do
      {:error, :sender_spoofing}
    else
      :ok
    end
  end

  defp validate_capabilities(attrs) do
    case attrs[:capabilities] do
      nil -> :ok
      [] -> :ok
      _ -> {:error, :capabilities_not_supported}
    end
  end

  defp recipients(attrs, body, roster) do
    explicit = normalize_keys(attrs[:to] || attrs[:recipients] || [])
    mentioned = Apiary.Board.Mentions.parse(body)
    keys = Enum.uniq(explicit ++ mentioned)
    known = Enum.filter(keys, &Map.has_key?(roster, &1))
    explicit_known = Enum.filter(explicit, &Map.has_key?(roster, &1))
    unknown = Enum.reject(keys, &Map.has_key?(roster, &1))
    {:ok, known, explicit_known, unknown}
  end

  defp normalize_keys(list) when is_list(list) do
    list
    |> Enum.flat_map(fn
      b when is_binary(b) -> [b]
      a when is_atom(a) and not is_nil(a) -> [Atom.to_string(a)]
      _ -> []
    end)
    |> Enum.map(&String.trim_leading(&1, "@"))
    |> Enum.map(&String.downcase/1)
    |> Enum.reject(&(&1 in ["all", "group", "board", ""]))
  end

  defp normalize_keys(_), do: []

  @doc "Derived taint is the max of inputs; a message cannot launder it away."
  @spec derive_taint([taint() | term()]) :: taint()
  def derive_taint(taints) do
    cond do
      Enum.any?(taints, &(&1 == :untrusted)) -> :untrusted
      Enum.any?(taints, &(&1 == :derived)) -> :derived
      true -> :trusted
    end
  end
end
