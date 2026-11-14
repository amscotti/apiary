defmodule Apiary.Runs.Task do
  use Ecto.Schema
  import Ecto.Changeset

  @statuses [:pending, :ready, :running, :awaiting_verify, :done, :blocked, :failed]

  schema "tasks" do
    field :key, :string
    field :title, :string
    field :brief, :string
    field :owns, Apiary.Ecto.StringList, default: []
    field :must_not_touch, Apiary.Ecto.StringList, default: []
    field :done_criteria, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :assignee_key, :string
    field :depends_on, Apiary.Ecto.StringList, default: []
    field :verify_attempts, :integer, default: 0
    field :result_seq, :integer
    field :meta, :map, default: %{}

    belongs_to :run, Apiary.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses

  def changeset(task, attrs) do
    task
    |> cast(attrs, [
      :key,
      :title,
      :brief,
      :owns,
      :must_not_touch,
      :done_criteria,
      :status,
      :assignee_key,
      :depends_on,
      :verify_attempts,
      :result_seq,
      :meta,
      :run_id
    ])
    |> validate_required([:key, :title, :run_id])
    |> validate_format(:key, ~r/^[a-z][a-z0-9-]{1,23}$/)
    |> unique_constraint([:run_id, :key])
  end
end
