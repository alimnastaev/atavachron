defmodule Atavachron.AttemptTest do
  # Uses the database and the named fake, so these run serially.
  use Atavachron.DataCase, async: false
  @moduletag :capture_log

  alias Atavachron.Attempt
  alias Atavachron.Records.Attempt, as: AttemptRecord
  alias Atavachron.Records.Run
  alias Atavachron.SpriteClient
  alias Atavachron.SpriteClient.Fake
  alias Atavachron.Workers

  @worker "atavachron-worker-a"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @baseline "atavachron baseline flyctl 3c7f64a sealed"
  @diff "diff --git a/README.md b/README.md\n+atavachron smoke test\n"
  @fixer_argv ["/bin/sh", "-c", "echo 'atavachron smoke test' >> README.md"]
  @fixer {:command, @fixer_argv}
  # The canary on a worker whose firewall works: curl couldn't resolve the host.
  @closed [{:out, "6\n"}, {:exit, 0}]
  # What the clean check prints on a clean worker: HEAD, and no changes.
  @clean [{:out, @sha <> "\n"}, {:exit, 0}]

  setup do
    start_supervised!(Fake)
    {:ok, _} = Workers.register(@worker, @baseline, @sha)
    Fake.add_checkpoint(@worker, @baseline)

    run =
      %Run{}
      |> Run.changeset(%{
        issue_number: 0,
        issue_title: "smoke test",
        issue_url: "https://github.com/superfly/flyctl",
        upstream_sha: @sha
      })
      |> Repo.insert!()

    %{run: run}
  end

  defp job(run, worker \\ @worker) do
    %{
      id: {run.id, "A"},
      run_id: run.id,
      label: "A",
      try: 1,
      worker: worker,
      upstream_sha: @sha,
      fixer: @fixer
    }
  end

  # Runs one attempt to its end and returns its exit reason.
  defp run_attempt(job) do
    Process.flag(:trap_exit, true)
    {:ok, pid} = Attempt.start_link(job)
    assert_receive {:EXIT, ^pid, reason}, 5_000
    reason
  end

  # The worker as the fake plays it: the firewall canary, the clean check, the
  # diff, and the fixer.
  defp script(fix_steps, check_steps \\ @clean, canary_steps \\ @closed) do
    Fake.script(fn _worker, argv ->
      case argv do
        ["/bin/sh", "-c", "curl " <> _] -> canary_steps
        ["/bin/sh", "-c", "git -c core.fsmonitor=false rev-parse" <> _] -> check_steps
        ["/bin/sh", "-c", "git add -A" <> _] -> [{:out, @diff}, {:exit, 0}]
        _fixer -> fix_steps
      end
    end)
  end

  # Every command the attempt ran on the worker, in order.
  defp commands, do: for({:spawn_sealed, _worker, argv, _env} <- Fake.calls(), do: argv)

  test "on a clean worker behind a working firewall: runs the fixer, stores the diff, never restores",
       %{run: run} do
    script([{:out, "fixed\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :normal

    record = Repo.get_by!(AttemptRecord, run_id: run.id, label: "A")
    assert %{state: "finished", diff: @diff, try_number: 1} = record
    assert record.output_tail =~ "fixed"
    assert record.evidence["firewall"] == "verified"

    assert [
             ["/bin/sh", "-c", "curl " <> _],
             ["/bin/sh", "-c", "# atavachron seal probe" <> _],
             ["/bin/sh", "-c", "git -c core.fsmonitor=false rev-parse" <> _],
             @fixer_argv,
             ["/bin/sh", "-c", "git add -A" <> _]
           ] = commands()

    refute Enum.any?(Fake.calls(), &match?({:restore_checkpoint, _, _}, &1))
    assert {:ok, [%{comment: @baseline}]} = SpriteClient.list_checkpoints(@worker)
  end

  test "an open firewall stops the attempt before anything else runs on the worker",
       %{run: run} do
    script([{:exit, 0}], @clean, [{:out, "0\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id).error ==
             "firewall: open: the canary reached example.com"

    assert [["/bin/sh", "-c", "curl " <> _]] = commands()
  end

  test "a canary that can't tell also stops it: the firewall must be proven closed",
       %{run: run} do
    script([{:exit, 0}], @clean, [{:out, "127\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id).error ==
             "firewall: canary inconclusive (curl exit 127)"

    refute @fixer_argv in commands()
  end

  test "an open seal stops the attempt before the fixer ever runs", %{run: run} do
    script([{:exit, 0}])

    Fake.seal([
      {:out, "sudo=open\nsocket=blocked\nCapEff:\t0000000000000000\nNoNewPrivs:\t0\n"},
      {:exit, 0}
    ])

    assert run_attempt(job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id).error ==
             "seal: open: sudo, no_new_privs"

    assert [
             ["/bin/sh", "-c", "curl " <> _],
             ["/bin/sh", "-c", "# atavachron seal probe" <> _]
           ] = commands()
  end

  test "a probe that can't tell also stops it: the seal must be proven", %{run: run} do
    script([{:exit, 0}])
    Fake.seal([{:out, "sudo=blocked\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id).error ==
             "seal: probe inconclusive (probe reported 1 of 4 facts)"

    refute @fixer_argv in commands()
  end

  test "a worker with changes in its repo is refused before the fixer runs, and retried",
       %{run: run} do
    script([{:exit, 0}], [{:out, @sha <> "\n M README.md\n?? scratch.txt\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :infra_error

    assert %{state: "failed", error: "clean_check: worker repo is not clean: 2 changed"} =
             Repo.get_by!(AttemptRecord, run_id: run.id)

    refute @fixer_argv in commands()
  end

  test "a worker whose repo moved off the upstream commit is refused", %{run: run} do
    script([{:exit, 0}], [{:out, String.duplicate("1", 40) <> "\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id).error ==
             "clean_check: worker repo is on 1111111, run needs 3c7f64a"

    refute @fixer_argv in commands()
  end

  test "a fixer that fails is recorded and not retried", %{run: run} do
    script([{:out, "no idea\n"}, {:exit, 1}])

    assert run_attempt(job(run)) == :normal
    assert %{state: "failed", error: "fix: exit 1"} = Repo.get_by!(AttemptRecord, run_id: run.id)
  end

  test "a worker on another upstream commit is never touched", %{run: run} do
    {:ok, _} = Workers.register("atavachron-worker-c", @baseline, String.duplicate("0", 40))

    assert run_attempt(job(run, "atavachron-worker-c")) == :infra_error
    assert Repo.get_by!(AttemptRecord, run_id: run.id).error =~ "baseline"
    assert commands() == []
  end

  # Attempt V of the reproduction gate: the verify fixer.
  alias Atavachron.Repro

  @boundary "ATAVACHRON-RUN-attempt"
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

  # Three verify runs in which TestSmoke ends with `action`.
  defp verify_output(action) do
    Enum.map_join(1..3, fn n ->
      events = [
        %{"Action" => "run", "Test" => "TestSmoke"},
        %{"Action" => "output", "Test" => "TestSmoke", "Output" => "    smoke_test.go:5: bug\n"},
        %{"Action" => action, "Test" => "TestSmoke"}
      ]

      Enum.join(["#{@boundary} run #{n}" | Enum.map(events, &Jason.encode!/1)], "\n") <> "\n"
    end)
  end

  defp verify_job(run) do
    {:ok, repro} = Repro.check_diff(@test_diff)
    %{job(run) | id: {run.id, "V"}, label: "V", fixer: {:verify, repro, @boundary}}
  end

  test "verify: the verdict is recorded as evidence of a finished attempt", %{run: run} do
    script([{:out, verify_output("fail")}, {:exit, 0}])
    job = verify_job(run)

    assert run_attempt(job) == :normal

    record = Repo.get_by!(AttemptRecord, run_id: run.id, label: "V")
    assert %{state: "finished", diff: @diff, output_tail: "    smoke_test.go:5: bug"} = record
    assert %{"verdict" => "reproduced", "runs" => [_, _, _]} = record.evidence["fixer"]

    {:verify, repro, _boundary} = job.fixer
    assert Repro.verify_argv(repro, @boundary) in commands()
  end

  test "verify: a test that doesn't apply is a verdict, not an infra error", %{run: run} do
    script([{:out, "error: patch failed: smoke_test.go:1\n"}, {:exit, 90}])

    assert run_attempt(verify_job(run)) == :normal

    assert %{
             "verdict" => "not_reproduced",
             "reason" => "the test diff didn't apply to a clean copy"
           } =
             Repo.get_by!(AttemptRecord, run_id: run.id, label: "V").evidence["fixer"]
  end

  test "verify: no Go in the sandbox is an infra error, so the controller retries", %{run: run} do
    script([{:exit, 91}])

    assert run_attempt(verify_job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id, label: "V").error ==
             "fix: go isn't on PATH in the sandbox"
  end

  # Fixes A, B and C against an approved test (step 5).
  defp go_runs(boundary, action) do
    Enum.map_join(1..3, fn n ->
      events = [
        %{"Action" => "run", "Test" => "TestSmoke"},
        %{"Action" => "output", "Test" => "TestSmoke", "Output" => "    smoke_test.go:5: bug\n"},
        %{"Action" => action, "Test" => "TestSmoke"}
      ]

      Enum.join(["#{boundary} run #{n}" | Enum.map(events, &Jason.encode!/1)], "\n") <> "\n"
    end)
  end

  defp script_fix(fix_diff, rerun_action, suite_steps, apply_steps \\ [{:exit, 0}]) do
    Fake.script(fn _worker, argv ->
      case argv do
        ["/bin/sh", "-c", "curl " <> _] ->
          @closed

        ["/bin/sh", "-c", "git -c core.fsmonitor=false rev-parse" <> _] ->
          @clean

        ["/bin/sh", "-c", "git add -A" <> _] ->
          [{:out, fix_diff}, {:exit, 0}]

        ["/bin/sh", "-c", "# atavachron apply test" <> _ | _] ->
          apply_steps

        ["/bin/sh", "-c", "# atavachron rerun" <> _ | _] ->
          [{:out, go_runs(List.last(argv), rerun_action)}, {:exit, 0}]

        ["/bin/sh", "-c", "# atavachron suite" <> _ | _] ->
          suite_steps

        _fixer ->
          [{:out, "fixed\n"}, {:exit, 0}]
      end
    end)
  end

  defp fix_job(run) do
    {:ok, repro} = Repro.check_diff(@test_diff)
    Map.merge(job(run), %{test: repro, strategy: "smallest change"})
  end

  test "fix against an approved test: the test goes in first; code checks the fix after",
       %{run: run} do
    script_fix(@diff, "pass", [{:out, ""}, {:exit, 0}])

    assert run_attempt(fix_job(run)) == :normal

    record = Repo.get_by!(AttemptRecord, run_id: run.id, label: "A")
    assert %{state: "finished", diff: @diff} = record

    assert %{
             "strategy" => "smallest change",
             "checks" => %{
               "approved_test" => %{"result" => "passes"},
               "package_tests" => %{"result" => "passes"},
               "test_untouched" => true
             }
           } = record.evidence

    assert [
             ["/bin/sh", "-c", "curl " <> _],
             ["/bin/sh", "-c", "# atavachron seal probe" <> _],
             ["/bin/sh", "-c", "git -c core.fsmonitor=false rev-parse" <> _],
             ["/bin/sh", "-c", "# atavachron apply test" <> _ | _],
             @fixer_argv,
             ["/bin/sh", "-c", "git add -A" <> _],
             ["/bin/sh", "-c", "# atavachron rerun" <> _ | _],
             ["/bin/sh", "-c", "# atavachron suite" <> _ | _]
           ] = commands()
  end

  test "fix against an approved test: a fix that fails the checks is evidence, not an error",
       %{run: run} do
    edits_test =
      "diff --git a/smoke_test.go b/smoke_test.go\n--- a/smoke_test.go\n+++ b/smoke_test.go\n"

    suite = Jason.encode!(%{"Action" => "fail", "Test" => "TestOther"}) <> "\n"
    script_fix(edits_test, "fail", [{:out, suite}, {:exit, 1}])

    assert run_attempt(fix_job(run)) == :normal

    assert %{
             "approved_test" => %{"result" => "fails"},
             "package_tests" => %{"result" => "fails", "failing" => ["TestOther"]},
             "test_untouched" => false
           } = Repo.get_by!(AttemptRecord, run_id: run.id, label: "A").evidence["checks"]
  end

  test "fix against an approved test: a test that doesn't apply stops it before the fixer",
       %{run: run} do
    script_fix(@diff, "pass", [{:exit, 0}], [{:out, "error: patch failed\n"}, {:exit, 1}])

    assert run_attempt(fix_job(run)) == :infra_error

    assert Repo.get_by!(AttemptRecord, run_id: run.id, label: "A").error ==
             "apply_test: the approved test didn't apply (exit 1)"

    refute @fixer_argv in commands()
  end

  test "replay of a chosen fix: its code goes onto the approved test, then the same checks",
       %{run: run} do
    {:ok, repro} = Repro.check_diff(@test_diff)

    code =
      "diff --git a/smoke.go b/smoke.go\n--- a/smoke.go\n+++ b/smoke.go\n@@ -1 +1 @@\n-a\n+b\n"

    script_fix(code, "pass", [{:out, ""}, {:exit, 0}])

    job =
      Map.merge(job(run), %{
        id: {run.id, "W"},
        label: "W",
        fixer: {:replay, code},
        test: repro,
        strategy: "replay of B"
      })

    assert run_attempt(job) == :normal

    record = Repo.get_by!(AttemptRecord, run_id: run.id, label: "W")
    assert %{state: "finished", diff: ^code} = record

    assert %{
             "strategy" => "replay of B",
             "checks" => %{"approved_test" => %{"result" => "passes"}, "test_untouched" => true}
           } = record.evidence

    assert ["/bin/sh", "-c", "# atavachron replay" <> _, "replay", ^code] =
             Enum.find(commands(), &match?([_, _, "# atavachron replay" <> _ | _], &1))
  end

  test "replay of a chosen fix that no longer applies is a failed attempt, not retried",
       %{run: run} do
    {:ok, repro} = Repro.check_diff(@test_diff)

    Fake.script(fn _worker, argv ->
      case argv do
        ["/bin/sh", "-c", "curl " <> _] ->
          @closed

        ["/bin/sh", "-c", "git -c core.fsmonitor=false rev-parse" <> _] ->
          @clean

        ["/bin/sh", "-c", "# atavachron replay" <> _ | _] ->
          [{:out, "error: patch failed\n"}, {:exit, 1}]

        _other ->
          [{:exit, 0}]
      end
    end)

    job =
      Map.merge(job(run), %{
        id: {run.id, "W"},
        label: "W",
        fixer: {:replay, "diff --git a/x.go b/x.go\n"},
        test: repro
      })

    assert run_attempt(job) == :normal

    assert %{state: "failed", error: "fix: the fix didn't apply to a clean copy (exit 1)"} =
             Repo.get_by!(AttemptRecord, run_id: run.id, label: "W")
  end

  # Choosing a fix again after its replay failed queues a new job whose tries
  # start at 1 (run 15, Nov 28: W tries 1 and 2 were on record, and the insert
  # crashed on the unique index). The new row continues the numbering.
  test "a later job for the same step continues the numbering and keeps earlier tries",
       %{run: run} do
    worker = Workers.get!(@worker)

    for n <- [1, 2] do
      %AttemptRecord{}
      |> AttemptRecord.changeset(%{
        run_id: run.id,
        worker_id: worker.id,
        label: "A",
        try_number: n,
        state: "failed",
        error: "diff: error"
      })
      |> Repo.insert!()
    end

    script([{:out, "fixed\n"}, {:exit, 0}])
    assert run_attempt(job(run)) == :normal

    rows =
      Repo.all(
        from(a in AttemptRecord,
          where: a.run_id == ^run.id and a.label == "A",
          order_by: a.try_number,
          select: {a.try_number, a.state, a.error}
        )
      )

    assert rows == [
             {1, "failed", "diff: error"},
             {2, "failed", "diff: error"},
             {3, "finished", nil}
           ]
  end
end
