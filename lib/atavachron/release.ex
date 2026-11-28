defmodule Atavachron.Release do
  @moduledoc """
  Setup run against the release by the deploy, before the service starts:
  `bin/atavachron eval "Atavachron.Release.setup()"`. The release runs with
  Erlang distribution off (RELEASE_DISTRIBUTION=none), so there's no remote
  shell to connect to; this is how the deploy reaches the database instead.
  """
  @app :atavachron

  # The workers the harness may lease, with the baseline each was checked
  # against. Change this list when a worker or its baseline changes.
  @workers [
    {"atavachron-worker-a", "atavachron baseline flyctl 3c7f64a sealed",
     "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"},
    {"atavachron-worker-b", "atavachron baseline flyctl 3c7f64a sealed",
     "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"}
  ]

  @doc "Runs migrations and registers the known workers. Safe to run on every deploy."
  def setup do
    Application.ensure_loaded(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          Ecto.Migrator.run(repo, :up, all: true)

          for {name, baseline, sha} <- @workers do
            {:ok, worker} = Atavachron.Workers.register(name, baseline, sha)

            IO.puts(
              "worker #{worker.name}: #{worker.status}, baseline #{inspect(worker.baseline_comment)}"
            )
          end
        end)
    end

    :ok
  end
end
