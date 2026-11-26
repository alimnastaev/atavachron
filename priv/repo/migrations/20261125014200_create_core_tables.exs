defmodule Atavachron.Repo.Migrations.CreateCoreTables do
  use Ecto.Migration

  def change do
    create table(:workers) do
      add :name, :string, null: false
      add :baseline_comment, :string, null: false
      add :upstream_sha, :string, null: false
      add :known_failures, {:array, :string}, null: false
      add :status, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:workers, [:name])

    create table(:runs) do
      add :issue_number, :integer, null: false
      add :issue_title, :string, null: false
      add :issue_url, :string, null: false
      add :upstream_sha, :string, null: false
      add :state, :string, null: false
      add :triage, :map, null: false
      add :repro, :map, null: false
      add :winner_label, :string
      add :pr_url, :string
      add :error, :text

      timestamps(type: :utc_datetime_usec)
    end

    create index(:runs, [:issue_number])

    create table(:attempts) do
      add :run_id, references(:runs, on_delete: :delete_all), null: false
      add :worker_id, references(:workers), null: false
      add :label, :string, null: false
      add :try_number, :integer, null: false
      add :state, :string, null: false
      add :diff, :text
      add :stripped, {:array, :string}, null: false
      add :evidence, :map, null: false
      add :output_tail, :text
      add :error, :text
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:attempts, [:run_id])
    create unique_index(:attempts, [:run_id, :label, :try_number])

    create table(:settings) do
      add :concurrency_limit, :integer, null: false

      timestamps(type: :utc_datetime_usec)
    end
  end
end
