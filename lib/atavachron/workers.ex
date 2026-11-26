defmodule Atavachron.Workers do
  @moduledoc "The worker Sprites the harness may use: rows in the workers table."
  import Ecto.Query

  alias Atavachron.Records.Worker
  alias Atavachron.Repo

  @doc "Names of workers marked ready, in name order."
  def ready_names do
    Repo.all(from w in Worker, where: w.status == "ready", order_by: w.name, select: w.name)
  end

  def get!(name), do: Repo.get_by!(Worker, name: name)

  @doc "Adds a worker, or updates its baseline. Safe to run twice."
  def register(name, baseline_comment, upstream_sha, known_failures \\ []) do
    attrs = %{
      name: name,
      baseline_comment: baseline_comment,
      upstream_sha: upstream_sha,
      known_failures: known_failures,
      status: "ready"
    }

    case Repo.get_by(Worker, name: name) do
      nil -> %Worker{} |> Worker.changeset(attrs) |> Repo.insert()
      worker -> worker |> Worker.changeset(attrs) |> Repo.update()
    end
  end
end
