defmodule Atavachron.SpriteClient.Live do
  @moduledoc """
  The real SpriteClient: the Sprites SDK for exec and checkpoints, and Req for
  the calls the SDK lacks: killing an exec session, deleting a checkpoint, and
  reading or setting a worker's network policy (its firewall).

  The SDK's checkpoint calls block with no timeout, so each runs in a
  supervised task with its own deadline. Every exec goes through a relay
  process (`Live.Relay`) that kills the remote session if its owner dies.
  """
  @behaviour Atavachron.SpriteClient
  require Logger

  alias Atavachron.Sealed
  alias Atavachron.SpriteClient.Live.Relay

  @api "https://api.sprites.dev/v1/sprites"
  @flyctl "/home/sprite/flyctl"
  @checkpoint_timeout :timer.minutes(2)
  @ready_timeout :timer.minutes(1)

  @impl true
  def list_checkpoints(worker) do
    bounded(@checkpoint_timeout, fn ->
      with {:ok, checkpoints} <- Sprites.list_checkpoints(sprite(worker)) do
        {:ok, for(c <- checkpoints, c.id != "Current", do: %{id: c.id, comment: c.comment})}
      end
    end)
  end

  @impl true
  def create_checkpoint(worker, comment) do
    bounded(@checkpoint_timeout, fn ->
      target = sprite(worker)

      with {:ok, before} <- Sprites.list_checkpoints(target),
           {:taken, false} <- {:taken, Enum.any?(before, &(&1.comment == comment))},
           {:ok, stream} <- Sprites.create_checkpoint(target, comment: comment),
           :ok <- drain(stream),
           {:ok, after_create} <- Sprites.list_checkpoints(target) do
        case Enum.filter(after_create, &(&1.comment == comment)) do
          [%{id: id}] -> {:ok, id}
          _ -> {:error, :not_found_after_create}
        end
      else
        {:taken, true} -> {:error, :comment_taken}
        error -> error
      end
    end)
  end

  # Logs where the time goes: the Sprite's status before (asleep or awake),
  # the restore itself, and the wait until it runs commands again.
  @impl true
  def restore_checkpoint(worker, id) do
    bounded(@checkpoint_timeout + @ready_timeout, fn ->
      was = status(worker)
      started = System.monotonic_time(:millisecond)

      with {:ok, stream} <- Sprites.restore_checkpoint(sprite(worker), id),
           :ok <- drain(stream) do
        restored = System.monotonic_time(:millisecond)
        result = wait_ready(worker, restored + @ready_timeout, 1)
        ready = System.monotonic_time(:millisecond)

        Logger.info(
          "restore #{worker} #{id}: was #{was}; restore #{restored - started} ms, " <>
            "ready after #{ready - restored} ms (#{probes(result)} probes)"
        )

        with {:ok, _probes} <- result, do: :ok
      end
    end)
  end

  # Undocumented in the API spec; answers 2xx (see NOTES.md). Since Nov 28 it can
  # answer after more than 15 s (Req's default wait) while the delete still
  # happens, so wait as long as for the other checkpoint calls.
  @impl true
  def delete_checkpoint(worker, id) do
    case Req.delete(url([worker, "checkpoints", id]),
           auth: {:bearer, token()},
           retry: false,
           receive_timeout: @checkpoint_timeout
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, exception}
    end
  end

  @impl true
  def spawn_sealed(worker, argv, opts) do
    {program, args} = Sealed.command(argv)
    owner = Keyword.get(opts, :owner, self())
    ref = make_ref()

    relay = %{
      owner: owner,
      ref: ref,
      worker: worker,
      program: program,
      args: args,
      sdk_opts: [
        env: Sealed.env(Keyword.get(opts, :env, [])),
        dir: Keyword.get(opts, :dir, @flyctl)
      ]
    }

    case DynamicSupervisor.start_child(Atavachron.SpriteClient.Relays, {Relay, relay}) do
      {:ok, pid} -> {:ok, %{ref: ref, pid: pid, owner: owner, worker: worker}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def kill(%{pid: pid}) do
    GenServer.call(pid, :kill, 40_000)
  catch
    :exit, _relay_gone -> :ok
  end

  @doc false
  def kill_session(worker, session) do
    case Req.post(url([worker, "exec", session, "kill"]),
           auth: {:bearer, token()},
           params: [signal: "SIGKILL"],
           receive_timeout: 30_000
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, body}}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  # The worker's firewall (Atavachron.Firewall). A restore wipes it, so the
  # Cleaner sets it again after every restore and reads it back.
  @impl true
  def get_network_policy(worker) do
    case Req.get(url([worker, "policy", "network"]),
           auth: {:bearer, token()},
           retry: false,
           receive_timeout: 30_000
         ) do
      {:ok, %{status: 200, body: body}} -> decode_rules(body)
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  @impl true
  def put_network_policy(worker, rules) do
    case Req.post(url([worker, "policy", "network"]),
           auth: {:bearer, token()},
           json: %{rules: rules},
           retry: false,
           receive_timeout: 30_000
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  defp decode_rules(%{"rules" => rules}) when is_list(rules), do: {:ok, rules}

  defp decode_rules(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"rules" => rules}} when is_list(rules) -> {:ok, rules}
      _other -> {:error, :bad_policy}
    end
  end

  defp decode_rules(_body), do: {:error, :bad_policy}

  @doc false
  def sprite(worker), do: Sprites.sprite(Sprites.new(token()), worker)

  defp token, do: Application.fetch_env!(:atavachron, :sprites_token)

  defp status(worker) do
    case Sprites.get_sprite(Sprites.new(token()), worker) do
      {:ok, %{"status" => status}} -> status
      _other -> "unknown"
    end
  end

  defp url(segments) do
    path = Enum.map(segments, fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)
    Enum.join([@api | path], "/")
  end

  defp drain(stream) do
    case Enum.find(stream, &(&1 && &1.type == "error")) do
      nil -> :ok
      message -> {:error, {:sprites, message.error || message.data}}
    end
  end

  defp probes({:ok, n}), do: n
  defp probes(_error), do: "too many"

  # A restore restarts the environment; exec fails for a few seconds after it.
  defp wait_ready(worker, deadline, probe) do
    {program, args} = Sealed.command(["/usr/bin/true"])

    ready? =
      try do
        match?(
          {_, 0},
          Sprites.cmd(sprite(worker), program, args, env: Sealed.env(), timeout: 10_000)
        )
      rescue
        _ -> false
      catch
        _, _ -> false
      end

    cond do
      ready? ->
        {:ok, probe}

      System.monotonic_time(:millisecond) > deadline ->
        {:error, :not_ready}

      true ->
        Process.sleep(1_000)
        wait_ready(worker, deadline, probe + 1)
    end
  end

  # Runs fun in a supervised task and gives up after timeout. Crash reasons are
  # not passed on: they can hold SDK structs, which hold the token.
  #
  # The task isn't linked to its caller, so a crash inside it can't crash the
  # caller (or send a caller that traps exits a stray :EXIT). It must not
  # outlive the caller either: a watcher kills it the moment the caller dies, so
  # a killed cleaning or attempt never leaves a Sprites call running here. A
  # request Sprites already received still completes on their side.
  @doc false
  def bounded(timeout, fun) do
    caller = self()

    task =
      Task.Supervisor.async_nolink(Atavachron.TaskSupervisor, fn ->
        watch(caller, self())
        fun.()
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, _reason} -> {:error, :crashed}
      nil -> {:error, :timeout}
    end
  end

  # Ends when the caller or the task ends; kills the task if the caller went first.
  defp watch(caller, task) do
    spawn(fn ->
      caller_ref = Process.monitor(caller)
      task_ref = Process.monitor(task)

      receive do
        {:DOWN, ^caller_ref, :process, _pid, _reason} -> Process.exit(task, :kill)
        {:DOWN, ^task_ref, :process, _pid, _reason} -> :ok
      end
    end)
  end
end
