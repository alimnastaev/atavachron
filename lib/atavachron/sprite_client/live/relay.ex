defmodule Atavachron.SpriteClient.Live.Relay do
  @moduledoc false
  # One process per exec. Forwards SDK messages to the owner as
  # {:sprite, ref, msg}, remembers the remote session ID, and kills the remote
  # session when asked or when the owner dies. Its state holds no SDK structs,
  # so a crash report can't print the token.
  use GenServer, restart: :temporary

  alias Atavachron.SpriteClient.Live

  @give_up :timer.seconds(30)

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(args) do
    sdk_opts = Keyword.merge(args.sdk_opts, owner: self(), session_info: true)

    case Sprites.spawn(Live.sprite(args.worker), args.program, args.args, sdk_opts) do
      {:ok, %{ref: cmd_ref, pid: cmd_pid}} ->
        {:ok,
         %{
           owner: args.owner,
           owner_mon: Process.monitor(args.owner),
           ref: args.ref,
           worker: args.worker,
           cmd_ref: cmd_ref,
           cmd_pid: cmd_pid,
           session: nil,
           kill_pending: false,
           owner_gone: false
         }}

      {:error, reason} ->
        {:stop, {:spawn_failed, reason}}
    end
  end

  @impl true
  def handle_call(:kill, _from, s) do
    {reply, s} = request_kill(s)
    {:reply, reply, s}
  end

  @impl true
  def handle_info({stream, %{ref: ref}, data}, %{cmd_ref: ref} = s)
      when stream in [:stdout, :stderr] do
    send(s.owner, {:sprite, s.ref, {:out, data}})
    {:noreply, s}
  end

  def handle_info({:exit, %{ref: ref}, code}, %{cmd_ref: ref} = s) do
    send(s.owner, {:sprite, s.ref, {:exit, code}})
    {:stop, :normal, s}
  end

  def handle_info({:error, %{ref: ref}, reason}, %{cmd_ref: ref} = s) do
    send(s.owner, {:sprite, s.ref, {:error, reason}})
    {:stop, :normal, s}
  end

  def handle_info({:session_info, %{ref: ref}, session}, %{cmd_ref: ref} = s) do
    s = %{s | session: session}

    cond do
      not s.kill_pending ->
        {:noreply, s}

      s.owner_gone ->
        _ = Live.kill_session(s.worker, session)
        {:stop, :normal, s}

      true ->
        _ = Live.kill_session(s.worker, session)
        {:noreply, %{s | kill_pending: false}}
    end
  end

  # The owner is gone (finished, crashed or hit by the chaos button), so
  # nobody wants this command any more.
  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{owner_mon: mon} = s) do
    case request_kill(%{s | owner_gone: true}) do
      {:ok, %{kill_pending: true} = s} -> {:noreply, s}
      {_result, s} -> {:stop, :normal, s}
    end
  end

  def handle_info(:give_up, s), do: {:stop, :normal, s}
  def handle_info(_other, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    # Close the websocket too; harmless if the command already finished.
    if Process.alive?(s.cmd_pid), do: GenServer.stop(s.cmd_pid, :normal, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  # Kills the remote session now, or as soon as its ID arrives.
  defp request_kill(%{session: nil} = s) do
    Process.send_after(self(), :give_up, @give_up)
    {:ok, %{s | kill_pending: true}}
  end

  defp request_kill(s), do: {Live.kill_session(s.worker, s.session), s}
end
