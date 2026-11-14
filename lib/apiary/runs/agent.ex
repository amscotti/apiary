defmodule Apiary.Runs.Agent do
  use Ecto.Schema
  import Ecto.Changeset

  @statuses [:queued, :thinking, :working, :waiting, :done, :failed, :stopped]
  @roles [:coordinator, :worker, :verifier, :monitor, :human]

  schema "agents" do
    field :key, :string
    field :name, :string
    field :role, Ecto.Enum, values: @roles, default: :worker
    field :model, :string
    field :color, :string
    field :status, Ecto.Enum, values: @statuses, default: :queued
    field :current_activity, :string
    field :cursor, :integer, default: 0
    field :turns_used, :integer, default: 0
    field :tokens_in, :integer, default: 0
    field :tokens_out, :integer, default: 0
    field :searches_used, :integer, default: 0
    field :meta, :map, default: %{}

    belongs_to :run, Apiary.Runs.Run

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses
  def roles, do: @roles

  def changeset(agent, attrs) do
    agent
    |> cast(attrs, [
      :key,
      :name,
      :role,
      :model,
      :color,
      :status,
      :current_activity,
      :cursor,
      :turns_used,
      :tokens_in,
      :tokens_out,
      :searches_used,
      :meta,
      :run_id
    ])
    |> validate_required([:key, :name, :role, :run_id])
    |> validate_format(:key, ~r/^[a-z][a-z0-9-]{1,23}$/)
    |> unique_constraint([:run_id, :key])
  end
end
