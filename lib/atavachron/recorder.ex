defmodule Atavachron.Recorder do
  @moduledoc """
  Writes what the controller decides to the attempts table: kills, timeouts,
  crashes and final failures. An attempt records its own start and finish,
  but it can't record its own death.

  After an attempt's final event it also moves the run on, but only when the
  controller holds nothing more for that run: a failed try may be about to
  retry, and other attempts may still be queued or running. A run in the
  reproduction gate moves through `Gate.advance/3`, which can queue V; any other
  run settles with `Runs.settle/2`.
  """
  use GenServer
  import Ecto.Query

  alias Atavachron.Records.Attempt
  alias Atavachron.{Admission, Gate, Repo, Runs}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    :ok = Phoenix.PubSub.subscribe(Atavachron.PubSub, Keyword.get(opts, :topic, "admission"))

    {:ok,
     %{
       pending: Keyword.get(opts, :pending, &controller_pending/1),
       enqueue: Keyword.get(opts, :enqueue, &Admission.enqueue/1)
     }}
  end

  @impl true
  def handle_info({:admission, event}, s) do
    record(event)
    settle(event, s)
    {:noreply, s}
  end

  defp record({:killed, {run_id, label}}), do: close(run_id, label, "killed", nil)
  defp record({:timed_out, {run_id, label}}), do: close(run_id, label, "timed_out", nil)

  defp record({:retrying, {run_id, label}, _next_try, why}),
    do: close(run_id, label, "failed", why)

  defp record({:failed, {run_id, label}, why}), do: close(run_id, label, "failed", why)
  defp record(_other), do: :ok

  # Final events only. :retrying isn't one: that try comes back.
  defp settle({final, {run_id, _label}}, s) when final in [:finished, :killed, :timed_out],
    do: settle_run(run_id, s)

  defp settle({:failed, {run_id, _label}, _why}, s), do: settle_run(run_id, s)
  defp settle(_other, _s), do: :ok

  defp settle_run(run_id, s) do
    case s.pending.(run_id) do
      {:ok, pending} -> advance(run_id, pending, s.enqueue)
      :unknown -> :ok
    end
  end

  # The gate first: it leaves any run that isn't reproducing unchanged.
  defp advance(run_id, pending, enqueue) do
    case Gate.advance(run_id, pending, enqueue) do
      :unchanged -> Runs.settle(run_id, pending)
      moved -> moved
    end
  end

  # What the controller still holds for this run, queued or running. If it's
  # down, nothing settles now; boot recovery settles the run later.
  defp controller_pending(run_id) do
    snapshot = Admission.snapshot()
    running = for %{id: {^run_id, label}} <- snapshot.running, do: label
    queued = for {^run_id, label} <- snapshot.queued, do: label
    {:ok, running ++ queued}
  catch
    :exit, _down -> :unknown
  end

  # Closes the attempt's try if it's still marked running: it died before it
  # could record its own end. Rows the attempt closed itself are left alone.
  defp close(run_id, label, state, why) do
    now = DateTime.utc_now()

    from(a in Attempt, where: a.run_id == ^run_id and a.label == ^label and a.state == "running")
    |> Repo.update_all(set: [state: state, error: why, finished_at: now, updated_at: now])
  end
end
