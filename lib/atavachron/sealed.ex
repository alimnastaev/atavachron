defmodule Atavachron.Sealed do
  @moduledoc """
  The one command line every worker command runs under (CLAUDE.md, "Safety and
  integrity"): private mount and PID namespaces, then the root-owned guard, which
  covers the Sprite API socket, sets no_new_privs and drops every capability.

  `--kill-child` ties the namespace to `unshare`: killing the exec session kills
  every process the command started.
  """

  @unshare "/usr/bin/unshare"
  @guard "/usr/local/bin/atavachron-sealed"

  # The worker console's PATH minus ~/.local/bin, which attempt code can write.
  @path Enum.join(
          [
            "/.sprite/languages/ruby/rbenv/bin",
            "/.sprite/languages/ruby/rbenv/shims",
            "/.sprite/languages/python/pyenv/bin",
            "/.sprite/languages/python/pyenv/shims",
            "/.sprite/languages/go/current/bin",
            "/.sprite/bin",
            "/usr/local/sbin",
            "/usr/local/bin",
            "/usr/sbin",
            "/usr/bin",
            "/sbin",
            "/bin"
          ],
          ":"
        )

  @doc "The exec program and arguments that run `argv` sealed."
  @spec command([String.t(), ...]) :: {String.t(), [String.t()]}
  def command([_ | _] = argv) do
    {@unshare,
     [
       "--mount",
       "--propagation",
       "private",
       "--pid",
       "--fork",
       "--mount-proc",
       "--kill-child",
       "--",
       @guard | argv
     ]}
  end

  @doc "The environment for a sealed command: our PATH plus `extra`, which may not set PATH."
  @spec env([{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def env(extra \\ []) do
    if List.keymember?(extra, "PATH", 0) do
      raise ArgumentError, "extra env may not set PATH"
    end

    [{"PATH", @path} | extra]
  end

  @doc false
  def path, do: @path
end
