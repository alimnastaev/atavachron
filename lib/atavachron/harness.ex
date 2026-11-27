defmodule Atavachron.Harness do
  @moduledoc """
  The harness's long-lived processes: Settings in its own branch, the Recorder,
  then the admission controller with its attempts and cleanings. Not started in
  tests (`config :atavachron, start_harness: false`); tests start named copies.
  """
  use Supervisor
  import Ecto.Query

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    if Application.get_env(:atavachron, :start_harness, true) do
      close_orphans()
      Atavachron.Runs.recover_after_restart()

      children = [
        Atavachron.Settings,
        Atavachron.Recorder,
        {Atavachron.Admission.Supervisor,
         runner: Atavachron.Attempt,
         cleaner: &Atavachron.Cleaner.clean/1,
         limit: {:settings, Atavachron.Settings},
         workers: :records}
      ]

      Supervisor.init(children, strategy: :one_for_one)
    else
      :ignore
    end
  end

  # No attempt survives a harness restart, so a row still marked running is stale.
  defp close_orphans do
    from(a in Atavachron.Records.Attempt, where: a.state == "running")
    |> Atavachron.Repo.update_all(
      set: [state: "failed", error: "harness restarted", finished_at: DateTime.utc_now()]
    )
  end
end
