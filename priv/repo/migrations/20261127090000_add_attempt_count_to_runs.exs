defmodule Atavachron.Repo.Migrations.AddAttemptCountToRuns do
  use Ecto.Migration

  # How many attempts (A, B, C) a run expects; a run settles only when all of
  # them have a final result. Existing runs had one attempt each.
  def change do
    alter table(:runs) do
      add :attempt_count, :integer, null: false, default: 1
    end
  end
end
