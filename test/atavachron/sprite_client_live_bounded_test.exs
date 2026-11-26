defmodule Atavachron.SpriteClient.LiveBoundedTest do
  # No network: only the task handling around every Sprites call.
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Atavachron.SpriteClient.Live

  test "returns the call's result" do
    assert Live.bounded(1_000, fn -> {:ok, 42} end) == {:ok, 42}
  end

  test "a crash in the call is an error for the caller, not a crash" do
    assert Live.bounded(1_000, fn -> raise "boom" end) == {:error, :crashed}
  end

  test "a slow call is given up" do
    assert Live.bounded(50, fn -> Process.sleep(:infinity) end) == {:error, :timeout}
  end

  test "a call dies with the process that made it" do
    test = self()

    caller =
      spawn(fn ->
        Live.bounded(5_000, fn ->
          send(test, {:inner, self()})
          Process.sleep(:infinity)
        end)
      end)

    assert_receive {:inner, inner}
    ref = Process.monitor(inner)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^inner, :killed}
  end
end
