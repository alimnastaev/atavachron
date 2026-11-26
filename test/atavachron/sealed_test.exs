defmodule Atavachron.SealedTest do
  use ExUnit.Case, async: true

  alias Atavachron.Sealed

  test "every command runs under unshare and the root-owned guard, by absolute path" do
    {program, args} = Sealed.command(["go", "test", "./..."])

    assert program == "/usr/bin/unshare"

    assert args == [
             "--mount",
             "--propagation",
             "private",
             "--pid",
             "--fork",
             "--mount-proc",
             "--kill-child",
             "--",
             "/usr/local/bin/atavachron-sealed",
             "go",
             "test",
             "./..."
           ]
  end

  test "PATH never includes a folder in the sprite user's home" do
    refute Sealed.path() =~ "/home/"
    assert Sealed.path() =~ "/.sprite/languages/go/current/bin"
    assert Sealed.path() =~ "/.sprite/languages/ruby/rbenv/shims"
  end

  test "extra env can't override PATH" do
    assert [{"PATH", _}, {"ANTHROPIC_API_KEY", "dummy"}] =
             Sealed.env([{"ANTHROPIC_API_KEY", "dummy"}])

    assert_raise ArgumentError, fn -> Sealed.env([{"PATH", "/home/sprite/.local/bin"}]) end
  end
end
