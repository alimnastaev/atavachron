defmodule Atavachron.SealTest do
  use ExUnit.Case, async: true

  alias Atavachron.Seal

  @sealed "sudo=blocked\nsocket=blocked\nCapEff:\t0000000000000000\nNoNewPrivs:\t1\n"

  test "all four facts as expected: sealed" do
    assert Seal.verdict(@sealed) == :sealed
  end

  test "each broken fact is named" do
    all_open = "sudo=open\nsocket=open\nCapEff:\t0000003fffffffff\nNoNewPrivs:\t0\n"
    assert Seal.verdict(all_open) == {:open, ["sudo", "socket", "capabilities", "no_new_privs"]}

    assert Seal.verdict(String.replace(@sealed, "sudo=blocked", "sudo=open")) ==
             {:open, ["sudo"]}
  end

  test "missing or unreadable facts are inconclusive, never sealed" do
    assert {:inconclusive, _} = Seal.verdict("")
    assert {:inconclusive, _} = Seal.verdict("sudo=blocked\nsocket=blocked\n")
    assert {:inconclusive, _} = Seal.verdict("garbage")
  end

  test "the probe script starts with the marker the test fake answers" do
    assert String.starts_with?(Seal.probe_script(), "# atavachron seal probe\n")
  end
end
