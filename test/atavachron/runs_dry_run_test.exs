defmodule Atavachron.RunsDryRunTest do
  use Atavachron.DataCase, async: false

  alias Atavachron.{Issues, Runs, Workers}

  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @baseline "atavachron baseline flyctl 3c7f64a sealed"
  @url "https://github.com/superfly/flyctl/issues/5491"

  test "a dry run stores the issue, the exact prompt and its hash, and caps Claude at $1" do
    {:ok, _} = Workers.register("atavachron-worker-a", @baseline, @sha)

    issue = %Issues{
      number: 5491,
      title: "HAR debug logs are world-readable",
      body: "os.WriteFile uses mode 0644.",
      url: @url,
      updated_at: "2026-11-18T10:00:00Z",
      sha256: String.duplicate("a", 64),
      hidden: ["HTML comment: template"]
    }

    {run, job} = Runs.prepare_dry_run(issue)

    assert %{issue_number: 5491, issue_url: @url, upstream_sha: @sha, state: "attempting"} = run
    intake = run.triage["intake"]
    assert intake["issue_sha256"] == issue.sha256
    assert intake["hidden"] == ["HTML comment: template"]

    {:claude, prompt, opts} = job.fixer
    assert intake["prompt"] == prompt
    assert intake["prompt_sha256"] == Base.encode16(:crypto.hash(:sha256, prompt), case: :lower)
    assert opts[:budget_usd] == 1.0
    assert %{id: {_, "A"}, label: "A", upstream_sha: @sha} = job
  end
end
