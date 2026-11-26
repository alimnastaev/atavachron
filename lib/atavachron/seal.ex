defmodule Atavachron.Seal do
  @moduledoc """
  Proves, from inside the sandbox, that the seal holds before an attempt hands
  untrusted text to a worker. `Atavachron.Sealed` builds the seal; this checks it.

  The probe runs through the same sealed path as Claude and reports four facts:
  sudo fails, the Sprite API socket can't be reached, the effective capability
  set is empty, and no_new_privs is set. Only all four together count as sealed.
  Anything missing or unreadable stops the attempt, like an open seal does, and
  the verdict never repeats the probe's output.
  """

  @probe_script """
  # atavachron seal probe
  if sudo -n true >/dev/null 2>&1; then echo sudo=open; else echo sudo=blocked; fi
  if curl -sS -m 3 -o /dev/null --unix-socket /.sprite/api.sock http://sprite/v1/services >/dev/null 2>&1; then echo socket=open; else echo socket=blocked; fi
  grep -E '^(CapEff|NoNewPrivs):' /proc/self/status
  """

  @no_caps "0000000000000000"
  @facts ["sudo", "socket", "CapEff", "NoNewPrivs"]

  @doc "The shell script the attempt runs sealed. Its first line marks it for the test fake."
  @spec probe_script() :: String.t()
  def probe_script, do: @probe_script

  @doc "Reads the probe's output: `:sealed` only when all four facts are as expected."
  @spec verdict(String.t()) :: :sealed | {:open, [String.t()]} | {:inconclusive, String.t()}
  def verdict(output) when is_binary(output) do
    facts =
      for line <- String.split(output, "\n", trim: true),
          [key, value] <- [String.split(line, ~r/[=:]\s*/, parts: 2)],
          key in @facts,
          into: %{},
          do: {key, String.trim(value)}

    if map_size(facts) == length(@facts) do
      case broken(facts) do
        [] -> :sealed
        open -> {:open, open}
      end
    else
      {:inconclusive, "probe reported #{map_size(facts)} of #{length(@facts)} facts"}
    end
  end

  defp broken(facts) do
    [
      {"sudo", facts["sudo"] != "blocked"},
      {"socket", facts["socket"] != "blocked"},
      {"capabilities", facts["CapEff"] != @no_caps},
      {"no_new_privs", facts["NoNewPrivs"] != "1"}
    ]
    |> Enum.filter(fn {_name, broken?} -> broken? end)
    |> Enum.map(fn {name, _} -> name end)
  end
end
