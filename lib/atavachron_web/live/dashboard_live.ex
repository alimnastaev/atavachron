defmodule AtavachronWeb.DashboardLive do
  @moduledoc """
  The demo surface: intake, runs and their review, workers, the concurrency
  slider, live attempts, chaos and kill. Every action goes through the
  harness's own API (Settings, Admission, Runs, Gate); the page only displays
  and asks. Issue text, attempt output, tests and diffs are untrusted text, so
  they are only ever shown escaped.
  """
  use AtavachronWeb, :live_view

  import Ecto.Query

  alias Atavachron.{Admission, Gate, Issues, Repo, Runs, Settings, Triage}
  alias Atavachron.Records.{Attempt, Run}

  @events_shown 30
  @attempts_shown 20
  @runs_shown 10
  @issues "https://github.com/superfly/flyctl/issues/"
  @down %{limit: nil, running: [], queued: [], workers: [], busy: []}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Atavachron.PubSub, "admission")

    {:ok,
     socket
     |> assign(
       page_title: "Harness",
       triage: nil,
       events: [],
       issue_ref: "",
       issue: nil,
       intake_error: nil
     )
     |> refresh()}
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
         true <- label in ~w(A B C R V),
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

  # Intake: what the browser sends only picks which flyctl issue to fetch. The
  # issue a person previewed lives in the assigns, on the server, and the run
  # takes exactly that, never anything from the browser and never a re-fetch.
  def handle_event("preview_issue", %{"ref" => ref}, socket) do
    socket = assign(socket, issue_ref: String.slice(ref, 0, 200))

    with {:ok, number} <- Issues.parse_ref(ref),
         {:ok, issue} <- Issues.fetch(number) do
      {:noreply, assign(socket, issue: issue, intake_error: nil, triage: Triage.check(issue))}
    else
      {:error, reason} ->
        {:noreply, assign(socket, issue: nil, intake_error: intake_error(reason))}
    end
  end

  def handle_event("run_issue", _params, %{assigns: %{issue: nil}} = socket),
    do: {:noreply, put_flash(socket, :error, "Preview an issue first.")}

  def handle_event("run_issue", _params, %{assigns: %{triage: %{block: block}}} = socket)
      when is_binary(block),
      do: {:noreply, put_flash(socket, :error, block)}

  # A run starts at the reproduction gate: Claude writes a failing test first.
  def handle_event("run_issue", _params, %{assigns: %{issue: issue}} = socket) do
    {:ok, run} = Gate.start(issue, checks: Triage.to_record(socket.assigns.triage))

    {:noreply,
     socket
     |> assign(issue: nil, issue_ref: "")
     |> info(
       "Started run #{run.id}: Claude writes a test for flyctl ##{issue.number} first, capped at $1."
     )
     |> refresh()}
  rescue
    Ecto.NoResultsError -> {:noreply, put_flash(socket, :error, "No worker is registered.")}
  catch
    :exit, _down -> {:noreply, put_flash(socket, :error, "The harness isn't running.")}
  end

  # A person decides on the gate's test. Only a run waiting for review moves.
  def handle_event("reject", %{"run" => run}, socket) do
    with {run_id, ""} <- Integer.parse(run),
         {:ok, _state} <- Gate.reject(run_id) do
      {:noreply,
       socket |> info("Rejected the test: run #{run_id} ends as cannot reproduce.") |> refresh()}
    else
      _not_in_review ->
        {:noreply, put_flash(socket, :error, "That run isn't waiting for review.")}
    end
  end

  # Confirmations disappear after a few seconds; errors stay until closed.
  @info_ms 4_000

  defp info(socket, message) do
    ref = make_ref()
    Process.send_after(self(), {:clear_info, ref}, @info_ms)
    socket |> put_flash(:info, message) |> assign(info_ref: ref)
  end

  defp intake_error(:not_a_flyctl_issue),
    do: "Enter a flyctl issue number, like 5491, or its github.com/superfly/flyctl/issues URL."

  defp intake_error(:not_found), do: "GitHub has no flyctl issue with that number."

  defp intake_error({:http, status}) when status in [403, 429],
    do: "GitHub refused the request (HTTP #{status}), probably its rate limit. Try again later."

  defp intake_error({:http, status}), do: "GitHub answered HTTP #{status}. Try again later."
  defp intake_error(reason) when is_binary(reason), do: "Couldn't reach GitHub. Try again later."

  defp intake_error(reason) when is_atom(reason),
    do: "Intake refused this issue: #{String.replace(Atom.to_string(reason), "_", " ")}."

  defp refresh(socket) do
    assign(socket,
      snapshot: harness(&Admission.snapshot/0, @down),
      limit: harness(&Settings.limit/0, nil),
      attempts: recent_attempts(),
      runs: recent_runs()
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

  defp recent_runs, do: Repo.all(from r in Run, order_by: [desc: r.id], limit: @runs_shown)

  defp issue_link(number), do: @issues <> Integer.to_string(number)

  # Where a run is, in words. A reproducing run with a test on record is in V.
  defp run_label(%{state: "reproducing", repro: %{"test" => _}}), do: "verifying the test"
  defp run_label(%{state: "reproducing"}), do: "writing a test"
  defp run_label(%{state: "repro_review"}), do: "waiting for you"
  defp run_label(%{state: state}), do: String.replace(state, "_", " ")

  defp run_class(state) when state in ~w(reproducing attempting judging), do: "badge-info"
  defp run_class(state) when state in ~w(repro_review fix_review), do: "badge-warning"
  defp run_class("pr_drafted"), do: "badge-success"
  defp run_class("failed"), do: "badge-error"
  defp run_class(_ended), do: "badge-ghost"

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
              An issue in, a test that proves the bug, three sandboxed fixes, one winner on evidence.
            </p>
          </div>
          <span :if={is_nil(@limit)} class="badge badge-error">harness down</span>
        </header>

        <section id="intake" class="card bg-base-200">
          <div class="card-body gap-3 p-5">
            <h2 class="card-title text-base">Run on a flyctl issue</h2>
            <form id="intake-form" phx-submit="preview_issue" class="flex gap-2">
              <input
                type="text"
                name="ref"
                value={@issue_ref}
                placeholder="5491, or the issue's github.com address"
                maxlength="200"
                autocomplete="off"
                class="input input-sm grow font-mono"
              />
              <button
                type="submit"
                class="btn btn-sm btn-soft btn-primary"
                phx-disable-with="Fetching..."
              >
                <.icon name="hero-magnifying-glass" class="size-4" /> Preview
              </button>
            </form>
            <p :if={@intake_error} class="text-sm text-error font-medium">{@intake_error}</p>
            <p :if={is_nil(@issue) and is_nil(@intake_error)} class="text-xs opacity-70">
              Only a real, open flyctl issue gets in: the harness fetches GitHub's copy and checks it, you read it here, and exactly this text is what Claude sees.
            </p>

            <div :if={@issue} id="issue-preview" class="space-y-3">
              <div class="flex flex-wrap items-baseline justify-between gap-2">
                <h3 class="font-semibold">
                  <a href={@issue.url} target="_blank" rel="noopener noreferrer" class="link">#{@issue.number}</a>
                  {@issue.title}
                </h3>
                <span class="text-xs font-mono opacity-70">
                  updated {@issue.updated_at} · sha256 {String.slice(@issue.sha256, 0, 12)}
                </span>
              </div>
              <div class="text-xs">
                <p class="font-medium">Removed before any model sees it:</p>
                <ul class="list-disc pl-5 opacity-80">
                  <li :for={h <- @issue.hidden}>{h}</li>
                  <li :if={@issue.hidden == []}>nothing</li>
                </ul>
              </div>
              <details open>
                <summary class="text-xs cursor-pointer opacity-70">
                  Body, exactly as Claude will see it (untrusted text)
                </summary>
                <pre
                  id="issue-body"
                  class="text-xs whitespace-pre-wrap bg-base-100 p-2 mt-1 max-h-80 overflow-y-auto"
                >{@issue.body}</pre>
              </details>
              <div id="triage" class="text-xs space-y-1">
                <p class="font-medium">Pull requests that reference this issue:</p>
                <ul :if={@triage.prs != []} class="list-disc pl-5">
                  <li :for={pr <- @triage.prs}>
                    <a href={pr.url} target="_blank" rel="noopener noreferrer" class="link">#{pr.number}</a>
                    {pr.title} <span class="opacity-70">({pr.state})</span>
                  </li>
                </ul>
                <p :if={@triage.prs == [] and is_nil(@triage.block)} class="opacity-80">none</p>
                <p :if={@triage.block} class="text-error font-medium">{@triage.block}</p>
                <p
                  :if={is_list(@triage.missing) and @triage.missing != []}
                  class="text-warning font-medium"
                >
                  Names files that aren't in flyctl at {@triage.baseline}: {Enum.join(
                    @triage.missing,
                    ", "
                  )}. The report may be inaccurate; read it closely.
                </p>
                <p :if={@triage.missing == :unknown} class="opacity-70">
                  Couldn't read flyctl's file list, so the files it names weren't checked.
                </p>
              </div>
              <div :if={@triage.jev.status == :ok} id="jev" class="text-xs space-y-1">
                <p>
                  <span class="font-medium">Jev ({@triage.jev.model}):</span> {@triage.jev.summary}
                </p>
                <p>
                  Recommendation:
                  <span class={["badge badge-sm", @triage.jev.badge]}>{@triage.jev.recommendation}</span>
                  <span class="opacity-70">advice only; you decide.</span>
                </p>
                <p :for={flag <- @triage.jev.flags} class="text-warning font-medium">{flag}</p>
              </div>
              <p :if={@triage.jev.status == :unavailable} class="text-xs opacity-70">
                Jev is unavailable ({@triage.jev.reason}), so there's no triage advice. You decide.
              </p>
              <div class="flex items-center gap-3">
                <button
                  phx-click="run_issue"
                  phx-disable-with="Starting..."
                  class="btn btn-sm btn-primary"
                  disabled={is_nil(@limit) or not is_nil(@triage.block)}
                >
                  <.icon name="hero-play" class="size-4" /> Reproduce
                  <span class="text-xs font-normal opacity-70">≤ $1</span>
                </button>
                <p class="text-xs opacity-70">
                  First, Claude writes one failing test on a sandboxed worker; code then runs it 3 times on a clean copy. You review the test before any fix. Nothing is posted anywhere.
                </p>
              </div>
            </div>
          </div>
        </section>

        <section id="runs">
          <h2 class="font-medium mb-2">Runs</h2>
          <div
            :for={run <- @runs}
            id={"run-#{run.id}"}
            class="border-b border-base-300 py-2 space-y-2"
          >
            <div class="flex flex-wrap items-center gap-3 text-sm">
              <span class="font-mono">run {run.id}</span>
              <a
                :if={run.issue_number > 0}
                href={issue_link(run.issue_number)}
                target="_blank"
                rel="noopener noreferrer"
                class="link font-mono"
              >
                #{run.issue_number}
              </a>
              <span class="truncate max-w-md">{run.issue_title}</span>
              <span class={["badge badge-sm", run_class(run.state)]}>{run_label(run)}</span>
              <span :if={run.error} class="text-xs opacity-80">{run.error}</span>
            </div>

            <div :if={run.state == "repro_review"} id={"review-#{run.id}"} class="card bg-base-200">
              <div class="card-body gap-3 p-4">
                <h3 class="font-semibold text-sm">Does this test show the bug in the issue?</h3>
                <p class="text-xs opacity-80">
                  Claude wrote <span class="font-mono">{run.repro["test"]}</span>
                  in <span class="font-mono">{run.repro["package"]}</span>. Code applied it to a clean copy of flyctl and ran it 3 times: it failed on an assertion every time. Approve only if it checks what the issue reports.
                </p>
                <details open>
                  <summary class="text-xs cursor-pointer opacity-70">
                    The failure (untrusted text)
                  </summary>
                  <pre class="text-xs whitespace-pre-wrap bg-base-100 p-2 mt-1 max-h-60 overflow-y-auto">{run.repro["failure"]}</pre>
                </details>
                <details open>
                  <summary class="text-xs cursor-pointer opacity-70">
                    The test (untrusted text)
                  </summary>
                  <pre class="text-xs bg-base-100 p-2 mt-1 max-h-96 overflow-auto">{run.repro["diff"]}</pre>
                </details>
                <div class="flex flex-wrap items-center gap-3">
                  <button class="btn btn-sm btn-primary" disabled>
                    <.icon name="hero-check" class="size-4" /> Approve
                  </button>
                  <button
                    phx-click="reject"
                    phx-value-run={run.id}
                    phx-disable-with="Rejecting..."
                    class="btn btn-sm btn-outline btn-error"
                  >
                    <.icon name="hero-x-mark" class="size-4" /> Reject
                  </button>
                  <p class="text-xs opacity-70">
                    Approve will start three fix attempts that must pass this test (next step). Reject ends the run as cannot reproduce.
                  </p>
                </div>
              </div>
            </div>

            <details
              :if={run.state != "repro_review" and is_binary(run.repro["diff"])}
              class="text-xs"
            >
              <summary class="cursor-pointer opacity-70">the test and its output</summary>
              <pre :if={run.repro["failure"]} class="whitespace-pre-wrap mt-1">{run.repro["failure"]}</pre>
              <pre class="bg-base-200 p-2 overflow-x-auto mt-1">{run.repro["diff"]}</pre>
            </details>
          </div>
          <p :if={@runs == []} class="text-sm opacity-70">No runs yet.</p>
        </section>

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
