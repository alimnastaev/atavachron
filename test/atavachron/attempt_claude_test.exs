defmodule Atavachron.AttemptClaudeTest do
  # Uses the database and the named fake, so these run serially.
  use Atavachron.DataCase, async: false
  @moduletag :capture_log

  alias Atavachron.Attempt
  alias Atavachron.Records.Attempt, as: AttemptRecord
  alias Atavachron.Records.Run
  alias Atavachron.SpriteClient.Fake
  alias Atavachron.Workers

  @worker "atavachron-worker-a"
  @claude "/home/sprite/.local/bin/claude"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @baseline "atavachron baseline flyctl 3c7f64a sealed"
  @diff "diff --git a/README.md b/README.md\n+atavachron claude smoke test\n"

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

  defp job(run) do
    %{
      id: {run.id, "A"},
      run_id: run.id,
      label: "A",
      try: 1,
      worker: @worker,
      upstream_sha: @sha,
      fixer: {:claude, "Append one line to README.md.", budget_usd: 0.25}
    }
  end

  defp result_line(fields) do
    %{
      "type" => "result",
      "subtype" => "success",
      "is_error" => false,
      "result" => "Done: added the line.",
      "total_cost_usd" => 0.0123,
      "num_turns" => 2,
      "duration_ms" => 9000
    }
    |> Map.merge(fields)
    |> Jason.encode!()
  end

  defp script(claude_steps) do
    Fake.script(fn _worker, argv ->
      case argv do
        ["/bin/sh", "-c", "curl " <> _] ->
          [{:out, "6\n"}, {:exit, 0}]

        ["/bin/sh", "-c", "git add -A" <> _] ->
          [{:out, @diff}, {:exit, 0}]

        ["/bin/sh", "-c", "git -c core.fsmonitor=false rev-parse" <> _] ->
          [{:out, "3c7f64a2740792d4bf5d30f91a8772ad22120c1f\n"}, {:exit, 0}]

        [@claude | _] ->
          claude_steps
      end
    end)
  end

  defp run_attempt(job) do
    Process.flag(:trap_exit, true)
    {:ok, pid} = Attempt.start_link(job)
    assert_receive {:EXIT, ^pid, reason}, 5_000
    reason
  end

  test "Claude runs sealed through the gateway with a budget, and its cost is stored",
       %{run: run} do
    script([{:out, ~s({"type":"system"}\n)}, {:out, result_line(%{}) <> "\n"}, {:exit, 0}])

    assert run_attempt(job(run)) == :normal

    record = Repo.get_by!(AttemptRecord, run_id: run.id)
    assert %{state: "finished", diff: @diff, output_tail: "Done: added the line."} = record

    assert record.evidence["fixer"] == %{
             "cost_usd" => 0.0123,
             "turns" => 2,
             "outcome" => "success",
             "duration_ms" => 9000
           }

    [{:spawn_sealed, @worker, argv, env}] =
      for {:spawn_sealed, _worker, [@claude | _], _env} = call <- Fake.calls(), do: call

    budget = Enum.find_index(argv, &(&1 == "--max-budget-usd"))
    assert Enum.slice(argv, budget, 2) == ["--max-budget-usd", "0.25"]
    assert {"ANTHROPIC_BASE_URL", "https://gateway.test/anthropic"} in env
    refute Enum.any?(env, fn {key, value} -> key == "ANTHROPIC_API_KEY" and value =~ "sk-" end)
  end

  test "Claude stopping on its budget is a failed fix, not retried", %{run: run} do
    script([
      {:out, result_line(%{"subtype" => "error_max_budget_usd", "is_error" => true}) <> "\n"},
      {:exit, 1}
    ])

    assert run_attempt(job(run)) == :normal

    assert %{state: "failed", error: "fix: error_max_budget_usd"} =
             Repo.get_by!(AttemptRecord, run_id: run.id)
  end

  test "no result from Claude is an infrastructure error, so it's retried", %{run: run} do
    script([{:out, "Error: connection refused\n"}, {:exit, 1}])

    assert run_attempt(job(run)) == :infra_error
    assert Repo.get_by!(AttemptRecord, run_id: run.id).error =~ "claude gave no result"
  end
end
