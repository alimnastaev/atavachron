defmodule Atavachron.Runs do
  @moduledoc """
  Creating runs and queueing their attempts, and settling runs whose fix
  attempts have ended. The reproduction gate's part of a run's life is in
  `Atavachron.Gate`.
  """
  alias Atavachron.{Admission, Gate, Issues, Prompts, Repo, Workers}
  alias Atavachron.Records.Run
  alias Atavachron.Records.Attempt
  import Ecto.Query

  @attempt_timeout :timer.minutes(20)
  @dry_run_budget_usd 1.0

  @claude_smoke_prompt """
  Append exactly one line to the end of README.md: atavachron claude smoke test
  Change nothing else and don't run any commands.
  """

  @doc "A smoke run with a scripted fixer: checks the whole path without any AI."
  def smoke!(worker_name \\ "atavachron-worker-a") do
    enqueue_smoke!(
      worker_name,
      {:command, ["/bin/sh", "-c", "echo 'atavachron smoke test' >> README.md"]}
    )
  end

  @doc "A smoke run with Claude as the fixer, capped at $0.30."
  def claude_smoke!(worker_name \\ "atavachron-worker-a") do
    enqueue_smoke!(worker_name, {:claude, @claude_smoke_prompt, budget_usd: 0.30})
  end

  @doc """
  The dry run: one Claude attempt (A) on one real flyctl issue. Takes the issue
  `Issues.preview/1` returned, so what runs is exactly what a person read, even
  if the issue changes on GitHub afterwards. It skips the reproduction gate
  (`Atavachron.Gate`) and has no judge: the diff is for a person to read, and
  nothing is ever posted.
  Options: `:worker` ("atavachron-worker-a"), `:budget_usd` (1.0).
  """
  def dry_run(%Issues{} = issue, opts \\ []) do
    {run, job} = prepare_dry_run(issue, opts)
    :ok = Admission.enqueue(job)
    {:ok, run}
  end

  @doc false
  def prepare_dry_run(%Issues{} = issue, opts \\ []) do
    worker = Workers.get!(Keyword.get(opts, :worker, "atavachron-worker-a"))
    budget = Keyword.get(opts, :budget_usd, @dry_run_budget_usd)
    prompt = Prompts.fix(issue, worker.upstream_sha)

    run =
      insert_run!(issue, worker.upstream_sha, prompt,
        state: "attempting",
        reviewed_by: "a person, before the run (dry run)",
        checks: Keyword.get(opts, :checks)
      )

    job = %{
      id: {run.id, "A"},
      run_id: run.id,
      label: "A",
      upstream_sha: run.upstream_sha,
      fixer: {:claude, prompt, budget_usd: budget},
      timeout: @attempt_timeout
    }

    {run, job}
  end

  @doc false
  # Both entry points (the dry run and Gate.start/2) create a run this way: the
  # issue, the exact prompt Claude gets and its hash, and the triage checks.
  def insert_run!(%Issues{} = issue, upstream_sha, prompt, opts) do
    %Run{}
    |> Run.changeset(%{
      issue_number: issue.number,
      issue_title: issue.title,
      issue_url: issue.url,
      upstream_sha: upstream_sha,
      state: Keyword.fetch!(opts, :state)
    })
    |> Ecto.Changeset.put_change(:triage, %{
      "intake" => %{
        "issue_sha256" => issue.sha256,
        "issue_updated_at" => issue.updated_at,
        "hidden" => issue.hidden,
        "prompt" => prompt,
        "prompt_sha256" => Base.encode16(:crypto.hash(:sha256, prompt), case: :lower),
        "reviewed_by" => Keyword.fetch!(opts, :reviewed_by)
      }
    })
    |> put_checks(Keyword.get(opts, :checks))
    |> Repo.insert!()
  end

  @labels ~w(A B C)
  @final ~w(finished failed killed timed_out)

  @doc """
  Moves a run out of "attempting" once every expected attempt has a final
  result and the controller holds nothing more for it. `pending` lists the
  labels the controller still has queued or running for this run: a failed try
  may be about to retry.

    * an attempt finished with a diff: "fix_review", a person reads it;
    * attempts finished but none changed anything: "cannot_reproduce";
    * no attempt finished: "failed", with a short summary.

  Only runs still "attempting" move, so calling it twice is harmless.
  """
  @spec settle(pos_integer(), [String.t()]) :: {:ok, String.t()} | :pending | :unchanged
  def settle(run_id, pending) do
    with %Run{state: "attempting"} = run <- Repo.get(Run, run_id),
         [] <- pending,
         {:ok, latest} <- latest_attempts(run) do
      {state, error} = outcome(latest, run)
      move(run_id, state, error)
    else
      [_ | _] -> :pending
      :incomplete -> :pending
      _not_attempting -> :unchanged
    end
  end

  @doc """
  At boot, right after stale attempts are closed. The controller's queue did
  not survive the restart, so every run still "attempting" settles with nothing
  pending, and one whose attempts never all ran is failed instead of waiting
  forever. Runs still in the reproduction gate recover the same way
  (`Gate.recover_after_restart/0`).
  """
  @spec recover_after_restart() :: [term()]
  def recover_after_restart do
    attempting =
      from(r in Run, where: r.state == "attempting", select: r.id)
      |> Repo.all()
      |> Enum.map(fn run_id ->
        case settle(run_id, []) do
          :pending -> move(run_id, "failed", "harness restarted before every attempt ran")
          other -> other
        end
      end)

    attempting ++ Gate.recover_after_restart()
  end

  defp latest_attempts(run) do
    expected = Enum.take(@labels, run.attempt_count)

    # Ordered by try, so a later try replaces an earlier one for its label.
    latest =
      from(a in Attempt, where: a.run_id == ^run.id, order_by: [asc: a.try_number])
      |> Repo.all()
      |> Map.new(&{&1.label, &1})
      |> Map.take(expected)

    if map_size(latest) == length(expected) and
         Enum.all?(Map.values(latest), &(&1.state in @final)) do
      {:ok, Map.values(latest)}
    else
      :incomplete
    end
  end

  @doc """
  Whether a fix attempt on a gate run passes the checks: it finished with a
  change, the approved test passes in all 3 runs, and the test is untouched.
  The package's own tests are for the judge to compare, not a gate here.
  """
  def qualifies?(%Attempt{state: "finished", diff: diff, evidence: %{"checks" => checks}})
      when diff not in [nil, ""] do
    match?(%{"approved_test" => %{"result" => "passes"}, "test_untouched" => true}, checks)
  end

  def qualifies?(_attempt), do: false

  # A gate run: some fix must pass the checks on the approved test.
  defp outcome(attempts, %Run{repro: %{"test" => _}}) do
    if Enum.any?(attempts, &qualifies?/1),
      do: {"judging", nil},
      else: {"failed", "no fix passed the checks (#{fix_summary(attempts)})"}
  end

  defp outcome(attempts, _run), do: outcome(attempts)

  defp fix_summary(attempts) do
    attempts |> Enum.sort_by(& &1.label) |> Enum.map_join(", ", &fix_verdict/1)
  end

  defp fix_verdict(%Attempt{label: label, state: "finished"} = attempt) do
    checks = Map.get(attempt.evidence || %{}, "checks") || %{}

    cond do
      attempt.diff in [nil, ""] -> "#{label}: no change"
      checks["test_untouched"] == false -> "#{label}: edited the test"
      get_in(checks, ["approved_test", "result"]) != "passes" -> "#{label}: test still fails"
      true -> "#{label}: passed"
    end
  end

  defp fix_verdict(%Attempt{label: label, state: state}), do: "#{label} #{state}"

  defp outcome(attempts) do
    finished = Enum.filter(attempts, &(&1.state == "finished"))

    cond do
      Enum.any?(finished, &(&1.diff not in [nil, ""])) -> {"fix_review", nil}
      finished != [] -> {"cannot_reproduce", nil}
      true -> {"failed", "no attempt finished (#{summary(attempts)})"}
    end
  end

  defp summary(attempts) do
    attempts |> Enum.sort_by(& &1.label) |> Enum.map_join(", ", &"#{&1.label} #{&1.state}")
  end

  defp move(run_id, state, error) do
    {count, _} =
      from(r in Run, where: r.id == ^run_id and r.state == "attempting")
      |> Repo.update_all(set: [state: state, error: error, updated_at: DateTime.utc_now()])

    if count == 1, do: {:ok, state}, else: :unchanged
  end

  defp put_checks(changeset, nil), do: changeset

  defp put_checks(changeset, checks),
    do: Ecto.Changeset.update_change(changeset, :triage, &Map.put(&1, "checks", checks))

  defp enqueue_smoke!(worker_name, fixer) do
    worker = Workers.get!(worker_name)

    run =
      %Run{}
      |> Run.changeset(%{
        issue_number: 0,
        issue_title: "smoke test",
        issue_url: "https://github.com/superfly/flyctl",
        upstream_sha: worker.upstream_sha,
        state: "attempting"
      })
      |> Repo.insert!()

    :ok =
      Admission.enqueue(%{
        id: {run.id, "A"},
        run_id: run.id,
        label: "A",
        upstream_sha: run.upstream_sha,
        fixer: fixer,
        timeout: @attempt_timeout
      })

    run
  end
end
