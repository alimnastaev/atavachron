defmodule Atavachron.Cleaner do
  @moduledoc """
  Restores a worker to its baseline and re-arms its firewall: find the baseline
  by comment, restore it, set the firewall and read it back (a restore wipes
  it), then delete leftover pre-restore checkpoints (best effort). The
  controller runs this in a supervised task when a worker is released or added
  (and for every worker at boot). It is the only code that restores a worker.

  A failure is logged as a warning naming the step and a short, safe reason;
  the controller decides what happens next (retry with backoff, or broken).
  """
  require Logger

  alias Atavachron.{Firewall, SpriteClient, Workers}

  @spec clean(String.t()) :: :ok | {:error, term()}
  def clean(name) do
    started = System.monotonic_time(:millisecond)
    worker = Workers.get!(name)

    {step, result} =
      with {_, {:ok, %{id: id}}} <-
             {:find, SpriteClient.find_checkpoint(name, worker.baseline_comment)},
           {_, :ok} <- {:restore, SpriteClient.restore_checkpoint(name, id)},
           {_, :ok} <- {:firewall, Firewall.arm(name)} do
        {:done, delete_leftovers(name)}
      end

    ms = System.monotonic_time(:millisecond) - started

    case result do
      :ok ->
        Logger.info("clean #{name}: ok in #{ms} ms")
        :ok

      {:error, reason} = error ->
        Logger.warning("clean #{name}: failed at #{step} (#{describe(reason)}) after #{ms} ms")
        error

      _unexpected ->
        Logger.warning("clean #{name}: failed at #{step} (unexpected result) after #{ms} ms")
        {:error, :unexpected}
    end
  end

  # Best effort. It runs only after the firewall is armed and read back, so the
  # worker is already clean: a leftover holds an old attempt's files (never a
  # credential) and costs storage. The next cleaning deletes every leftover.
  defp delete_leftovers(name) do
    case SpriteClient.delete_pre_restore(name) do
      {:ok, _deleted} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "clean #{name}: pre-restore checkpoint not deleted (#{describe(reason)}); the next cleaning retries"
        )

        :ok
    end
  end

  # Short, safe text: never inspect a reason. It can hold SDK structs, and SDK
  # structs hold the Sprites token.
  defp describe(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp describe({:http, status}) when is_integer(status), do: "HTTP #{status}"
  defp describe({:http, status, _body}) when is_integer(status), do: "HTTP #{status}"

  defp describe(%{__exception__: true, reason: reason} = exception) when is_atom(reason),
    do: "#{inspect(exception.__struct__)} #{reason}"

  defp describe(%{__exception__: true} = exception), do: inspect(exception.__struct__)

  defp describe(tuple) when tuple_size(tuple) > 0 and is_atom(elem(tuple, 0)),
    do: Atom.to_string(elem(tuple, 0))

  defp describe({id, reason}) when is_binary(id), do: "#{id}: #{describe(reason)}"

  defp describe(_reason), do: "unrecognised"
end
