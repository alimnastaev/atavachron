defmodule Atavachron.RecordsTest do
  # SQLite allows one writer at a time, so these run serially.
  use Atavachron.DataCase, async: false

  alias Atavachron.Records.{Attempt, Run, Setting, Worker}

  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"

  setup do
    worker =
      %Worker{}
      |> Worker.changeset(%{
        name: "atavachron-worker-a",
        baseline_comment: "atavachron baseline flyctl 3c7f64a sealed",
        upstream_sha: @sha
      })
      |> Repo.insert!()

    run =
      %Run{}
      |> Run.changeset(%{
        issue_number: 1234,
        issue_title: "flyctl crashes on an empty config",
        issue_url: "https://github.com/superfly/flyctl/issues/1234",
        upstream_sha: @sha,
        triage: %{"reports_broken" => 0.91, "cli_side" => 0.84}
      })
      |> Repo.insert!()

    %{worker: worker, run: run}
  end

  defp attempt(run, worker, attrs) do
    Attempt.changeset(
      %Attempt{},
      Map.merge(%{run_id: run.id, worker_id: worker.id}, attrs)
    )
  end

  test "worker names must carry the harness token's prefix" do
    cs =
      Worker.changeset(%Worker{}, %{name: "atavachron", baseline_comment: "x", upstream_sha: "y"})

    assert %{name: ["has invalid format"]} = errors_on(cs)
  end

  test "states and labels are validated", %{worker: worker, run: run} do
    assert %{state: ["is invalid"]} = errors_on(Run.changeset(run, %{state: "merged"}))
    assert %{label: ["is invalid"]} = errors_on(attempt(run, worker, %{label: "D"}))
  end

  test "JSON columns round-trip", %{worker: worker, run: run} do
    evidence = %{"repro" => "pass", "new_failures" => [], "cross_exam" => %{"B" => 2}}

    inserted =
      run
      |> attempt(worker, %{label: "A", evidence: evidence, stripped: ["scanner/x_test.go"]})
      |> Repo.insert!()

    loaded = Repo.get!(Attempt, inserted.id)
    assert loaded.evidence == evidence
    assert loaded.stripped == ["scanner/x_test.go"]
    assert Repo.get!(Run, run.id).triage == %{"reports_broken" => 0.91, "cli_side" => 0.84}
    assert Repo.get!(Worker, worker.id).known_failures == []
  end

  test "one attempt per run, label and try", %{worker: worker, run: run} do
    assert {:ok, _} = run |> attempt(worker, %{label: "A"}) |> Repo.insert()
    assert {:error, cs} = run |> attempt(worker, %{label: "A"}) |> Repo.insert()
    assert %{run_id: ["has already been taken"]} = errors_on(cs)

    assert {:ok, _} =
             run
             |> attempt(worker, %{label: "A", try_number: 2})
             |> Repo.insert()
  end

  test "deleting a run deletes its attempts", %{worker: worker, run: run} do
    for label <- ~w(A B C), do: run |> attempt(worker, %{label: label}) |> Repo.insert!()
    assert Repo.aggregate(Attempt, :count) == 3

    Repo.delete!(run)
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "the concurrency limit stays between 0 and 3" do
    assert Setting.changeset(%Setting{}, %{concurrency_limit: 0}).valid?
    refute Setting.changeset(%Setting{}, %{concurrency_limit: 4}).valid?
  end
end
