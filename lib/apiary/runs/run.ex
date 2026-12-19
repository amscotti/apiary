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

  def active_seconds(run, now \\ DateTime.utc_now()) do
    total = DateTime.diff(run.completed_at || now, run.inserted_at, :microsecond)
    idle = (run.meta || %{})["idle_us"] || 0
    div(max(0, total - idle), 1_000_000)
  end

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
        changeset = put_change(changeset, :completed_at, nil)

        if completed = changeset.data.completed_at do
          idle = max(0, DateTime.diff(DateTime.utc_now(), completed, :microsecond))
          meta = Map.update(get_field(changeset, :meta) || %{}, "idle_us", idle, &(&1 + idle))
          put_change(changeset, :meta, meta)
        else
          changeset
        end

      _ ->
        changeset
    end
  end
end
