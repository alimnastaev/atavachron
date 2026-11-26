defmodule AtavachronWeb.DashboardLive do
  @moduledoc """
  The demo surface: workers, the concurrency slider, live attempts, chaos and
  kill. Every action goes through the harness's own API (Settings, Admission,
  Runs); the page only displays and asks. Attempt output and diffs are
  untrusted text, so they are only ever shown escaped.
  """
  use AtavachronWeb, :live_view

  import Ecto.Query

  alias Atavachron.{Admission, Repo, Runs, Settings}
  alias Atavachron.Records.Attempt

  @events_shown 30
  @attempts_shown 20
  @down %{limit: nil, running: [], queued: [], workers: [], busy: []}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Atavachron.PubSub, "admission")
    {:ok, socket |> assign(page_title: "Harness", events: []) |> refresh()}
  end

  @impl true
  def handle_info({:admission, event}, socket) do
    # The Recorder writes kills and timeouts just after the event: look again shortly.
    Process.send_after(self(), :refresh, 500)
    events = Enum.take([{DateTime.utc_now(), event} | socket.assigns.events], @events_shown)
    {:noreply, socket |> assign(events: events) |> refresh()}
  end

  def handle_info(:refresh, socket), do: {:noreply, refresh(socket)}

  def handle_info({:clear_info, ref}, %{assigns: %{info_ref: ref}} = socket),
    do: {:noreply, clear_flash(socket, :info)}

  def handle_info({:clear_info, _older}, socket), do: {:noreply, socket}

  @impl true
  def handle_event("set_limit", %{"limit" => limit}, socket) do
    with {n, ""} <- Integer.parse(limit), :ok <- Settings.set_limit(n) do
      {:noreply, refresh(socket)}
    else
      _invalid ->
        {:noreply, put_flash(socket, :error, "The limit is a whole number from 0 to 3.")}
    end
  catch
    :exit, _down -> {:noreply, put_flash(socket, :error, "The harness isn't running.")}
  end

  def handle_event("chaos", _params, socket) do
    message =
      case Admission.chaos() do
        {:ok, {run_id, label}} ->
          "Chaos killed attempt #{label} of run #{run_id}. The controller will retry it."

        {:error, :nothing_running} ->
          "Nothing is running."
      end

    {:noreply, info(socket, message)}
  catch
    :exit, _down -> {:noreply, put_flash(socket, :error, "The harness isn't running.")}
  end

  def handle_event("kill", %{"run" => run, "label" => label}, socket) do
    with {run_id, ""} <- Integer.parse(run),
         true <- label in ~w(A B C),
         :ok <- Admission.kill({run_id, label}) do
      {:noreply, info(socket, "Killed attempt #{label} of run #{run_id}.")}
    else
      _not_found -> {:noreply, put_flash(socket, :error, "That attempt isn't running or queued.")}
    end
  catch
    :exit, _down -> {:noreply, put_flash(socket, :error, "The harness isn't running.")}
  end

  def handle_event("smoke", %{"kind" => kind}, socket) do
    run = if kind == "claude", do: Runs.claude_smoke!(), else: Runs.smoke!()
    {:noreply, socket |> info("Queued smoke run #{run.id}.") |> refresh()}
  rescue
    Ecto.NoResultsError ->
      {:noreply, put_flash(socket, :error, "No worker is registered.")}
  catch
    :exit, _down -> {:noreply, put_flash(socket, :error, "The harness isn't running.")}
  end

  # Confirmations disappear after a few seconds; errors stay until closed.
  @info_ms 4_000

  defp info(socket, message) do
    ref = make_ref()
    Process.send_after(self(), {:clear_info, ref}, @info_ms)
    socket |> put_flash(:info, message) |> assign(info_ref: ref)
  end

  defp refresh(socket) do
    assign(socket,
      snapshot: harness(&Admission.snapshot/0, @down),
      limit: harness(&Settings.limit/0, nil),
      attempts: recent_attempts()
    )
  end

  # The harness isn't started in tests and may be restarting: show it as down.
  defp harness(fun, fallback) do
    fun.()
  catch
    :exit, _down -> fallback
  end

  defp recent_attempts do
    Repo.all(
      from a in Attempt,
        order_by: [desc: a.inserted_at],
        limit: @attempts_shown,
        preload: :worker
    )
  end

  defp cost(%{evidence: %{"fixer" => %{"cost_usd" => cost}}}) when is_number(cost),
    do: "$" <> :erlang.float_to_binary(cost / 1, decimals: 3)

  defp cost(_attempt), do: nil

  defp state_class("finished"), do: "badge-success"
  defp state_class("running"), do: "badge-info"
  defp state_class(state) when state in ~w(killed timed_out), do: "badge-warning"
  defp state_class(_failed), do: "badge-error"

  # Worker states come from the controller: clean, cleaning, dirty, busy, broken.
  defp worker_state(snapshot, name),
    do: snapshot |> Map.get(:worker_states, %{}) |> Map.get(name, :unknown) |> to_string()

  defp worker_class(snapshot, name) do
    case worker_state(snapshot, name) do
      "clean" -> "badge-success"
      "busy" -> "badge-warning"
      "broken" -> "badge-error"
      _dirty_or_cleaning -> "badge-info"
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="space-y-8">
        <header class="flex items-end justify-between gap-4">
          <div>
            <h1 class="text-2xl font-semibold">Harness</h1>
            <p class="text-sm opacity-70">
              An issue in, three sandboxed fixes, one winner on evidence.
            </p>
          </div>
          <span :if={is_nil(@limit)} class="badge badge-error">harness down</span>
        </header>

        <section class="grid gap-4 md:grid-cols-3">
          <div class="card bg-base-200">
            <div class="card-body gap-3 p-5">
              <h2 class="card-title text-base justify-between">
                Concurrency <span class="text-2xl font-semibold tabular-nums">{@limit || "-"}</span>
              </h2>
              <form id="limit-form" phx-change="set_limit">
                <input
                  type="range"
                  name="limit"
                  min="0"
                  max="3"
                  step="1"
                  value={@limit || 0}
                  class="range range-sm"
                  disabled={is_nil(@limit)}
                  phx-debounce="200"
                />
              </form>
              <div class="flex justify-between px-1 text-xs opacity-70">
                <span>0</span><span>1</span><span>2</span><span>3</span>
              </div>
              <p class="text-sm tabular-nums">
                Running {length(@snapshot.running)} · queued {length(@snapshot.queued)}
              </p>
              <ul class="text-xs opacity-70 space-y-1">
                <li>
                  <span class="font-semibold">Raise:</span>
                  queued attempts start at once, one per free worker.
                </li>
                <li>
                  <span class="font-semibold">Lower:</span>
                  nothing is stopped. Running attempts finish; new ones wait.
                </li>
                <li><span class="font-semibold">0:</span> pause. Nothing new starts.</li>
              </ul>
              <p
                :if={@limit && @limit > length(@snapshot.workers)}
                class="text-xs text-warning font-medium"
              >
                Workers: {length(@snapshot.workers)}. At most {length(@snapshot.workers)} can run at once, whatever the limit.
              </p>
            </div>
          </div>

          <div class="card bg-base-200">
            <div class="card-body gap-3 p-5">
              <h2 class="card-title text-base">Workers</h2>
              <ul class="space-y-2">
                <li :for={w <- @snapshot.workers} class="flex items-center justify-between gap-2">
                  <span class="font-mono text-sm truncate">{w}</span>
                  <span class={[
                    "badge badge-sm w-20 justify-center shrink-0",
                    worker_class(@snapshot, w)
                  ]}>
                    {worker_state(@snapshot, w)}
                  </span>
                </li>
              </ul>
              <p :if={@snapshot.workers == []} class="text-xs opacity-70">No workers.</p>
              <p :if={@snapshot.workers != []} class="text-xs opacity-70">
                After every attempt a worker is restored to its baseline (cleaning). Only clean workers take the next attempt; broken means 3 restores in a row failed.
              </p>
            </div>
          </div>

          <div class="card bg-base-200">
            <div class="card-body gap-4 p-5">
              <h2 class="card-title text-base">Actions</h2>

              <div class="space-y-2">
                <p class="text-xs font-medium uppercase tracking-wide opacity-60">Smoke test</p>
                <div class="grid grid-cols-2 gap-2">
                  <button
                    phx-click="smoke"
                    phx-value-kind="script"
                    phx-disable-with="Queuing..."
                    class="btn btn-sm btn-soft btn-primary"
                    disabled={is_nil(@limit)}
                  >
                    <.icon name="hero-command-line" class="size-4" /> Script
                    <span class="text-xs font-normal opacity-70">free</span>
                  </button>
                  <button
                    phx-click="smoke"
                    phx-value-kind="claude"
                    phx-disable-with="Queuing..."
                    class="btn btn-sm btn-soft btn-primary"
                    disabled={is_nil(@limit)}
                  >
                    <.icon name="hero-sparkles" class="size-4" /> Claude
                    <span class="text-xs font-normal opacity-70">≤ $0.30</span>
                  </button>
                </div>
              </div>

              <div class="space-y-2">
                <p class="text-xs font-medium uppercase tracking-wide opacity-60">
                  Fault injection
                </p>
                <button
                  phx-click="chaos"
                  phx-disable-with="Killing..."
                  class="btn btn-sm btn-soft btn-error w-full"
                  disabled={@snapshot.running == []}
                >
                  <.icon name="hero-bolt" class="size-4" /> Chaos: kill a random attempt
                </button>
                <p class="text-xs opacity-70">
                  {if @snapshot.running == [],
                    do: "Enabled while an attempt runs.",
                    else: "The controller will retry it."}
                </p>
              </div>
            </div>
          </div>
        </section>

        <section>
          <h2 class="font-medium mb-2">Running and queued</h2>
          <table class="table table-sm">
            <thead>
              <tr>
                <th>Run</th><th>Attempt</th><th>Try</th><th>Worker</th><th></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={r <- @snapshot.running}>
                <td>{elem(r.id, 0)}</td>
                <td>{elem(r.id, 1)}</td>
                <td>{r.try}</td>
                <td class="font-mono">{r.worker}</td>
                <td>
                  <button
                    phx-click="kill"
                    phx-value-run={elem(r.id, 0)}
                    phx-value-label={elem(r.id, 1)}
                    phx-disable-with="Killing..."
                    class="btn btn-xs btn-outline btn-error"
                  >
                    kill
                  </button>
                </td>
              </tr>
              <tr :for={id <- @snapshot.queued} class="opacity-60">
                <td>{elem(id, 0)}</td>
                <td>{elem(id, 1)}</td>
                <td>-</td>
                <td>queued</td>
                <td>
                  <button
                    phx-click="kill"
                    phx-value-run={elem(id, 0)}
                    phx-value-label={elem(id, 1)}
                    class="btn btn-xs btn-outline"
                  >
                    remove
                  </button>
                </td>
              </tr>
            </tbody>
          </table>
          <p :if={@snapshot.running == [] and @snapshot.queued == []} class="text-sm opacity-70">
            Nothing running or queued.
          </p>
        </section>

        <section>
          <h2 class="font-medium mb-2">Recent attempts</h2>
          <div :for={a <- @attempts} class="border-b border-base-300 py-2">
            <div class="grid grid-cols-[10rem_5rem_11rem_4.5rem_1fr] items-center gap-3 text-sm">
              <span class="font-mono">run {a.run_id} · {a.label} · try {a.try_number}</span>
              <span class={["badge badge-sm w-20 justify-center", state_class(a.state)]}>
                {a.state}
              </span>
              <span class="font-mono opacity-70 truncate">{a.worker && a.worker.name}</span>
              <span class="font-mono tabular-nums text-right">{cost(a)}</span>
              <span class="text-error font-semibold truncate">{a.error}</span>
            </div>
            <details :if={a.diff || a.output_tail} class="mt-1">
              <summary class="text-xs cursor-pointer opacity-70">output and diff</summary>
              <pre :if={a.output_tail} class="text-xs whitespace-pre-wrap mt-1">{a.output_tail}</pre>
              <pre :if={a.diff} class="text-xs bg-base-200 p-2 overflow-x-auto mt-1">{a.diff}</pre>
            </details>
          </div>
          <p :if={@attempts == []} class="text-sm opacity-70">No attempts yet.</p>
        </section>

        <section>
          <h2 class="font-medium mb-2">Controller events</h2>
          <ol class="text-xs font-mono space-y-1">
            <li :for={{at, event} <- @events}>
              {Calendar.strftime(at, "%H:%M:%S")} {inspect(event)}
            </li>
          </ol>
          <p :if={@events == []} class="text-sm opacity-70">Waiting for events.</p>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
