defmodule Atavachron.Runs do
  @moduledoc "Creating runs and queueing their attempts."
  alias Atavachron.{Admission, Issues, Prompts, Repo, Workers}
  alias Atavachron.Records.Run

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
  if the issue changes on GitHub afterwards. There's no reproduction gate or
  judge yet: the diff is for a person to read, and nothing is ever posted.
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
      %Run{}
      |> Run.changeset(%{
        issue_number: issue.number,
        issue_title: issue.title,
        issue_url: issue.url,
        upstream_sha: worker.upstream_sha,
        state: "attempting"
      })
      |> Ecto.Changeset.put_change(:triage, %{
        "intake" => %{
          "issue_sha256" => issue.sha256,
          "issue_updated_at" => issue.updated_at,
          "hidden" => issue.hidden,
          "prompt" => prompt,
          "prompt_sha256" => Base.encode16(:crypto.hash(:sha256, prompt), case: :lower),
          "reviewed_by" => "a person, before the run (dry run)"
        }
      })
      |> Repo.insert!()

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
