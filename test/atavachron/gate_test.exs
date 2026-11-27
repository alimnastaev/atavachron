defmodule Atavachron.GateTest do
  # Uses the database and starts a Recorder, so these run serially.
  use Atavachron.DataCase, async: false
  @moduletag :capture_log

  alias Atavachron.{Gate, Issues, Recorder, Runs, Workers}
  alias Atavachron.Records.{Attempt, Run}

  @worker "atavachron-worker-a"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @issue %Issues{
    number: 5491,
    title: "HAR files are world-readable",
    body: "flyctl writes HAR files with mode 0644.",
    url: "issue-url",
    sha256: "s"
  }

  @test_diff """
  diff --git a/smoke_test.go b/smoke_test.go
  new file mode 100644
  index 0000000..1111111
  --- /dev/null
  +++ b/smoke_test.go
  @@ -0,0 +1,5 @@
  +package main
  +
  +import "testing"
  +
  +func TestSmoke(t *testing.T) { t.Fatal("bug") }
  """

  @other_file """
  diff --git a/smoke.har b/smoke.har
  new file mode 100644
  index 0000000..2222222
  --- /dev/null
  +++ b/smoke.har
  @@ -0,0 +1 @@
  +{}
  """

  @reproduced %{
    "verdict" => "reproduced",
    "runs" => ["assertion_failure", "assertion_failure", "assertion_failure"],
    "failure" => "    smoke_test.go:5: bug"
  }

  setup do
    {:ok, worker} = Workers.register(@worker, "atavachron baseline flyctl 3c7f64a sealed", @sha)
    test_pid = self()

    enqueue = fn job ->
      send(test_pid, {:enqueued, job})
      :ok
    end

    {:ok, run} = Gate.start(@issue, enqueue: enqueue)
    %{run: run, worker: worker, enqueue: enqueue}
  end

  defp attempt!(run, worker, label, attrs) do
    now = DateTime.utc_now()

    base = %{
      run_id: run.id,
      worker_id: worker.id,
      label: label,
      try_number: 1,
      state: "finished",
      started_at: now,
      finished_at: now
    }

    %Attempt{} |> Attempt.changeset(Map.merge(base, attrs)) |> Repo.insert!()
  end

  # R wrote the test, and V is queued.
  defp verifying(%{run: run, worker: worker, enqueue: enqueue}) do
    attempt!(run, worker, "R", %{diff: @test_diff})
    {:ok, :verifying} = Gate.advance(run.id, [], enqueue)
  end

  # ...and V verified it: the run waits for a person.
  defp in_review(%{run: run, worker: worker, enqueue: enqueue} = ctx) do
    verifying(ctx)
    attempt!(run, worker, "V", %{diff: @test_diff, evidence: %{"fixer" => @reproduced}})
    {:ok, "repro_review"} = Gate.advance(run.id, [], enqueue)
  end

  test "start: the run is reproducing, and R asks Claude for a test, not a fix", %{run: run} do
    stored = Repo.get!(Run, run.id)
    assert %{state: "reproducing", repro: repro} = stored
    assert repro == %{}

    run_id = run.id
    assert_received {:enqueued, %{id: {^run_id, "R"}, fixer: {:claude, prompt, budget_usd: 1.0}}}
    assert prompt =~ "Add exactly one new Go test function"
    assert stored.triage["intake"]["prompt"] == prompt
  end

  test "R wrote one test: V is queued with it, exactly once", %{run: run} = ctx do
    verifying(ctx)

    assert_received {:enqueued,
                     %{label: "V", fixer: {:verify, %{test: "TestSmoke"}, "ATAVACHRON-RUN-" <> _}}}

    assert %{state: "reproducing", repro: %{"test" => "TestSmoke", "diff" => @test_diff}} =
             Repo.get!(Run, run.id)

    assert Gate.advance(run.id, [], ctx.enqueue) == :pending
    refute_received {:enqueued, %{label: "V"}}
  end

  test "R's diff is refused: cannot_reproduce, with the reason, and no V",
       %{run: run, worker: worker, enqueue: enqueue} do
    attempt!(run, worker, "R", %{diff: @test_diff <> @other_file})

    assert Gate.advance(run.id, [], enqueue) == {:ok, "cannot_reproduce"}
    assert Repo.get!(Run, run.id).error == "only _test.go files may change, not smoke.har"
    refute_received {:enqueued, %{label: "V"}}
  end

  test "R that didn't finish fails the run", %{run: run, worker: worker, enqueue: enqueue} do
    attempt!(run, worker, "R", %{state: "failed", error: "fix: error_max_budget_usd"})

    assert Gate.advance(run.id, [], enqueue) == {:ok, "failed"}
    assert Repo.get!(Run, run.id).error == "R failed: fix: error_max_budget_usd"
  end

  test "nothing moves while the controller still holds an attempt for the run",
       %{run: run, worker: worker, enqueue: enqueue} do
    attempt!(run, worker, "R", %{state: "failed", error: "fix: HTTP 502"})

    assert Gate.advance(run.id, ["R"], enqueue) == :pending
    assert Repo.get!(Run, run.id).state == "reproducing"
  end

  test "V reproduced the bug with exactly R's test: the run waits for a person",
       %{run: run} = ctx do
    in_review(ctx)

    assert %{state: "repro_review", error: nil, repro: repro} = Repo.get!(Run, run.id)

    assert %{
             "test" => "TestSmoke",
             "package" => ".",
             "verdict" => "reproduced",
             "failure" => "    smoke_test.go:5: bug"
           } = repro
  end

  test "V's verdict is no: cannot_reproduce, with V's reason",
       %{run: run, worker: worker, enqueue: enqueue} = ctx do
    verifying(ctx)
    reason = "the test passes on the original code, so it doesn't show the bug"
    verdict = %{"verdict" => "not_reproduced", "reason" => reason}
    attempt!(run, worker, "V", %{diff: @test_diff, evidence: %{"fixer" => verdict}})

    assert Gate.advance(run.id, [], enqueue) == {:ok, "cannot_reproduce"}
    assert %{error: ^reason, repro: %{"verdict" => "not_reproduced"}} = Repo.get!(Run, run.id)
  end

  test "a test that changed the repository while it ran doesn't count",
       %{run: run, worker: worker, enqueue: enqueue} = ctx do
    verifying(ctx)

    attempt!(run, worker, "V", %{
      diff: @test_diff <> @other_file,
      evidence: %{"fixer" => @reproduced}
    })

    assert Gate.advance(run.id, [], enqueue) == {:ok, "cannot_reproduce"}
    assert Repo.get!(Run, run.id).error == "the test changed the repository while it ran"
  end

  test "reject: only a run in review, which ends as cannot_reproduce", %{run: run} = ctx do
    assert Gate.reject(run.id) == :unchanged

    in_review(ctx)
    assert Gate.reject(run.id) == {:ok, "cannot_reproduce"}
    assert %{state: "cannot_reproduce", error: "rejected by reviewer"} = Repo.get!(Run, run.id)
    assert Gate.reject(run.id) == :unchanged
  end

  test "at boot, a reproducing run that can't move on fails instead of waiting forever",
       %{run: run, worker: worker} do
    # R finished, but V was never queued: the harness died in between.
    attempt!(run, worker, "R", %{diff: @test_diff})
    # This run's R was still queued: the controller's queue is gone.
    {:ok, lost} = Gate.start(@issue, enqueue: fn _job -> :ok end)

    Gate.recover_after_restart()

    assert %{state: "failed", error: "harness restarted before the test was verified"} =
             Repo.get!(Run, run.id)

    assert %{state: "failed", error: "harness restarted during reproduction"} =
             Repo.get!(Run, lost.id)
  end

  test "runs that aren't reproducing are left to Runs.settle", %{enqueue: enqueue} do
    {dry, _job} = Runs.prepare_dry_run(@issue)
    assert Gate.advance(dry.id, [], enqueue) == :unchanged
  end

  test "the Recorder moves a reproducing run on after R's final event",
       %{run: run, worker: worker} do
    test_pid = self()

    start_supervised!(
      {Recorder,
       name: :gate_test_recorder,
       topic: "gate-test",
       pending: fn _run_id -> {:ok, []} end,
       enqueue: fn job ->
         send(test_pid, {:enqueued, job})
         :ok
       end}
    )

    attempt!(run, worker, "R", %{diff: @test_diff})
    event = {:admission, {:finished, {run.id, "R"}}}
    Phoenix.PubSub.broadcast(Atavachron.PubSub, "gate-test", event)

    assert_receive {:enqueued, %{label: "V"}}, 1_000
  end
end
