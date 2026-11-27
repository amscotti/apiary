defmodule Apiary.Runs.Run do
  use Ecto.Schema
  import Ecto.Changeset

  @statuses [:planning, :running, :complete, :failed, :capped, :stopped]
  @modes [:live, :demo]

  schema "runs" do
    field :public_id, :string
    field :prompt, :string
    field :title, :string
    field :status, Ecto.Enum, values: @statuses, default: :planning
    field :mode, Ecto.Enum, values: @modes, default: :live
    field :model, :string
    field :tokens_in, :integer, default: 0
    field :tokens_out, :integer, default: 0
    field :message_count, :integer, default: 0
    field :error, :string
    field :meta, :map, default: %{}
    field :completed_at, :utc_datetime_usec

    has_many :agents, Apiary.Runs.Agent
    has_many :messages, Apiary.Runs.Message
    has_many :tasks, Apiary.Runs.Task

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses
  def modes, do: @modes

  def changeset(run, attrs) do
    run
    |> cast(attrs, [:public_id, :prompt, :title, :status, :mode, :model, :error, :meta])
    |> validate_required([:public_id, :prompt, :model])
    |> validate_length(:prompt, max: 20_000)
    |> unique_constraint(:public_id)
  end

  def status_changeset(run, status, attrs \\ %{}) do
    run
    |> cast(Map.put(attrs, :status, status), [:status, :error, :meta, :completed_at])
    |> maybe_complete()
  end

  defp maybe_complete(changeset) do
    case get_change(changeset, :status) do
      status when status in [:complete, :failed, :capped, :stopped] ->
        put_change(changeset, :completed_at, DateTime.utc_now())

      :running ->
        put_change(changeset, :completed_at, nil)

      _ ->
        changeset
    end
  end
end
