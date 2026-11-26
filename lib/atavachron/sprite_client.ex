defmodule Atavachron.SpriteClient do
  @moduledoc """
  Everything the harness does to a worker Sprite goes through this behaviour, so
  the controller, retries and chaos logic can be tested offline against a fake.
  The implementation comes from `config :atavachron, :sprite_client`.

  A spawned command sends its owner:

    * `{:sprite, ref, {:out, binary}}` - output, in order
    * `{:sprite, ref, {:exit, code}}` - the command finished
    * `{:sprite, ref, {:error, reason}}` - the connection failed

  If the owner dies, the implementation kills the remote command.
  """

  @type worker :: String.t()
  @type checkpoint :: %{id: String.t(), comment: String.t() | nil}
  @type handle :: %{ref: reference(), pid: pid(), owner: pid(), worker: worker()}

  @callback list_checkpoints(worker()) :: {:ok, [checkpoint()]} | {:error, term()}
  @callback create_checkpoint(worker(), comment :: String.t()) ::
              {:ok, id :: String.t()} | {:error, term()}
  @callback restore_checkpoint(worker(), id :: String.t()) :: :ok | {:error, term()}
  @callback delete_checkpoint(worker(), id :: String.t()) :: :ok | {:error, term()}
  @callback spawn_sealed(worker(), argv :: [String.t(), ...], opts :: keyword()) ::
              {:ok, handle()} | {:error, term()}
  @callback kill(handle()) :: :ok | {:error, term()}

  @typedoc "A network policy rule, as the Sprites API returns it."
  @type rule :: %{optional(String.t()) => String.t()}
  @callback get_network_policy(worker()) :: {:ok, [rule()]} | {:error, term()}
  @callback put_network_policy(worker(), [rule()]) :: :ok | {:error, term()}

  @pre_restore "pre-restore "

  defp impl, do: Application.fetch_env!(:atavachron, :sprite_client)

  def list_checkpoints(worker), do: impl().list_checkpoints(worker)
  def create_checkpoint(worker, comment), do: impl().create_checkpoint(worker, comment)
  def restore_checkpoint(worker, id), do: impl().restore_checkpoint(worker, id)
  def delete_checkpoint(worker, id), do: impl().delete_checkpoint(worker, id)
  def spawn_sealed(worker, argv, opts \\ []), do: impl().spawn_sealed(worker, argv, opts)
  def kill(handle), do: impl().kill(handle)
  def get_network_policy(worker), do: impl().get_network_policy(worker)
  def put_network_policy(worker, rules), do: impl().put_network_policy(worker, rules)

  @doc "The checkpoint with exactly this comment. Never match by ID."
  @spec find_checkpoint(worker(), String.t()) :: {:ok, checkpoint()} | {:error, term()}
  def find_checkpoint(worker, comment) do
    with {:ok, checkpoints} <- list_checkpoints(worker) do
      case Enum.filter(checkpoints, &(&1.comment == comment)) do
        [checkpoint] -> {:ok, checkpoint}
        [] -> {:error, :not_found}
        _many -> {:error, :ambiguous}
      end
    end
  end

  @doc "Deletes every checkpoint whose comment starts with \"pre-restore \". Returns their IDs."
  @spec delete_pre_restore(worker()) :: {:ok, [String.t()]} | {:error, term()}
  def delete_pre_restore(worker) do
    with {:ok, checkpoints} <- list_checkpoints(worker) do
      checkpoints
      |> Enum.filter(&String.starts_with?(&1.comment || "", @pre_restore))
      |> Enum.reduce_while({:ok, []}, fn %{id: id}, {:ok, deleted} ->
        case delete_checkpoint(worker, id) do
          :ok -> {:cont, {:ok, [id | deleted]}}
          {:error, reason} -> {:halt, {:error, {id, reason}}}
        end
      end)
    end
  end

  @doc """
  Runs `argv` sealed and waits for it. On timeout the remote command is killed.
  Options: `:timeout` in ms (default 10 minutes), `:env` and `:dir`.
  """
  @spec run_sealed(worker(), [String.t(), ...], keyword()) ::
          {:ok, %{output: binary(), code: integer()}} | {:error, term()}
  def run_sealed(worker, argv, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, :timer.minutes(10))
    spawn_opts = opts |> Keyword.take([:env, :dir]) |> Keyword.put(:owner, self())

    with {:ok, handle} <- spawn_sealed(worker, argv, spawn_opts) do
      collect(handle, System.monotonic_time(:millisecond) + timeout, [])
    end
  end

  defp collect(%{ref: ref} = handle, deadline, acc) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:sprite, ^ref, {:out, data}} -> collect(handle, deadline, [acc | data])
      {:sprite, ^ref, {:exit, code}} -> {:ok, %{output: IO.iodata_to_binary(acc), code: code}}
      {:sprite, ^ref, {:error, reason}} -> {:error, reason}
    after
      left ->
        kill(handle)
        await_end(ref)
        {:error, :timeout}
    end
  end

  # After a kill, take the command's last messages so none land in the
  # caller's mailbox later.
  defp await_end(ref) do
    receive do
      {:sprite, ^ref, {:out, _}} -> await_end(ref)
      {:sprite, ^ref, _end} -> :ok
    after
      5_000 -> :ok
    end
  end
end
