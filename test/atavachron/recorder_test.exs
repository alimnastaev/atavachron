defmodule Atavachron.RecorderTest do
  use Atavachron.DataCase, async: false

  alias Atavachron.Recorder
  alias Atavachron.Records.{Attempt, Run}
  alias Atavachron.Workers

  @topic "recorder_test"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"

  setup do
    {:ok, worker} =
      Workers.register("atavachron-worker-a", "atavachron baseline flyctl 3c7f64a sealed", @sha)

    run =
      %Run{}
      |> Run.changeset(%{
        issue_number: 0,
        issue_title: "smoke test",
        issue_url: "https://github.com/superfly/flyctl",
        upstream_sha: @sha
      })
      |> Repo.insert!()

    recorder = start_supervised!({Recorder, name: :recorder_test, topic: @topic})
    %{worker: worker, run: run, recorder: recorder}
  end

  defp attempt!(ctx, state) do
    %Attempt{}
    |> Attempt.changeset(%{
      run_id: ctx.run.id,
      worker_id: ctx.worker.id,
      label: "A",
      state: state
    })
    |> Repo.insert!()
  end

  # Broadcasts an event, then waits until the recorder has handled it.
  defp event!(ctx, event) do
    Phoenix.PubSub.broadcast(Atavachron.PubSub, @topic, {:admission, event})
    :sys.get_state(ctx.recorder)
  end

  test "a killed attempt's running row is closed as killed", ctx do
    attempt = attempt!(ctx, "running")
    event!(ctx, {:killed, {ctx.run.id, "A"}})
    assert Repo.reload!(attempt).state == "killed"
  end

  test "a crash the attempt couldn't record is stored as failed, with its reason", ctx do
    attempt = attempt!(ctx, "running")
    event!(ctx, {:retrying, {ctx.run.id, "A"}, 2, "chaos"})
    assert %{state: "failed", error: "chaos"} = Repo.reload!(attempt)
  end

  test "rows the attempt already closed are left alone", ctx do
    attempt = attempt!(ctx, "finished")
    event!(ctx, {:killed, {ctx.run.id, "A"}})
    assert Repo.reload!(attempt).state == "finished"
  end
end
