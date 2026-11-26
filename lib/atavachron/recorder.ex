defmodule Atavachron.Recorder do
  @moduledoc """
  Writes what the controller decides to the attempts table: kills, timeouts,
  crashes and final failures. An attempt records its own start and finish,
  but it can't record its own death.
  """
  use GenServer
  import Ecto.Query

  alias Atavachron.Records.Attempt
  alias Atavachron.Repo

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    :ok = Phoenix.PubSub.subscribe(Atavachron.PubSub, Keyword.get(opts, :topic, "admission"))
    {:ok, %{}}
  end

  @impl true
  def handle_info({:admission, event}, s) do
    record(event)
    {:noreply, s}
  end

  defp record({:killed, {run_id, label}}), do: close(run_id, label, "killed", nil)
  defp record({:timed_out, {run_id, label}}), do: close(run_id, label, "timed_out", nil)

  defp record({:retrying, {run_id, label}, _next_try, why}),
    do: close(run_id, label, "failed", why)

  defp record({:failed, {run_id, label}, why}), do: close(run_id, label, "failed", why)
  defp record(_other), do: :ok

  # Closes the attempt's try if it's still marked running: it died before it
  # could record its own end. Rows the attempt closed itself are left alone.
  defp close(run_id, label, state, why) do
    now = DateTime.utc_now()

    from(a in Attempt, where: a.run_id == ^run_id and a.label == ^label and a.state == "running")
    |> Repo.update_all(set: [state: state, error: why, finished_at: now, updated_at: now])
  end
end
