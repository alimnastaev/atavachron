defmodule Atavachron.RunsSettleTest do
  # The Recorder runs in its own process and uses the database, so this is serial.
  use Atavachron.DataCase, async: false

  alias Atavachron.Records.{Attempt, Run}
  alias Atavachron.{Recorder, Runs, Workers}

  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"

  setup do
    {:ok, worker} =
      Workers.register("atavachron-worker-a", "atavachron baseline flyctl 3c7f64a sealed", @sha)

    %{worker: worker}
  end

  defp run!(attempt_count \\ 1) do
    %Run{attempt_count: attempt_count}
    |> Run.changeset(%{
      issue_number: 1,
      issue_title: "test",
      issue_url: "https://github.com/superfly/flyctl/issues/1",
      upstream_sha: @sha,
      state: "attempting"
    })
    |> Repo.insert!()
  end

  defp attempt!(run, worker, label, state, opts \\ []) do
    %Attempt{}
    |> Attempt.changeset(%{
      run_id: run.id,
      worker_id: worker.id,
      label: label,
      try_number: Keyword.get(opts, :try, 1),
      state: state,
      diff: Keyword.get(opts, :diff)
    })
    |> Repo.insert!()
  end

  defp state(run), do: Repo.get!(Run, run.id).state

  defp start_recorder(pending) do
    topic = "recorder-test-#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {Recorder, name: :"recorder_#{topic}", topic: topic, pending: fn _run_id -> pending end}
      )

    {pid, topic}
  end

  # Broadcasts to the test Recorder, then waits until it has handled the event.
  defp broadcast({pid, topic}, event) do
    Phoenix.PubSub.broadcast(Atavachron.PubSub, topic, {:admission, event})
    :sys.get_state(pid)
  end

  test "a finished attempt with a diff goes to fix review", %{worker: w} do
    run = run!()
    attempt!(run, w, "A", "finished", diff: "diff --git a/x b/x\n")
    assert Runs.settle(run.id, []) == {:ok, "fix_review"}
    assert state(run) == "fix_review"
  end

  test "attempts that finished without changing anything mean cannot reproduce",
       %{worker: w} do
    run = run!()
    attempt!(run, w, "A", "finished", diff: "")
    assert Runs.settle(run.id, []) == {:ok, "cannot_reproduce"}
  end

  test "no finished attempt fails the run with a short summary", %{worker: w} do
    run = run!()
    attempt!(run, w, "A", "killed")
    assert Runs.settle(run.id, []) == {:ok, "failed"}
    assert Repo.get!(Run, run.id).error == "no attempt finished (A killed)"
  end

  test "nothing moves while the controller holds an attempt or one never ran",
       %{worker: w} do
    run = run!(3)
    attempt!(run, w, "A", "finished", diff: "d")
    assert Runs.settle(run.id, ["B"]) == :pending
    assert Runs.settle(run.id, []) == :pending
    assert state(run) == "attempting"
  end

  test "the latest try counts: a retry that finished replaces the failed try", %{worker: w} do
    run = run!()
    attempt!(run, w, "A", "failed", try: 1)
    attempt!(run, w, "A", "finished", try: 2, diff: "d")
    assert Runs.settle(run.id, []) == {:ok, "fix_review"}
  end

  test "only attempting runs move, so settling twice is harmless", %{worker: w} do
    run = run!()
    attempt!(run, w, "A", "finished", diff: "d")
    assert Runs.settle(run.id, []) == {:ok, "fix_review"}
    assert Runs.settle(run.id, []) == :unchanged
  end

  test "after a restart, a run whose attempts never all ran fails; the rest settle",
       %{worker: w} do
    never_ran = run!()
    done = run!()
    attempt!(done, w, "A", "finished", diff: "d")

    Runs.recover_after_restart()

    assert state(done) == "fix_review"
    assert state(never_ran) == "failed"
    assert Repo.get!(Run, never_ran.id).error == "harness restarted before every attempt ran"
  end

  test "the Recorder settles a run on its attempt's final event", %{worker: w} do
    recorder = start_recorder({:ok, []})
    run = run!()
    attempt!(run, w, "A", "finished", diff: "d")

    broadcast(recorder, {:finished, {run.id, "A"}})
    assert state(run) == "fix_review"
  end

  test "the Recorder leaves a run alone while the controller still holds an attempt",
       %{worker: w} do
    recorder = start_recorder({:ok, ["A"]})
    run = run!()
    attempt!(run, w, "A", "running")

    broadcast(recorder, {:retrying, {run.id, "A"}, 2, "crash"})
    broadcast(recorder, {:failed, {run.id, "A"}, "crash"})
    assert state(run) == "attempting"
  end

  test "the Recorder settles nothing when it can't ask the controller", %{worker: w} do
    recorder = start_recorder(:unknown)
    run = run!()
    attempt!(run, w, "A", "finished", diff: "d")

    broadcast(recorder, {:finished, {run.id, "A"}})
    assert state(run) == "attempting"
  end
end
