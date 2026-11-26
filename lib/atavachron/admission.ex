defmodule Atavachron.Admission do
  @moduledoc """
  The admission controller: the only process that decides which attempts run
  and which workers are fit to run them. It owns the concurrency limit, the
  queue, the running set and every worker's state (CLAUDE.md, "OTP and
  concurrency").

  Workers are cleaned on release, not on lease. Their states:
  dirty, cleaning, clean, busy, and broken after 3 failed cleanings in a row.
  Every worker starts dirty (at boot, after a controller restart, or when
  added) and a supervised task restores it to its baseline. Only clean workers
  are leased, so an attempt starts at once on a worker nobody has touched since
  its restore. A worker that's cleaning is never leased, so restores never
  overlap.

    * An attempt is admitted only when the limit allows it AND a worker is clean.
    * Attempts start under a DynamicSupervisor as `:temporary` children; the
      controller monitors them and owns every retry.
    * Lowering the limit drains: running attempts finish, nothing new starts.
    * A crash (or the chaos button) retries the attempt, first in line, up to
      `max_tries`. A user kill or a timeout ends it for good.
    * `limit` is a number (tests) or `{:settings, server}`; `workers` is a list
      (tests) or `:records` (the ready rows of the workers table); `cleaner`
      is the function that restores one worker.

  Events go to `notify` (PubSub topic "admission" by default): `{:queued, id}`,
  `{:running, id, try, worker}`, `{:finished, id}`, `{:retrying, id, try, why}`,
  `{:failed, id, why}`, `{:killed, id}`, `{:timed_out, id}`, `{:limit, n}`,
  `{:worker, name, state}`.
  """
  use GenServer

  @max_clean_failures 3

  @type job :: %{
          required(:id) => term(),
          optional(:timeout) => pos_integer(),
          optional(atom()) => term()
        }

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec enqueue(GenServer.server(), job()) :: :ok | {:error, :duplicate}
  def enqueue(server \\ __MODULE__, job), do: GenServer.call(server, {:enqueue, job})

  @spec set_limit(GenServer.server(), non_neg_integer()) :: :ok
  def set_limit(server \\ __MODULE__, limit), do: GenServer.call(server, {:set_limit, limit})

  @doc "Like set_limit/2, but never waits. Settings uses it, so it can't block on the controller."
  @spec cast_limit(GenServer.server(), non_neg_integer()) :: :ok
  def cast_limit(server \\ __MODULE__, limit), do: GenServer.cast(server, {:set_limit, limit})

  @doc "Replaces the worker list. New workers start dirty and are cleaned before their first lease."
  @spec put_workers(GenServer.server(), [String.t()]) :: :ok
  def put_workers(server \\ __MODULE__, workers),
    do: GenServer.call(server, {:put_workers, workers})

  @spec kill(GenServer.server(), term()) :: :ok | {:error, :not_found}
  def kill(server \\ __MODULE__, id), do: GenServer.call(server, {:kill, id})

  @doc "Kills a random running attempt the way a crash would, so it gets retried."
  @spec chaos(GenServer.server()) :: {:ok, term()} | {:error, :nothing_running}
  def chaos(server \\ __MODULE__), do: GenServer.call(server, :chaos)

  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot)

  @impl true
  def init(opts) do
    s = %{
      attempt_sup: Keyword.fetch!(opts, :attempt_sup),
      clean_sup: Keyword.fetch!(opts, :clean_sup),
      runner: Keyword.fetch!(opts, :runner),
      cleaner: Keyword.fetch!(opts, :cleaner),
      clean_backoff: Keyword.get(opts, :clean_backoff_ms, 5_000),
      notify: Keyword.get(opts, :notify, &broadcast/1),
      limit: initial_limit(Keyword.fetch!(opts, :limit)),
      max_tries: Keyword.get(opts, :max_tries, 2),
      workers: %{},
      failures: %{},
      cleaning: %{},
      queue: :queue.new(),
      running: %{}
    }

    {:ok, s, {:continue, {:add_workers, initial_workers(Keyword.fetch!(opts, :workers))}}}
  end

  @impl true
  def handle_continue({:add_workers, names}, s), do: {:noreply, add_workers(s, names)}

  @impl true
  def handle_call({:enqueue, %{id: id} = job}, _from, s) do
    if queued?(s, id) or running?(s, id) do
      {:reply, {:error, :duplicate}, s}
    else
      job = Map.put_new(job, :try, 1)
      s = notify(%{s | queue: :queue.in(job, s.queue)}, {:queued, id})
      {:reply, :ok, admit(s)}
    end
  end

  def handle_call({:set_limit, limit}, _from, s) when is_integer(limit) and limit >= 0 do
    {:reply, :ok, change_limit(s, limit)}
  end

  def handle_call({:put_workers, names}, _from, s) when is_list(names) do
    removed = Map.keys(s.workers) -- names
    s = %{s | workers: Map.drop(s.workers, removed), failures: Map.drop(s.failures, removed)}
    {:reply, :ok, admit(add_workers(s, names))}
  end

  def handle_call({:kill, id}, _from, s) do
    case Enum.find(s.running, fn {_ref, entry} -> entry.job.id == id end) do
      {ref, entry} ->
        Process.exit(entry.pid, :kill)
        {:reply, :ok, put_in(s, [:running, ref, :fate], :killed)}

      nil ->
        if queued?(s, id) do
          queue = :queue.filter(&(&1.id != id), s.queue)
          {:reply, :ok, notify(%{s | queue: queue}, {:killed, id})}
        else
          {:reply, {:error, :not_found}, s}
        end
    end
  end

  def handle_call(:chaos, _from, s) do
    case Map.values(s.running) do
      [] ->
        {:reply, {:error, :nothing_running}, s}

      entries ->
        %{pid: pid, job: job} = Enum.random(entries)
        Process.exit(pid, :chaos)
        {:reply, {:ok, job.id}, s}
    end
  end

  def handle_call(:snapshot, _from, s) do
    running =
      for {_ref, %{job: job}} <- s.running, do: %{id: job.id, try: job.try, worker: job.worker}

    {:reply,
     %{
       limit: s.limit,
       running: running,
       queued: for(job <- :queue.to_list(s.queue), do: job.id),
       workers: s.workers |> Map.keys() |> Enum.sort(),
       busy: Enum.sort(for {name, :busy} <- s.workers, do: name),
       worker_states: s.workers
     }, s}
  end

  @impl true
  def handle_cast({:set_limit, limit}, s) when is_integer(limit) and limit >= 0 do
    {:noreply, change_limit(s, limit)}
  end

  # A cleaning task finished.
  @impl true
  def handle_info({ref, result}, s) when is_reference(ref) do
    case Map.pop(s.cleaning, ref) do
      {nil, _cleaning} ->
        {:noreply, s}

      {name, cleaning} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{s | cleaning: cleaning} |> cleaned(name, result) |> admit()}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, s) do
    cond do
      # A cleaning task crashed.
      Map.has_key?(s.cleaning, ref) ->
        {name, cleaning} = Map.pop(s.cleaning, ref)
        s = cleaned(%{s | cleaning: cleaning}, name, {:error, {:crashed, reason}})
        {:noreply, admit(s)}

      # An attempt ended, however it ended: its worker is dirty now.
      Map.has_key?(s.running, ref) ->
        {entry, running} = Map.pop(s.running, ref)
        if entry.timer, do: Process.cancel_timer(entry.timer)
        s = release(%{s | running: running}, entry.job.worker)
        {:noreply, admit(settle(s, entry, reason))}

      true ->
        {:noreply, s}
    end
  end

  def handle_info({:timeout, ref}, s) do
    case s.running do
      %{^ref => entry} ->
        Process.exit(entry.pid, :kill)
        {:noreply, put_in(s, [:running, ref, :fate], :timed_out)}

      _finished ->
        {:noreply, s}
    end
  end

  # The backoff after a failed cleaning is over: try again.
  def handle_info({:clean, name}, s) do
    case s.workers do
      %{^name => :dirty} -> {:noreply, clean(s, name)}
      _other -> {:noreply, s}
    end
  end

  # Tests pass a number. The app passes {:settings, server}: reading it here
  # means a restarted controller always starts from the latest saved limit.
  defp initial_limit(limit) when is_integer(limit), do: limit
  defp initial_limit({:settings, server}), do: Atavachron.Settings.limit(server)

  defp initial_workers(workers) when is_list(workers), do: workers
  defp initial_workers(:records), do: Atavachron.Workers.ready_names()

  defp change_limit(s, limit), do: admit(notify(%{s | limit: limit}, {:limit, limit}))

  defp add_workers(s, names) do
    Enum.reduce(names, s, fn name, s ->
      cond do
        Map.has_key?(s.workers, name) ->
          s

        # Removed and added back while something still runs on it: wait for
        # that, so a worker is never cleaned twice at once or under an attempt.
        cleaning?(s, name) ->
          set_worker(s, name, :cleaning)

        leased?(s, name) ->
          set_worker(s, name, :busy)

        true ->
          s |> set_worker(name, :dirty) |> clean(name)
      end
    end)
  end

  defp cleaning?(s, name), do: name in Map.values(s.cleaning)

  defp leased?(s, name),
    do: Enum.any?(s.running, fn {_ref, entry} -> entry.job.worker == name end)

  # Cleaning runs in a task under the controller's own Task.Supervisor, which
  # sits in the same one_for_all group: if the controller dies, so does every
  # cleaning in progress.
  defp clean(s, name) do
    cleaner = s.cleaner
    task = Task.Supervisor.async_nolink(s.clean_sup, fn -> cleaner.(name) end)
    set_worker(%{s | cleaning: Map.put(s.cleaning, task.ref, name)}, name, :cleaning)
  end

  defp cleaned(s, name, result) do
    cond do
      # Removed with put_workers while it was cleaning.
      not Map.has_key?(s.workers, name) ->
        s

      result == :ok ->
        set_worker(%{s | failures: Map.delete(s.failures, name)}, name, :clean)

      true ->
        failures = Map.get(s.failures, name, 0) + 1
        s = %{s | failures: Map.put(s.failures, name, failures)}

        if failures >= @max_clean_failures do
          set_worker(s, name, :broken)
        else
          Process.send_after(self(), {:clean, name}, s.clean_backoff * failures)
          set_worker(s, name, :dirty)
        end
    end
  end

  defp release(s, name) do
    if Map.has_key?(s.workers, name), do: s |> set_worker(name, :dirty) |> clean(name), else: s
  end

  defp set_worker(s, name, state) do
    notify(%{s | workers: Map.put(s.workers, name, state)}, {:worker, name, state})
  end

  defp admit(%{running: running, limit: limit} = s) when map_size(running) < limit do
    with worker when is_binary(worker) <- free_worker(s),
         {{:value, job}, queue} <- :queue.out(s.queue) do
      admit(launch(%{s | queue: queue}, job, worker))
    else
      _no_clean_worker_or_empty_queue -> s
    end
  end

  defp admit(s), do: s

  defp free_worker(s) do
    s.workers
    |> Enum.sort()
    |> Enum.find_value(fn {name, state} -> if state == :clean, do: name end)
  end

  defp launch(s, job, worker) do
    job = Map.put(job, :worker, worker)
    spec = Supervisor.child_spec({s.runner, job}, restart: :temporary)

    case DynamicSupervisor.start_child(s.attempt_sup, spec) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        timer = job[:timeout] && Process.send_after(self(), {:timeout, ref}, job.timeout)
        entry = %{job: job, pid: pid, timer: timer, fate: nil}
        s = set_worker(%{s | running: Map.put(s.running, ref, entry)}, worker, :busy)
        notify(s, {:running, job.id, job.try, worker})

      {:error, reason} ->
        failed_try(s, job, {:start_failed, reason})
    end
  end

  defp settle(s, %{fate: :killed, job: job}, _reason), do: notify(s, {:killed, job.id})
  defp settle(s, %{fate: :timed_out, job: job}, _reason), do: notify(s, {:timed_out, job.id})
  defp settle(s, %{job: job}, :normal), do: notify(s, {:finished, job.id})
  defp settle(s, %{job: job}, reason), do: failed_try(s, job, reason)

  # Retries go to the front of the queue: the attempt was admitted once already.
  defp failed_try(s, job, reason) do
    if job.try < s.max_tries do
      retry = %{job | try: job.try + 1}

      notify(
        %{s | queue: :queue.in_r(retry, s.queue)},
        {:retrying, job.id, retry.try, why(reason)}
      )
    else
      notify(s, {:failed, job.id, why(reason)})
    end
  end

  # Short, safe text for a failure. Never inspect an arbitrary reason: it can
  # hold SDK structs, and SDK structs hold the Sprites token.
  defp why(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp why({%{__exception__: true} = exception, _stack}), do: inspect(exception.__struct__)
  defp why({:start_failed, _reason}), do: "failed to start"
  defp why(_other), do: "crashed"

  defp queued?(s, id), do: Enum.any?(:queue.to_list(s.queue), &(&1.id == id))
  defp running?(s, id), do: Enum.any?(s.running, fn {_ref, entry} -> entry.job.id == id end)

  defp notify(s, event) do
    s.notify.(event)
    s
  end

  defp broadcast(event) do
    Phoenix.PubSub.broadcast(Atavachron.PubSub, "admission", {:admission, event})
  end
end
