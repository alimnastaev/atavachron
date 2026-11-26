defmodule Atavachron.TokenFile do
  @moduledoc """
  Loads the Sprites token from a file once, at boot.

  Decision #35: the home Sprite holds exactly one Sprites token, scoped to
  `atavachron-worker-*`, in a plain file readable only by its owner. The path
  comes from `config :atavachron, :sprites_token_file` (env `SPRITES_TOKEN_FILE`).

  The file is refused, the way ssh refuses a loose private key, when it is not a
  regular file or when group or other users have any permission on it. Errors
  and logs name the reason and the path, never the contents.
  """

  require Logger

  @max_bytes 1024

  @doc "Reads the configured token file into `:sprites_token`. No path configured: does nothing."
  @spec load() :: :ok | :skipped | {:error, atom()}
  def load do
    case Application.get_env(:atavachron, :sprites_token_file) do
      path when path in [nil, ""] ->
        :skipped

      path ->
        case read(path) do
          {:ok, token} ->
            Application.put_env(:atavachron, :sprites_token, token)
            Logger.info("sprites token: loaded from #{path}")
            :ok

          {:error, reason} = error ->
            Logger.warning(
              "sprites token: not loaded from #{path} (#{reason}), starting without it"
            )

            error
        end
    end
  end

  @doc "Checks and reads one token file."
  @spec read(Path.t()) :: {:ok, String.t()} | {:error, atom()}
  def read(path) do
    with {:ok, %File.Stat{type: :regular, mode: mode, size: size}} <- File.stat(path),
         :ok <- private(mode),
         :ok <- small(size),
         {:ok, raw} <- File.read(path),
         token = String.trim(raw),
         :ok <- shape(token) do
      {:ok, token}
    else
      {:ok, %File.Stat{}} -> {:error, :not_regular_file}
      {:error, reason} when is_atom(reason) -> {:error, reason}
    end
  end

  defp private(mode) do
    if Bitwise.band(mode, 0o077) == 0, do: :ok, else: {:error, :loose_permissions}
  end

  defp small(size) when size <= @max_bytes, do: :ok
  defp small(_size), do: {:error, :too_large}

  defp shape(token) do
    if token =~ ~r/\A[\x21-\x7E]+\z/, do: :ok, else: {:error, :malformed}
  end
end
