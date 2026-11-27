defmodule Atavachron.Attempt do
  @moduledoc """
  One try of one attempt, on the worker the controller leased to it. The
  controller only leases a worker it has restored to its baseline and whose
  firewall it re-armed since its last use (clean on release), so an attempt
  never restores anything itself. Every step goes through SpriteClient, so
  every command on the worker runs sealed:

    1. check the worker's baseline is on the run's upstream commit;
    2. check the firewall is enforced, from inside the sandbox (a canary);
    3. check the worker's repo really is clean: HEAD on that commit, no changes;
    4. run the fixer: `{:command, argv}`, `{:claude, prompt, opts}` or `{:verify, repro, boundary}`;
    5. capture the diff with sealed git and store it.

  A failure of the worker or the network, an open or unproven firewall, or a
  worker that isn't clean, ends the process with :infra_error: the controller
  cleans the worker and retries. A fixer that fails (a bad exit, or Claude
  stopping on its budget) is recorded and ends normally: retrying would repeat it.
  """
  use GenServer, restart: :temporary
  require Logger

  alias Atavachron.Records.Attempt, as: AttemptRecord
  alias Atavachron.{Claude, Firewall, Repo, Repro, SpriteClient, Workers}

  # Step 3, read-only. Prints HEAD, then one line per changed or untracked
  # path. stderr is dropped so a git warning can't pass for a change; a failure
  # still shows in the exit code. fsmonitor is off: the repo's config must not
  # run commands.
  @check_script "git -c core.fsmonitor=false rev-parse HEAD 2>/dev/null && " <>
                  "git --no-optional-locks -c core.fsmonitor=false " <>
                  "status --porcelain --untracked-files=all 2>/dev/null"

  # The repo's own git config can run commands (fsmonitor, hooks, external
  # diff), so all of it is switched off. It runs sealed anyway.
  @diff_script "git add -A && git -c core.fsmonitor=false -c core.hooksPath=/dev/null " <>
                 "diff --cached --no-ext-diff --no-textconv --no-color"
  @fix_timeout :timer.minutes(15)
  @tail_lines 50

  def start_link(job), do: GenServer.start_link(__MODULE__, job)

  # Returns at once: the controller waits for init, so the work happens after.
  @impl true
  def init(job), do: {:ok, job, {:continue, :run}}

  @impl true
  def handle_continue(:run, job) do
    worker = Workers.get!(job.worker)
    record = start_record(job, worker)

    case run_steps(job, worker) do
      {:ok, %{diff: diff, fix: fix}} ->
        finish(record, %{
          state: "finished",
          diff: diff,
          output_tail: fix.output,
          evidence: %{"fixer" => fix.meta, "firewall" => "verified", "seal" => "verified"}
        })

        {:stop, :normal, job}

      {:fixer_failed, why, fix} ->
        finish(record, %{
          state: "failed",
          error: "fix: " <> why,
          output_tail: fix.output,
          evidence: %{"fixer" => fix.meta, "firewall" => "verified", "seal" => "verified"}
        })

        {:stop, :normal, job}

      {:infra_error, step, why} ->
        finish(record, %{state: "failed", error: "#{step}: #{why}"})
        {:stop, :infra_error, job}
    end
  end

  defp run_steps(job, worker) do
    with :ok <- timed(job, :baseline, fn -> check_baseline(job, worker) end),
         :ok <- timed(job, :firewall_check, fn -> check_firewall(job) end),
         :ok <- timed(job, :seal_check, fn -> check_seal(job) end),
         :ok <- timed(job, :clean_check, fn -> check_clean(job) end),
         {:ok, fix} <- timed(job, :fix, fn -> fix(job) end),
         {:ok, diff} <- timed(job, :diff, fn -> diff(job.worker) end) do
      {:ok, %{diff: diff, fix: fix}}
    end
  end

  defp check_baseline(job, worker) do
    if worker.upstream_sha == job.upstream_sha do
      :ok
    else
      {:infra_error, :baseline,
       "worker is on #{short(worker.upstream_sha)}, run needs #{short(job.upstream_sha)}"}
    end
  end

  # Step 2: the firewall must be enforced right now, seen from inside the
  # sandbox, before any untrusted text reaches the worker. Only a proven
  # "closed" continues; "couldn't tell" stops the attempt like "open" does.
  defp check_firewall(job) do
    case SpriteClient.run_sealed(job.worker, ["/bin/sh", "-c", Firewall.canary_script()],
           timeout: :timer.seconds(30)
         ) do
      {:ok, %{code: 0, output: output}} ->
        case Firewall.verdict(output) do
          :closed -> :ok
          :open -> {:infra_error, :firewall, "open: the canary reached example.com"}
          {:inconclusive, what} -> {:infra_error, :firewall, "canary inconclusive (#{what})"}
        end

      {:ok, %{code: code}} ->
        {:infra_error, :firewall, "canary script exited #{code}"}

      {:error, reason} ->
        {:infra_error, :firewall, why(reason)}
    end
  end

  # Right after the firewall: the seal must hold, seen from inside the sandbox.
  # No sudo, no Sprite API socket, no capabilities, no_new_privs set. Checked
  # before any untrusted text reaches the worker; nothing inside the seal can
  # undo it afterwards, so once is enough.
  defp check_seal(job) do
    case SpriteClient.run_sealed(job.worker, ["/bin/sh", "-c", Atavachron.Seal.probe_script()],
           timeout: :timer.seconds(30)
         ) do
      {:ok, %{code: 0, output: output}} ->
        case Atavachron.Seal.verdict(output) do
          :sealed -> :ok
          {:open, what} -> {:infra_error, :seal, "open: " <> Enum.join(what, ", ")}
          {:inconclusive, what} -> {:infra_error, :seal, "probe inconclusive (#{what})"}
        end

      {:ok, %{code: code}} ->
        {:infra_error, :seal, "probe script exited #{code}"}

      {:error, reason} ->
        {:infra_error, :seal, why(reason)}
    end
  end

  defp check_clean(job) do
    case SpriteClient.run_sealed(job.worker, ["/bin/sh", "-c", @check_script],
           timeout: :timer.minutes(1)
         ) do
      {:ok, %{code: 0, output: output}} ->
        case String.split(output, "\n", trim: true) do
          [head | _changes] when head != job.upstream_sha ->
            {:infra_error, :clean_check,
             "worker repo is on #{short(head)}, run needs #{short(job.upstream_sha)}"}

          [_head] ->
            :ok

          [_head | changes] ->
            {:infra_error, :clean_check, "worker repo is not clean: #{length(changes)} changed"}

          [] ->
            {:infra_error, :clean_check, "git printed nothing"}
        end

      {:ok, %{code: code}} ->
        {:infra_error, :clean_check, "git exited #{code}"}

      {:error, reason} ->
        {:infra_error, :clean_check, why(reason)}
    end
  end

  defp fix(%{fixer: {:command, argv}, worker: worker}) do
    case SpriteClient.run_sealed(worker, argv, timeout: @fix_timeout) do
      {:ok, %{code: 0, output: output}} ->
        {:ok, %{output: tail(output), meta: %{}}}

      {:ok, %{code: code, output: output}} ->
        {:fixer_failed, "exit #{code}", %{output: tail(output), meta: %{}}}

      {:error, reason} ->
        {:infra_error, :fix, why(reason)}
    end
  end

  defp fix(%{fixer: {:claude, prompt, opts}, worker: worker}) do
    case SpriteClient.run_sealed(worker, Claude.argv(prompt, opts),
           env: Claude.env(),
           timeout: @fix_timeout
         ) do
      {:ok, %{code: code, output: output}} ->
        case Claude.result(output) do
          nil ->
            {:infra_error, :fix, "claude gave no result (exit #{code})"}

          result ->
            fix = %{output: Claude.summary(result), meta: Claude.meta(result)}

            if result["is_error"],
              do: {:fixer_failed, to_string(result["subtype"] || "error"), fix},
              else: {:ok, fix}
        end

      {:error, reason} ->
        {:infra_error, :fix, why(reason)}
    end
  end

  # The reproduction gate's check (attempt V): apply the test R wrote to this
  # clean copy and run it three times (Repro). A verdict, reproduced or not, is
  # a finished attempt; only a broken sandbox (no Go, a failed exec) is an infra
  # error. V uses Claude's environment because Go is on PATH there; the test
  # already ran under it during R.
  defp fix(%{fixer: {:verify, repro, boundary}, worker: worker}) do
    case SpriteClient.run_sealed(worker, Repro.verify_argv(repro, boundary),
           env: Claude.env(),
           timeout: @fix_timeout
         ) do
      {:ok, %{code: code, output: output}} ->
        case Repro.result(code, output, repro.test, boundary) do
          {:ok, verdict} -> {:ok, %{output: verdict["failure"] || "", meta: verdict}}
          {:error, message} -> {:infra_error, :fix, message}
        end

      {:error, reason} ->
        {:infra_error, :fix, why(reason)}
    end
  end

  defp diff(worker) do
    case SpriteClient.run_sealed(worker, ["/bin/sh", "-c", @diff_script],
           timeout: :timer.minutes(2)
         ) do
      {:ok, %{code: 0, output: diff}} -> {:ok, diff}
      {:ok, %{code: code}} -> {:infra_error, :diff, "git exited #{code}"}
      {:error, reason} -> {:infra_error, :diff, why(reason)}
    end
  end

  defp timed(job, step, fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    ms = System.monotonic_time(:millisecond) - started
    Logger.info("attempt #{inspect(job.id)} try #{job.try}: #{step} took #{ms} ms")
    result
  end

  defp start_record(job, worker) do
    %AttemptRecord{}
    |> AttemptRecord.changeset(%{
      run_id: job.run_id,
      worker_id: worker.id,
      label: job.label,
      try_number: job.try,
      state: "running",
      started_at: DateTime.utc_now()
    })
    |> Repo.insert!()
  end

  defp finish(record, attrs) do
    record
    |> AttemptRecord.changeset(Map.put(attrs, :finished_at, DateTime.utc_now()))
    |> Repo.update!()
  end

  defp tail(output),
    do: output |> String.split("\n") |> Enum.take(-@tail_lines) |> Enum.join("\n")

  defp short(sha), do: String.slice(sha || "", 0, 7)

  # Short, safe text: never inspect an arbitrary reason (it can hold SDK structs).
  defp why(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp why(reason) when is_binary(reason), do: String.slice(reason, 0, 200)
  defp why({:http, status}), do: "HTTP #{status}"
  defp why({:http, status, _body}), do: "HTTP #{status}"
  defp why(_other), do: "error"
end
