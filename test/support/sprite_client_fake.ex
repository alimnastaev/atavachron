defmodule Atavachron.SpriteClient.Fake do
  @moduledoc """
  In-memory SpriteClient for tests. A script decides what each sealed command
  does, as a list of steps run in order:

      Fake.script(fn _worker, ["go", "test" | _] -> [{:out, "ok"}, {:exit, 0}] end)

  Steps: `{:out, binary}`, `{:sleep, ms}`, `{:exit, code}`, `{:error, reason}`,
  `:hang`. Like the real client, a restore leaves a "pre-restore" checkpoint
  behind and wipes the worker's network policy, a kill reports exit 137, and
  the owner dying kills the command.
  """
  @behaviour Atavachron.SpriteClient
  use Agent

  def start_link(_opts \\ []) do
    Agent.start_link(
      fn ->
        %{
          script: fn _worker, _argv -> [{:exit, 0}] end,
          checkpoints: %{},
          policies: %{},
          drop_policy_writes: false,
          next_id: 1,
          calls: []
        }
      end,
      name: __MODULE__
    )
  end

  @doc "Sets what sealed commands do: `fun.(worker, argv)` returns a list of steps."
  def script(fun) when is_function(fun, 2), do: Agent.update(__MODULE__, &%{&1 | script: fun})

  @doc "Overrides the fake's answer to the seal probe; nil restores the sealed default."
  def seal(steps), do: Agent.update(__MODULE__, &Map.put(&1, :seal, steps))

  @sealed_output "sudo=blocked\nsocket=blocked\nCapEff:\t0000000000000000\nNoNewPrivs:\t1\n"

  # Every attempt runs the seal probe before its own steps. Unless a test
  # overrides it, the fake answers as a sealed worker would.
  defp steps_for(_worker, ["/bin/sh", "-c", "# atavachron seal probe" <> _]) do
    Agent.get(__MODULE__, &Map.get(&1, :seal)) || [{:out, @sealed_output}, {:exit, 0}]
  end

  defp steps_for(worker, argv), do: Agent.get(__MODULE__, & &1.script).(worker, argv)

  @doc "Adds a checkpoint without recording a call. Returns its ID."
  def add_checkpoint(worker, comment) do
    Agent.get_and_update(__MODULE__, fn s ->
      checkpoint = %{id: "v#{s.next_id}", comment: comment}
      checkpoints = Map.update(s.checkpoints, worker, [checkpoint], &[checkpoint | &1])
      {checkpoint.id, %{s | next_id: s.next_id + 1, checkpoints: checkpoints}}
    end)
  end

  @doc "The worker's network policy, without recording a call."
  def policy(worker), do: Agent.get(__MODULE__, &Map.get(&1.policies, worker, []))

  @doc "When true, policy writes report success but change nothing: a write that didn't stick."
  def drop_policy_writes(drop?) when is_boolean(drop?),
    do: Agent.update(__MODULE__, &%{&1 | drop_policy_writes: drop?})

  @doc "Every call made so far, oldest first."
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

  defp record(call), do: Agent.update(__MODULE__, &%{&1 | calls: [call | &1.calls]})

  defp checkpoints(worker), do: Agent.get(__MODULE__, &Map.get(&1.checkpoints, worker, []))

  @impl true
  def list_checkpoints(worker) do
    record({:list_checkpoints, worker})
    {:ok, checkpoints(worker)}
  end

  @impl true
  def create_checkpoint(worker, comment) do
    record({:create_checkpoint, worker, comment})
    {:ok, add_checkpoint(worker, comment)}
  end

  @impl true
  def restore_checkpoint(worker, id) do
    record({:restore_checkpoint, worker, id})

    if Enum.any?(checkpoints(worker), &(&1.id == id)) do
      add_checkpoint(worker, "pre-restore #{System.system_time(:millisecond)}")
      # Like the real platform: a restore wipes the worker's firewall.
      Agent.update(__MODULE__, &%{&1 | policies: Map.delete(&1.policies, worker)})
      :ok
    else
      {:error, :not_found}
    end
  end

  @doc "Makes checkpoint deletes fail with `reason`, deleting nothing; nil makes them work again."
  def fail_deletes(reason), do: Agent.update(__MODULE__, &Map.put(&1, :fail_deletes, reason))

  @impl true
  def delete_checkpoint(worker, id) do
    record({:delete_checkpoint, worker, id})

    case Agent.get(__MODULE__, &Map.get(&1, :fail_deletes)) do
      nil ->
        Agent.update(__MODULE__, fn s ->
          remove = &Enum.reject(&1, fn checkpoint -> checkpoint.id == id end)
          %{s | checkpoints: Map.update(s.checkpoints, worker, [], remove)}
        end)

      reason ->
        {:error, reason}
    end
  end

  @impl true
  def get_network_policy(worker) do
    record({:get_network_policy, worker})
    {:ok, policy(worker)}
  end

  @impl true
  def put_network_policy(worker, rules) do
    record({:put_network_policy, worker, rules})

    Agent.update(__MODULE__, fn s ->
      if s.drop_policy_writes, do: s, else: %{s | policies: Map.put(s.policies, worker, rules)}
    end)
  end

  @impl true
  def spawn_sealed(worker, argv, opts) do
    record({:spawn_sealed, worker, argv, Keyword.get(opts, :env, [])})
    owner = Keyword.get(opts, :owner, self())
    ref = make_ref()
    steps = steps_for(worker, argv)

    {:ok, pid} =
      Task.start(fn ->
        play(steps, %{owner: owner, ref: ref, worker: worker, mon: Process.monitor(owner)})
      end)

    {:ok, %{ref: ref, pid: pid, owner: owner, worker: worker}}
  end

  @impl true
  def kill(%{pid: pid, owner: owner, ref: ref, worker: worker}) do
    record({:kill, worker})

    if Process.alive?(pid) do
      Process.exit(pid, :kill)
      send(owner, {:sprite, ref, {:exit, 137}})
    end

    :ok
  end

  defp play([], _s), do: :ok

  defp play([{:out, data} | rest], s) do
    send(s.owner, {:sprite, s.ref, {:out, data}})
    play(rest, s)
  end

  defp play([{:exit, code} | _], s), do: send(s.owner, {:sprite, s.ref, {:exit, code}})
  defp play([{:error, reason} | _], s), do: send(s.owner, {:sprite, s.ref, {:error, reason}})

  defp play([{:sleep, ms} | rest], s) do
    wait(ms, s)
    play(rest, s)
  end

  defp play([:hang | _], s), do: wait(:infinity, s)

  # Sleeps, unless the owner dies first: then the command counts as killed.
  defp wait(ms, %{mon: mon} = s) do
    receive do
      {:DOWN, ^mon, :process, _pid, _reason} ->
        record({:kill, s.worker, :owner_down})
        exit(:normal)
    after
      ms -> :ok
    end
  end
end
