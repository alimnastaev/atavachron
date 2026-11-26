defmodule Atavachron.LogRedactTest do
  # The logger filter is global, so these run serially.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  require Logger

  alias Atavachron.LogRedact

  @secret "tok_test_c4f3_not_a_real_token"

  setup do
    LogRedact.install([@secret])
    on_exit(fn -> LogRedact.install([Application.get_env(:atavachron, :sprites_token)]) end)
  end

  test "a secret in a log message is redacted" do
    log = capture_log(fn -> Logger.error("calling the API with #{@secret}") end)

    assert log =~ "[REDACTED]"
    refute log =~ @secret
  end

  test "a secret in a crashing process's state never reaches the log" do
    log =
      capture_log(fn ->
        {:ok, pid} = Agent.start(fn -> %{client: %{token: @secret}} end)
        ref = Process.monitor(pid)
        Agent.cast(pid, fn _state -> raise "boom" end)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
        Process.sleep(100)
      end)

    assert log =~ "boom"
    refute log =~ @secret
  end
end
