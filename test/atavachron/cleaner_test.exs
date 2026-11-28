defmodule Atavachron.CleanerTest do
  use Atavachron.DataCase, async: false
  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias Atavachron.{Cleaner, Firewall, SpriteClient, Workers}
  alias Atavachron.SpriteClient.Fake

  @worker "atavachron-worker-a"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @baseline "atavachron baseline flyctl 3c7f64a sealed"

  setup do
    start_supervised!(Fake)
    :ok
  end

  test "restores the baseline, re-arms the firewall after it, deletes the pre-restore checkpoint" do
    {:ok, _} = Workers.register(@worker, @baseline, @sha)
    base = Fake.add_checkpoint(@worker, @baseline)

    assert Cleaner.clean(@worker) == :ok

    kinds = Enum.map(Fake.calls(), &elem(&1, 0))
    restored = Enum.find_index(kinds, &(&1 == :restore_checkpoint))
    armed = Enum.find_index(kinds, &(&1 == :put_network_policy))
    read_back = Enum.find_index(kinds, &(&1 == :get_network_policy))
    assert restored < armed and armed < read_back

    assert {:restore_checkpoint, @worker, ^base} = Enum.at(Fake.calls(), restored)
    assert Fake.policy(@worker) == Firewall.rules()
    assert {:ok, [%{id: ^base}]} = SpriteClient.list_checkpoints(@worker)
  end

  test "a firewall that doesn't stick fails the cleaning, so the worker is never leased" do
    {:ok, _} = Workers.register(@worker, @baseline, @sha)
    Fake.add_checkpoint(@worker, @baseline)
    Fake.drop_policy_writes(true)

    {result, log} = with_log(fn -> Cleaner.clean(@worker) end)

    assert result == {:error, :firewall_mismatch}
    assert log =~ "clean #{@worker}: failed at firewall (firewall_mismatch)"
    assert Fake.policy(@worker) == []
  end

  test "a worker without its baseline can't be cleaned, and the log names the step" do
    {:ok, _} = Workers.register("atavachron-worker-b", @baseline, @sha)

    {result, log} = with_log(fn -> Cleaner.clean("atavachron-worker-b") end)

    assert result == {:error, :not_found}
    assert log =~ "clean atavachron-worker-b: failed at find (not_found)"
  end

  test "a leftover that can't be deleted doesn't stop the worker; the next cleaning deletes it" do
    {:ok, _} = Workers.register(@worker, @baseline, @sha)
    base = Fake.add_checkpoint(@worker, @baseline)
    Fake.fail_deletes(:timeout)

    {result, log} = with_log(fn -> Cleaner.clean(@worker) end)

    assert result == :ok
    assert log =~ "clean #{@worker}: pre-restore checkpoint not deleted (v2: timeout)"
    assert Fake.policy(@worker) == Firewall.rules()

    assert {:ok, [%{comment: "pre-restore " <> _}, %{id: ^base}]} =
             SpriteClient.list_checkpoints(@worker)

    Fake.fail_deletes(nil)
    assert Cleaner.clean(@worker) == :ok
    assert {:ok, [%{id: ^base}]} = SpriteClient.list_checkpoints(@worker)
  end
end
