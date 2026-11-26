defmodule Atavachron.SpriteClientTest do
  # The fake is one named process, so these run serially.
  use ExUnit.Case, async: false

  alias Atavachron.SpriteClient
  alias Atavachron.SpriteClient.Fake

  @worker "atavachron-worker-a"
  @baseline "atavachron baseline flyctl 3c7f64a sealed"

  setup do
    start_supervised!(Fake)
    :ok
  end

  test "run_sealed collects output and the exit code" do
    Fake.script(fn @worker, ["go", "test", "./..."] ->
      [{:out, "ok  a\n"}, {:out, "ok  b\n"}, {:exit, 0}]
    end)

    assert {:ok, %{output: "ok  a\nok  b\n", code: 0}} =
             SpriteClient.run_sealed(@worker, ["go", "test", "./..."])
  end

  test "a command that hangs is killed at the timeout and leaves no stray messages" do
    Fake.script(fn _worker, _argv -> [:hang] end)

    assert {:error, :timeout} = SpriteClient.run_sealed(@worker, ["sleep", "999"], timeout: 50)
    assert {:kill, @worker} in Fake.calls()
    refute_received {:sprite, _ref, _msg}
  end

  test "connection errors come back as errors" do
    Fake.script(fn _worker, _argv -> [{:out, "partial"}, {:error, :closed}] end)
    assert {:error, :closed} = SpriteClient.run_sealed(@worker, ["true"])
  end

  test "if the owner dies, the command is killed" do
    Fake.script(fn _worker, _argv -> [:hang] end)
    owner = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _handle} = SpriteClient.spawn_sealed(@worker, ["sleep", "999"], owner: owner)

    Process.exit(owner, :kill)
    wait_until(fn -> {:kill, @worker, :owner_down} in Fake.calls() end)
  end

  test "checkpoints are found by exact comment only" do
    Fake.add_checkpoint(@worker, @baseline)
    Fake.add_checkpoint(@worker, "baseline flyctl 3c7f64a")

    assert {:ok, %{comment: @baseline}} = SpriteClient.find_checkpoint(@worker, @baseline)
    assert {:error, :not_found} = SpriteClient.find_checkpoint(@worker, "atavachron baseline")
  end

  test "only pre-restore checkpoints are deleted, never the baseline" do
    base = Fake.add_checkpoint(@worker, @baseline)
    :ok = SpriteClient.restore_checkpoint(@worker, base)
    :ok = SpriteClient.restore_checkpoint(@worker, base)

    assert {:ok, deleted} = SpriteClient.delete_pre_restore(@worker)
    assert length(deleted) == 2
    assert {:ok, [%{id: ^base}]} = SpriteClient.list_checkpoints(@worker)
  end

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() ->
        :ok

      tries > 0 ->
        Process.sleep(10)
        wait_until(fun, tries - 1)

      true ->
        flunk("condition never became true")
    end
  end
end
