defmodule Atavachron.SpriteClient.LiveTest do
  # Runs against the real atavachron-worker-a, only on demand:
  #   mix test --only integration   (with SPRITES_TOKEN = the harness token)
  # Restores the worker to its baseline once (about 25 s). Creates no Sprites.
  use ExUnit.Case, async: false

  alias Atavachron.SpriteClient
  alias Atavachron.SpriteClient.Live

  @moduletag :integration
  @moduletag timeout: :timer.minutes(5)

  @worker "atavachron-worker-a"
  @baseline "atavachron baseline flyctl 3c7f64a sealed"

  setup do
    previous = Application.fetch_env!(:atavachron, :sprite_client)
    Application.put_env(:atavachron, :sprite_client, Live)
    on_exit(fn -> Application.put_env(:atavachron, :sprite_client, previous) end)
  end

  test "commands run sealed: no capabilities, no new privileges, no Sprite API" do
    script =
      ~s(grep -E "CapEff|NoNewPrivs" /proc/self/status; sprite-env checkpoints list 2>&1 | head -1)

    assert {:ok, %{code: 0, output: out}} =
             SpriteClient.run_sealed(@worker, ["/bin/sh", "-c", script], timeout: 60_000)

    assert out =~ "CapEff:\t0000000000000000"
    assert out =~ ~r/NoNewPrivs:\s+1/
    assert out =~ "Failed to connect"
  end

  test "kill ends the whole sealed process tree" do
    {:ok, %{ref: ref} = handle} = SpriteClient.spawn_sealed(@worker, ["sleep", "31337"])
    assert_eventually(fn -> running?("sleep 31337") end)

    assert :ok = SpriteClient.kill(handle)
    assert_receive {:sprite, ^ref, last}, 30_000
    IO.puts("\n  kill ended the command with #{inspect(last)}")
    assert_eventually(fn -> not running?("sleep 31337") end)
  end

  test "a timeout kills the command" do
    assert {:error, :timeout} =
             SpriteClient.run_sealed(@worker, ["sleep", "31338"], timeout: 5_000)

    assert_eventually(fn -> not running?("sleep 31338") end)
  end

  test "when the owner dies, the remote command dies too" do
    owner = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _handle} = SpriteClient.spawn_sealed(@worker, ["sleep", "31339"], owner: owner)
    assert_eventually(fn -> running?("sleep 31339") end)

    Process.exit(owner, :kill)
    assert_eventually(fn -> not running?("sleep 31339") end)
  end

  test "restore returns a clean worker, and its pre-restore checkpoint can be deleted" do
    {:ok, %{id: base}} = SpriteClient.find_checkpoint(@worker, @baseline)

    {:ok, %{code: 0}} =
      SpriteClient.run_sealed(@worker, ["/bin/sh", "-c", "echo dirt > ATTEMPT_MARKER"])

    {us, :ok} = :timer.tc(fn -> SpriteClient.restore_checkpoint(@worker, base) end)
    IO.puts("\n  restore until exec ready: #{div(us, 1000)} ms")

    assert {:ok, %{code: 2}} = SpriteClient.run_sealed(@worker, ["ls", "ATTEMPT_MARKER"])
    {:ok, before_delete} = SpriteClient.list_checkpoints(@worker)
    for c <- before_delete, do: IO.puts("  #{c.id}  #{inspect(c.comment)}")
    assert {:ok, [_ | _] = deleted} = SpriteClient.delete_pre_restore(@worker)
    IO.puts("  deleted pre-restore checkpoints: #{inspect(deleted)}")

    {:ok, left} = SpriteClient.list_checkpoints(@worker)
    assert Enum.any?(left, &(&1.id == base))
    refute Enum.any?(left, &String.starts_with?(&1.comment || "", "pre-restore "))
  end

  # pgrep runs unsealed on purpose: the sandbox has its own PID namespace and
  # can't see other commands. pgrep only reads /proc.
  defp running?(pattern) do
    case Sprites.cmd(Live.sprite(@worker), "/usr/bin/pgrep", ["-f", pattern]) do
      {_out, 0} -> true
      {_out, 1} -> false
    end
  end

  defp assert_eventually(fun, tries \\ 40) do
    cond do
      fun.() ->
        :ok

      tries > 0 ->
        Process.sleep(500)
        assert_eventually(fun, tries - 1)

      true ->
        flunk("condition never became true")
    end
  end
end
