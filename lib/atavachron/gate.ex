defmodule Atavachron.Gate do
  @moduledoc """
  The reproduction gate, and the choice that follows it: before anyone tries a
  fix, a run proves the bug with one failing test, a person approves that test,
  and later a person chooses the fix.

    1. `start/2`: the run starts "reproducing", and attempt R asks Claude for
       one failing test and no fix.
    2. When R ends, `Repro.check_diff/1` must accept its diff. Then attempt V
       applies that test to a freshly cleaned worker and runs it three times.
       If the check refuses it, the run is "cannot_reproduce", with the reason.
    3. When V ends, the run moves to "repro_review" only if the verdict is
       "reproduced" and V's diff is the same change as R's: the test changed nothing else
       while it ran. Anything else is "cannot_reproduce", with the reason.
    4. A person decides. `reject/1` ends the run as "cannot_reproduce".
       `approve/2` moves it to "attempting" and queues fix attempts A, B and C,
       each with one approach and the approved test applied first;
       `Runs.settle/2` moves it to "judging" if any fix passes the checks.
    5. A person chooses one of the fixes that passed (`choose/3`). Its changes
       to non-test .go files are replayed on a clean worker on top of the
       approved test (attempt W, no AI), with the same checks. A passing replay
       moves the run to "fix_review"; a failing one sends it back to choosing,
       with the reason. The checks the fixes ran on their own workers are
       provisional; the replay's are the evidence a PR rests on.

  R, V or W ending without finishing (killed, timed out, or failing on
  infrastructure after its retries) fails the run, or for W, sends it back to
  choosing. The Recorder calls `advance/3` after every final attempt event.
  Calling it twice is harmless: every move starts from a known state, and V is
  queued at most once, because only the call that fills the run's empty `repro`
  queues it.
  """
  import Ecto.Query

  alias Atavachron.{Admission, Issues, Prompts, Repo, Repro, Runs, Workers}
  alias Atavachron.Records.{Attempt, Run}

  @attempt_timeout :timer.minutes(20)
  @budget_usd 1.0
  # A fix attempt: Claude's fix (up to 15 minutes), then the checks (up to 15).
  @fix_attempt_timeout :timer.minutes(40)
  # A replay: apply, then the checks (up to 15), no AI.
  @replay_timeout :timer.minutes(30)
  @approaches [
    {"A", :smallest, "smallest change"},
    {"B", :root_cause, "root cause"},
    {"C", :two_hypotheses, "two hypotheses"}
  ]
  @final ~w(finished failed killed timed_out)

  @doc """
  Starts a run on a previewed bug report: "reproducing", with attempt R queued.
  Options: `:worker` ("atavachron-worker-a"), `:budget_usd` (1.0), `:checks`
  (the triage record) and `:enqueue` (the controller's).
  """
  @spec start(Issues.t(), keyword()) :: {:ok, %Run{}}
  def start(%Issues{} = issue, opts \\ []) do
    worker = Workers.get!(Keyword.get(opts, :worker, "atavachron-worker-a"))
    prompt = Prompts.reproduce(issue, worker.upstream_sha)

    run =
      Runs.insert_run!(issue, worker.upstream_sha, prompt,
        state: "reproducing",
        reviewed_by: "a person, before the run",
        checks: Keyword.get(opts, :checks)
      )

    :ok =
      enqueuer(opts).(%{
        id: {run.id, "R"},
        run_id: run.id,
        label: "R",
        upstream_sha: run.upstream_sha,
        fixer: {:claude, prompt, budget_usd: Keyword.get(opts, :budget_usd, @budget_usd)},
        timeout: @attempt_timeout
      })

    {:ok, run}
  end

  @doc """
  Moves a run on after one of its attempts ended: a "reproducing" run (R or V),
  or a "judging" run whose chosen fix is being replayed (W). `pending` is what
  the controller still holds for the run. `enqueue` queues V; at boot it's nil,
  because the controller's queue is gone. Returns `{:ok, state}`,
  `{:ok, :verifying}` when V was queued, `:pending`, or `:unchanged` for any
  other run.
  """
  @spec advance(pos_integer(), [String.t()], (map() -> term()) | nil) ::
          {:ok, String.t() | :verifying} | :pending | :unchanged
  def advance(run_id, pending, enqueue) do
    case Repo.get(Run, run_id) do
      %Run{state: "reproducing"} = run ->
        reproducing(run, pending, enqueue)

      %Run{state: "judging", winner_label: label} = run when is_binary(label) ->
        replayed(run, pending)

      _other ->
        :unchanged
    end
  end

  @doc """
  A person approves the test: the run moves to "attempting" and fix attempts
  A, B and C are queued, each with one approach and the approved test applied
  first. The fixes see the bug report exactly as the person reviewed it.
  Options: `:enqueue` (the controller's) and `:budget_usd` (1.0 per attempt).

  Returns `{:ok, "attempting"}`, `:unchanged` for a run that isn't waiting for
  review, or `{:error, reason}`: `:no_bug_report_text`, `:no_approved_test`,
  `:not_queued` (the controller is down; the test waits for review again) or
  `:partly_queued` (the run is failed).
  """
  @spec approve(pos_integer(), keyword()) ::
          {:ok, String.t()} | :unchanged | {:error, atom()}
  def approve(run_id, opts \\ []) do
    with %Run{state: "repro_review"} = run <- Repo.get(Run, run_id),
         {:ok, text} <- reviewed(run),
         {:ok, repro} <- approved_test(run.repro),
         :ok <- to_attempting(run) do
      queue_fixes(run, fix_jobs(run, text, repro, opts), enqueuer(opts))
    else
      {:error, reason} -> {:error, reason}
      _not_in_review -> :unchanged
    end
  end

  @doc """
  A person chooses the winning fix of a run in "judging". Only a fix that
  passed the checks can be chosen. Its code (`Repro.code_only/1`) is replayed on
  a clean worker on top of the approved test: attempt W, no AI, the same checks.
  Options: `:enqueue` (the controller's).

  Returns `{:ok, label}`, `:unchanged` for a run that isn't waiting for a
  choice, or `{:error, reason}`: `:not_qualified`, `:no_code_change`,
  `:no_approved_test` or `:not_queued` (nothing is chosen).
  """
  @spec choose(pos_integer(), String.t(), keyword()) ::
          {:ok, String.t()} | :unchanged | {:error, atom()}
  def choose(run_id, label, opts \\ []) when label in ~w(A B C) do
    with %Run{state: "judging", winner_label: nil} = run <- Repo.get(Run, run_id),
         {:ok, fix} <- qualified_fix(run_id, label),
         {:ok, code} <- code_change(fix.diff),
         {:ok, repro} <- approved_test(run.repro),
         :ok <- claim_winner(run.id, label) do
      job = %{
        id: {run.id, "W"},
        run_id: run.id,
        label: "W",
        upstream_sha: run.upstream_sha,
        fixer: {:replay, code},
        test: repro,
        strategy: "replay of #{label}",
        timeout: @replay_timeout
      }

      if queued?(enqueuer(opts), job) do
        {:ok, label}
      else
        release_winner(run.id, nil)
        {:error, :not_queued}
      end
    else
      {:error, reason} -> {:error, reason}
      _not_choosable -> :unchanged
    end
  end

  @doc "A person rejects the test: the run ends as cannot_reproduce, \"rejected by reviewer\"."
  @spec reject(pos_integer()) :: {:ok, String.t()} | :unchanged
  def reject(run_id) do
    {count, _} =
      from(r in Run, where: r.id == ^run_id and r.state == "repro_review")
      |> Repo.update_all(
        set: [
          state: "cannot_reproduce",
          error: "rejected by reviewer",
          updated_at: DateTime.utc_now()
        ]
      )

    if count == 1, do: {:ok, "cannot_reproduce"}, else: :unchanged
  end

  @doc """
  At boot, right after stale attempts are closed (`Runs.recover_after_restart/0`
  calls it). The controller's queue didn't survive, so a reproducing run that
  can't move on from its ended attempts fails instead of waiting forever, and a
  replay that didn't finish sends its run back to choosing.
  """
  @spec recover_after_restart() :: [term()]
  def recover_after_restart do
    reproducing =
      from(r in Run, where: r.state == "reproducing", select: r.id)
      |> Repo.all()
      |> Enum.map(fn run_id ->
        case advance(run_id, [], nil) do
          :pending -> move(run_id, "failed", "harness restarted during reproduction", nil)
          other -> other
        end
      end)

    replaying =
      from(r in Run, where: r.state == "judging" and not is_nil(r.winner_label))
      |> Repo.all()
      |> Enum.map(fn run ->
        w = latest_replay(run.id)

        if w && w.state in @final && Runs.qualifies?(w),
          do: winner_replayed(run),
          else:
            release_winner(run.id, "harness restarted during the replay of #{run.winner_label}")
      end)

    reproducing ++ replaying
  end

  defp enqueuer(opts), do: Keyword.get(opts, :enqueue, &Admission.enqueue/1)

  defp reproducing(_run, [_ | _], _enqueue), do: :pending

  defp reproducing(run, [], enqueue) do
    latest = latest_attempts(run.id)

    cond do
      final?(latest["V"]) -> verified(run, latest["V"])
      final?(latest["R"]) and unclaimed?(run.repro) -> reproduced(run, latest["R"], enqueue)
      true -> :pending
    end
  end

  # Ordered by try, so a later try replaces an earlier one for its label.
  defp latest_attempts(run_id) do
    from(a in Attempt,
      where: a.run_id == ^run_id and a.label in ["R", "V"],
      order_by: [asc: a.try_number, asc: a.id]
    )
    |> Repo.all()
    |> Map.new(&{&1.label, &1})
  end

  defp final?(%Attempt{state: state}), do: state in @final
  defp final?(nil), do: false

  # No test recorded yet: a new run starts with an empty repro map.
  defp unclaimed?(repro), do: repro in [nil, %{}]

  # R ended: its test is checked, then V is queued, or the run ends.
  defp reproduced(run, %Attempt{state: "finished"} = r, enqueue) do
    case Repro.check_diff(r.diff) do
      {:ok, repro} -> queue_verify(run, repro, enqueue)
      {:error, reason} -> move(run.id, "cannot_reproduce", reason, %{"reason" => reason})
    end
  end

  defp reproduced(run, r, _enqueue), do: move(run.id, "failed", ended(r), nil)

  # At boot nothing can be queued, so the run fails like any interrupted one.
  defp queue_verify(run, _repro, nil),
    do: move(run.id, "failed", "harness restarted before the test was verified", nil)

  defp queue_verify(run, repro, enqueue) do
    record = %{"test" => repro.test, "package" => repro.package, "diff" => repro.diff}

    {claimed, _} =
      from(r in Run,
        where:
          r.id == ^run.id and r.state == "reproducing" and
            (is_nil(r.repro) or r.repro == ^%{})
      )
      |> Repo.update_all(set: [repro: record, updated_at: DateTime.utc_now()])

    job = %{
      id: {run.id, "V"},
      run_id: run.id,
      label: "V",
      upstream_sha: run.upstream_sha,
      fixer: {:verify, repro, Repro.boundary()},
      timeout: @attempt_timeout
    }

    cond do
      claimed != 1 -> :unchanged
      queued?(enqueue, job) -> {:ok, :verifying}
      true -> move(run.id, "failed", "couldn't queue the verification", nil)
    end
  end

  defp queued?(enqueue, job) do
    enqueue.(job) == :ok
  catch
    :exit, _down -> false
  end

  # V ended: the verdict must be "reproduced", and V's diff the same change as
  # R's (`Repro.same_change?/2`).
  defp verified(run, %Attempt{state: "finished"} = v) do
    verdict = Map.get(v.evidence || %{}, "fixer") || %{}
    record = Map.merge(run.repro || %{}, Map.take(verdict, ~w(verdict reason runs failure)))

    cond do
      verdict["verdict"] != "reproduced" ->
        reason = verdict["reason"] || "the test didn't reproduce the bug"
        move(run.id, "cannot_reproduce", reason, record)

      not Repro.same_change?(v.diff, record["diff"]) ->
        reason = "the test changed the repository while it ran"

        move(
          run.id,
          "cannot_reproduce",
          reason,
          Map.merge(record, %{"verdict" => "not_reproduced", "reason" => reason})
        )

      true ->
        move(run.id, "repro_review", nil, record)
    end
  end

  defp verified(run, v), do: move(run.id, "failed", ended(v), nil)

  defp ended(%Attempt{label: label, state: state, error: nil}), do: "#{label} #{state}"

  defp ended(%Attempt{label: label, state: state, error: error}),
    do: "#{label} #{state}: #{error}"

  defp move(run_id, state, error, repro) do
    set = [state: state, error: error, updated_at: DateTime.utc_now()]
    set = if repro, do: [{:repro, repro} | set], else: set

    {count, _} =
      from(r in Run, where: r.id == ^run_id and r.state == "reproducing")
      |> Repo.update_all(set: set)

    if count == 1, do: {:ok, state}, else: :unchanged
  end

  defp reviewed(%Run{triage: %{"intake" => %{"prompt" => prompt}}}) do
    case Prompts.reviewed_text(prompt) do
      {:ok, text} -> {:ok, text}
      :error -> {:error, :no_bug_report_text}
    end
  end

  defp reviewed(_run), do: {:error, :no_bug_report_text}

  # The test as it was approved. Not re-checked: rules added since (like the
  # source-reading rule) apply to new tests, not to one already reviewed.
  defp approved_test(%{"test" => test, "package" => package, "diff" => diff})
       when is_binary(test) and is_binary(package) and is_binary(diff),
       do: {:ok, %{test: test, package: package, diff: diff}}

  defp approved_test(_repro), do: {:error, :no_approved_test}

  defp to_attempting(run) do
    now = DateTime.utc_now()
    approved = Map.put(run.repro, "approved_at", DateTime.to_iso8601(now))

    {count, _} =
      from(r in Run, where: r.id == ^run.id and r.state == "repro_review")
      |> Repo.update_all(
        set: [state: "attempting", attempt_count: 3, repro: approved, updated_at: now]
      )

    if count == 1, do: :ok, else: :unchanged
  end

  defp fix_jobs(run, text, repro, opts) do
    target = %{test: repro.test, package: repro.package, files: Repro.changed_paths(repro.diff)}
    budget = Keyword.get(opts, :budget_usd, @budget_usd)

    for {label, approach, name} <- @approaches do
      %{
        id: {run.id, label},
        run_id: run.id,
        label: label,
        upstream_sha: run.upstream_sha,
        fixer:
          {:claude, Prompts.fix_against_test(text, run.upstream_sha, target, approach),
           budget_usd: budget},
        test: repro,
        strategy: name,
        timeout: @fix_attempt_timeout
      }
    end
  end

  # Nothing queued (the controller is down): back to review, as it was.
  # Some queued: the run fails rather than settle with an attempt missing.
  defp queue_fixes(run, jobs, enqueue) do
    queued = Enum.take_while(jobs, &queued?(enqueue, &1))
    now = DateTime.utc_now()
    attempting = from(r in Run, where: r.id == ^run.id and r.state == "attempting")

    cond do
      length(queued) == length(jobs) ->
        {:ok, "attempting"}

      queued == [] ->
        Repo.update_all(attempting,
          set: [state: "repro_review", attempt_count: 1, repro: run.repro, updated_at: now]
        )

        {:error, :not_queued}

      true ->
        Repo.update_all(attempting,
          set: [state: "failed", error: "couldn't queue every fix attempt", updated_at: now]
        )

        {:error, :partly_queued}
    end
  end

  defp qualified_fix(run_id, label) do
    fix =
      from(a in Attempt,
        where: a.run_id == ^run_id and a.label == ^label,
        order_by: [desc: a.try_number, desc: a.id],
        limit: 1
      )
      |> Repo.one()

    if fix && Runs.qualifies?(fix), do: {:ok, fix}, else: {:error, :not_qualified}
  end

  defp code_change(diff) do
    case Repro.code_only(diff) do
      "" -> {:error, :no_code_change}
      code -> {:ok, code}
    end
  end

  defp claim_winner(run_id, label) do
    {count, _} =
      from(r in Run, where: r.id == ^run_id and r.state == "judging" and is_nil(r.winner_label))
      |> Repo.update_all(set: [winner_label: label, error: nil, updated_at: DateTime.utc_now()])

    if count == 1, do: :ok, else: :unchanged
  end

  defp release_winner(run_id, error) do
    {count, _} =
      from(r in Run,
        where: r.id == ^run_id and r.state == "judging" and not is_nil(r.winner_label)
      )
      |> Repo.update_all(set: [winner_label: nil, error: error, updated_at: DateTime.utc_now()])

    if count == 1, do: {:ok, "judging"}, else: :unchanged
  end

  defp latest_replay(run_id) do
    from(a in Attempt,
      where: a.run_id == ^run_id and a.label == "W",
      order_by: [desc: a.id],
      limit: 1
    )
    |> Repo.one()
  end

  # The chosen fix's replay (W) ended: "fix_review" if it passed the checks on
  # the clean worker, else back to choosing, with the reason.
  defp replayed(_run, [_ | _]), do: :pending

  defp replayed(run, []) do
    case latest_replay(run.id) do
      %Attempt{state: state} = w when state in @final ->
        if Runs.qualifies?(w),
          do: winner_replayed(run),
          else:
            release_winner(run.id, "replay of #{run.winner_label} failed: #{replay_reason(w)}")

      _not_final ->
        :pending
    end
  end

  defp winner_replayed(run) do
    {count, _} =
      from(r in Run,
        where: r.id == ^run.id and r.state == "judging" and r.winner_label == ^run.winner_label
      )
      |> Repo.update_all(set: [state: "fix_review", error: nil, updated_at: DateTime.utc_now()])

    if count == 1, do: {:ok, "fix_review"}, else: :unchanged
  end

  defp replay_reason(%Attempt{state: "finished"} = w) do
    checks = Map.get(w.evidence || %{}, "checks") || %{}

    if get_in(checks, ["approved_test", "result"]) == "passes",
      do: "the replay changed nothing",
      else: "the approved test fails on a clean replay"
  end

  defp replay_reason(w), do: ended(w)
end
