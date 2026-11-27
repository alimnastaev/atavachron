defmodule Atavachron.Gate do
  @moduledoc """
  The reproduction gate: before anyone tries a fix, a run proves the bug with
  one failing test.

    1. `start/2`: the run starts "reproducing", and attempt R asks Claude for
       one failing test and no fix.
    2. When R ends, `Repro.check_diff/1` must accept its diff. Then attempt V
       applies that test to a freshly cleaned worker and runs it three times.
       If the check refuses it, the run is "cannot_reproduce", with the reason.
    3. When V ends, the run moves to "repro_review" only if the verdict is
       "reproduced" and V's diff is exactly R's: the test changed nothing else
       while it ran. A person then approves the test or rejects it (`reject/1`).
       Anything else is "cannot_reproduce", with the reason.

  R or V ending without finishing (killed, timed out, or failing on
  infrastructure after its retries) fails the run. The Recorder calls
  `advance/3` after every final attempt event. Calling it twice is harmless:
  every move starts from "reproducing", and V is queued at most once, because
  only the call that fills the run's empty `repro` queues it.
  """
  import Ecto.Query

  alias Atavachron.{Admission, Issues, Prompts, Repo, Repro, Runs, Workers}
  alias Atavachron.Records.{Attempt, Run}

  @attempt_timeout :timer.minutes(20)
  @budget_usd 1.0
  @final ~w(finished failed killed timed_out)

  @doc """
  Starts a run on a previewed issue: "reproducing", with attempt R queued.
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
  Moves a "reproducing" run on after one of its attempts ended. `pending` is
  what the controller still holds for the run. `enqueue` queues V; at boot it's
  nil, because the controller's queue is gone. Returns `{:ok, state}`,
  `{:ok, :verifying}` when V was queued, `:pending`, or `:unchanged` for a run
  that isn't reproducing.
  """
  @spec advance(pos_integer(), [String.t()], (map() -> term()) | nil) ::
          {:ok, String.t() | :verifying} | :pending | :unchanged
  def advance(run_id, pending, enqueue) do
    with %Run{state: "reproducing"} = run <- Repo.get(Run, run_id),
         [] <- pending do
      latest = latest_attempts(run_id)

      cond do
        final?(latest["V"]) -> verified(run, latest["V"])
        final?(latest["R"]) and unclaimed?(run.repro) -> reproduced(run, latest["R"], enqueue)
        true -> :pending
      end
    else
      [_ | _] -> :pending
      _not_reproducing -> :unchanged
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
  can't move on from its ended attempts fails instead of waiting forever.
  """
  @spec recover_after_restart() :: [term()]
  def recover_after_restart do
    from(r in Run, where: r.state == "reproducing", select: r.id)
    |> Repo.all()
    |> Enum.map(fn run_id ->
      case advance(run_id, [], nil) do
        :pending -> move(run_id, "failed", "harness restarted during reproduction", nil)
        other -> other
      end
    end)
  end

  defp enqueuer(opts), do: Keyword.get(opts, :enqueue, &Admission.enqueue/1)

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
          r.id == ^run.id and r.state == "reproducing" and (is_nil(r.repro) or r.repro == ^%{})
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

  # V ended: the verdict must be "reproduced", and V's diff exactly R's.
  defp verified(run, %Attempt{state: "finished"} = v) do
    verdict = Map.get(v.evidence || %{}, "fixer") || %{}
    record = Map.merge(run.repro || %{}, Map.take(verdict, ~w(verdict reason runs failure)))

    cond do
      verdict["verdict"] != "reproduced" ->
        reason = verdict["reason"] || "the test didn't reproduce the bug"
        move(run.id, "cannot_reproduce", reason, record)

      v.diff != record["diff"] ->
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
end
