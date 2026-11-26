defmodule Atavachron.Firewall do
  @moduledoc """
  The worker firewall: a Sprites network policy that lets a worker reach only
  `api.sprites.dev`, where the connector gateway lives. Injected instructions
  can't send data out or download anything, and the only paid API a worker can
  reach is Anthropic through the gateway, under the workspace spend limit.

  A checkpoint restore wipes the policy (found Nov 25), so `arm/1` runs in every
  cleaning, right after the restore, and reads the rules back: anything but an
  exact match fails the cleaning, and the worker is never leased. Before the
  fixer runs, the attempt also checks the firewall is enforced, from inside the
  sandbox, with `canary_script/0`.
  """
  alias Atavachron.SpriteClient

  @rules [
    %{"action" => "allow", "domain" => "api.sprites.dev"},
    %{"action" => "deny", "domain" => "*"}
  ]

  # example.com is reserved for documentation (RFC 2606), so if the firewall is
  # open the probe reaches a harmless page. Prints curl's exit code only.
  @canary_script "curl -sS -o /dev/null -m 5 https://example.com >/dev/null 2>&1; echo $?"

  # curl exit codes for a blocked connection: 6 couldn't resolve the host,
  # 7 couldn't connect, 28 timed out.
  @blocked_exits [6, 7, 28]

  @spec rules() :: [map()]
  def rules, do: @rules

  @spec canary_script() :: String.t()
  def canary_script, do: @canary_script

  @doc "Sets the worker's firewall and reads it back. Only an exact match is :ok."
  @spec arm(String.t()) :: :ok | {:error, term()}
  def arm(worker) do
    with :ok <- SpriteClient.put_network_policy(worker, @rules),
         {:ok, rules} <- SpriteClient.get_network_policy(worker) do
      if Enum.map(rules, &essentials/1) == @rules, do: :ok, else: {:error, :firewall_mismatch}
    end
  end

  @doc """
  Reads the canary's output. Only `:closed`, curl failing the way a blocked
  connection fails, lets an attempt continue; `:open` and `:inconclusive` stop it.
  """
  @spec verdict(String.t()) :: :closed | :open | {:inconclusive, String.t()}
  def verdict(output) do
    case Integer.parse(String.trim(output)) do
      {0, ""} -> :open
      {code, ""} when code in @blocked_exits -> :closed
      {code, ""} -> {:inconclusive, "curl exit #{code}"}
      _other -> {:inconclusive, "no exit code"}
    end
  end

  defp essentials(rule) when is_map(rule), do: Map.take(rule, ["action", "domain"])
  defp essentials(other), do: other
end
