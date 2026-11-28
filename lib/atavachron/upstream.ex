defmodule Atavachron.Upstream do
  @moduledoc """
  Reads flyctl's files at a commit from public GitHub: read-only, no token, the
  same way intake reads bug reports. A draft PR's files are rebuilt from these
  (`Atavachron.Patch`), which checks each one against its diff's git hash, so a
  wrong or changed answer is caught, never used.
  """
  @api "https://api.github.com/repos/superfly/flyctl/contents/"

  @doc "The file at `path` in flyctl at commit `sha`, byte for byte."
  @spec file(String.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def file(path, sha) when is_binary(path) and is_binary(sha) do
    options =
      Keyword.merge(
        [
          headers: [{"accept", "application/vnd.github.raw+json"}, {"user-agent", "atavachron"}],
          params: [ref: sha],
          decode_body: false,
          receive_timeout: 15_000,
          retry: false
        ],
        Application.get_env(:atavachron, :github_req_options, [])
      )

    case Req.get(@api <> encode(path), options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, exception}
    end
  end

  defp encode(path),
    do:
      path
      |> String.split("/")
      |> Enum.map_join("/", fn s -> URI.encode(s, &URI.char_unreserved?/1) end)
end
