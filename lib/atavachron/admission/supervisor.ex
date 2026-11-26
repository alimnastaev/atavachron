defmodule Atavachron.Admission.Supervisor do
  @moduledoc """
  The controller, the attempts it runs and the cleanings it starts, restarted
  together (`one_for_all`): if the controller dies, its attempts and cleanings
  die with it (and the attempts' relays kill their remote commands), so nothing
  ever runs unmonitored.
  """
  use Supervisor

  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :sup_name, __MODULE__))
  end

  @impl true
  def init(opts) do
    attempt_sup = Keyword.get(opts, :attempt_sup, Atavachron.AttemptSupervisor)
    clean_sup = Keyword.get(opts, :clean_sup, Atavachron.CleaningSupervisor)

    admission_opts =
      opts |> Keyword.put(:attempt_sup, attempt_sup) |> Keyword.put(:clean_sup, clean_sup)

    children = [
      {DynamicSupervisor, name: attempt_sup, strategy: :one_for_one},
      {Task.Supervisor, name: clean_sup},
      {Atavachron.Admission, admission_opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
