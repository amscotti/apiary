defmodule Apiary.Runs.Message do
  use Ecto.Schema
  import Ecto.Changeset

  @kinds [
    :task,
    :question,
    :answer,
    :proposal,
    :critique,
    :artifact_ref,
    :vote,
    :status,
    :escalation,
    :approval,
    :verify,
    :summary,
    :search,
    :system
  ]

  schema "messages" do
    field :seq, :integer
    field :sender_key, :string
    field :sender_name, :string
    field :kind, Ecto.Enum, values: @kinds, default: :status
    field :task_key, :string
    field :in_reply_to, :integer
    field :recipients, Apiary.Ecto.StringList, default: []
    field :body, :string
    field :taint, Ecto.Enum, values: [:trusted, :untrusted, :derived], default: :trusted
    field :tokens_in, :integer, default: 0
    field :tokens_out, :integer, default: 0
    field :meta, :map, default: %{}

    belongs_to :run, Apiary.Runs.Run

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def kinds, do: @kinds

  def changeset(message, attrs) do
    message
    |> cast(attrs, [
      :seq,
      :sender_key,
      :sender_name,
      :kind,
      :task_key,
      :in_reply_to,
      :recipients,
      :body,
      :taint,
      :tokens_in,
      :tokens_out,
      :meta,
      :run_id
    ])
    |> validate_required([:seq, :sender_key, :kind, :body, :run_id])
    |> validate_length(:body, max: 12_000)
    |> unique_constraint([:run_id, :seq])
  end
end
