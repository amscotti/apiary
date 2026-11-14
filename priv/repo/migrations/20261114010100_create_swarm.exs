defmodule Apiary.Repo.Migrations.CreateSwarm do
  use Ecto.Migration

  def change do
    create table(:runs) do
      add :public_id, :string, null: false
      add :prompt, :text, null: false
      add :title, :string
      add :status, :string, null: false, default: "planning"
      add :mode, :string, null: false, default: "live"
      add :model, :string, null: false
      add :tokens_in, :integer, null: false, default: 0
      add :tokens_out, :integer, null: false, default: 0
      add :message_count, :integer, null: false, default: 0
      add :error, :text
      add :meta, :map, null: false, default: %{}
      add :completed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:runs, [:public_id])

    create table(:agents) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :key, :string, null: false
      add :name, :string, null: false
      add :role, :string, null: false, default: "worker"
      add :model, :string
      add :color, :string
      add :status, :string, null: false, default: "queued"
      add :current_activity, :string
      add :cursor, :integer, null: false, default: 0
      add :turns_used, :integer, null: false, default: 0
      add :tokens_in, :integer, null: false, default: 0
      add :tokens_out, :integer, null: false, default: 0
      add :searches_used, :integer, null: false, default: 0
      add :meta, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:agents, [:run_id, :key])
    create index(:agents, [:run_id, :status])

    create table(:messages) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :seq, :integer, null: false
      add :sender_key, :string, null: false
      add :sender_name, :string
      add :kind, :string, null: false, default: "status"
      add :task_key, :string
      add :in_reply_to, :integer
      add :recipients, :text, null: false, default: "[]"
      add :body, :text, null: false
      add :taint, :string, null: false, default: "trusted"
      add :tokens_in, :integer, null: false, default: 0
      add :tokens_out, :integer, null: false, default: 0
      add :meta, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:messages, [:run_id, :seq])
    create index(:messages, [:run_id, :inserted_at])

    create table(:tasks) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :key, :string, null: false
      add :title, :string, null: false
      add :brief, :text
      add :owns, :text, null: false, default: "[]"
      add :must_not_touch, :text, null: false, default: "[]"
      add :done_criteria, :text
      add :status, :string, null: false, default: "pending"
      add :assignee_key, :string
      add :depends_on, :text, null: false, default: "[]"
      add :verify_attempts, :integer, null: false, default: 0
      add :result_seq, :integer
      add :meta, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:tasks, [:run_id, :key])
    create index(:tasks, [:run_id, :status])

    create table(:checkpoints) do
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :cursor, :integer, null: false, default: 0
      add :turns_used, :integer, null: false, default: 0
      add :state, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:checkpoints, [:agent_id])
  end
end
