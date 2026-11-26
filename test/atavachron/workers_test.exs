defmodule Atavachron.WorkersTest do
  use Atavachron.DataCase, async: false

  alias Atavachron.Records.Worker
  alias Atavachron.Workers

  @baseline "atavachron baseline flyctl 3c7f64a sealed"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"

  test "registering is safe to repeat, and the worker is ready" do
    assert {:ok, _} = Workers.register("atavachron-worker-a", @baseline, @sha)
    assert {:ok, _} = Workers.register("atavachron-worker-a", @baseline, @sha)
    assert Workers.ready_names() == ["atavachron-worker-a"]
  end

  test "only ready workers are offered" do
    {:ok, worker} = Workers.register("atavachron-worker-b", @baseline, @sha)
    {:ok, _} = worker |> Worker.changeset(%{status: "broken"}) |> Repo.update()
    assert Workers.ready_names() == []
  end
end
