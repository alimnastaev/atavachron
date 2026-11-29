defmodule Atavachron.Draft do
  @moduledoc """
  Step 7: a draft PR in the fork for a run whose chosen fix passed its clean
  replay ("fix_review"). A person clicks Draft PR after reading the PR's exact
  text on the page; nothing happens on its own.

    1. The bug report is checked again: if an open or merged flyctl PR now
       references it, nothing is drafted.
    2. The files are rebuilt from flyctl's originals at the run's commit and
       the two reviewed diffs (the approved test, W's replayed code), each
       checked against git's hashes (`Atavachron.Patch`). Nothing from a
       worker goes to GitHub.
    3. In `alimnastaev/flyctl` only (`Atavachron.Fork`): a base branch at the
       run's commit, the files, one commit with a fixed author and date (a
       retry makes the same one), a branch and a draft PR. Existing ones are
       reused only when they hold exactly this change.
    4. The run keeps the PR's link and becomes "pr_drafted".

  The text never links to superfly/flyctl: GitHub turns an issue reference, a
  link to an issue or an @name in a commit or PR into an event on that issue,
  or a notification. So the issue is written as code, every `@`, `#` and web
  address is broken up in the titles, and Claude's description of the change
  sits in a code block.

  It reads as a flyctl pull request, with nothing in it about atavachron. The
  title starts as the one Claude wrote for its change (its summary's last
  "Title:" line, cleaned like any untrusted text), else "Fix: <the bug
  report's title>", and the Documentation box as n/a; a person can change
  either on the page before clicking.
  """
  import Ecto.Query
  require Logger

  alias Atavachron.{Fork, Patch, Repo, Repro, Runs, Triage, Upstream}
  alias Atavachron.Records.{Attempt, Run}

  @reads_source ["\"go/parser\"", "\"go/ast\"", "\"golang.org/x/tools/go/"]

  # The Documentation boxes in flyctl's pull request template.
  @docs_choices [
    {"fresh", "Fresh Produce"},
    {"docs", "In superfly/docs, or asked for help from docs team"},
    {"na", "n/a"}
  ]

  @doc """
  Drafts the PR for run `run_id` (see the moduledoc). Returns the PR's URL;
  for a run already drafted, the URL it has. A person may change `:title`
  (cleaned like any untrusted text; blank means the suggested one) and `:docs`
  (a value from `docs_choices/0`; anything else means n/a).
  """
  @spec draft(pos_integer(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def draft(run_id, opts \\ []) do
    with {:ok, plan} <- plan(run_id, opts),
         {:ok, url} <- publish(plan),
         :ok <- save(plan.run_id, url) do
      {:ok, url}
    else
      {:error, {:already_drafted, url}} ->
        {:ok, url}

      {:error, reason} = error ->
        Logger.warning("draft run #{run_id}: #{describe(reason)}")
        error
    end
  end

  @doc "The Documentation boxes a person ticks one of: a value and flyctl's text."
  @spec docs_choices() :: [{String.t(), String.t()}]
  def docs_choices, do: @docs_choices

  @doc """
  Everything the PR is made of, read from the run: the diffs, the branch
  names, and the title, commit message and body a person reads before
  clicking. No network.
  """
  @spec plan(pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(run_id, opts \\ []) do
    with {:ok, run} <- ready_run(run_id),
         {:ok, test} <- approved_test(run),
         {:ok, w} <- passed_replay(run),
         {:ok, fix} <- chosen_fix(run) do
      {:ok,
       Map.merge(texts(run, test, w, fix, opts), %{
         run_id: run.id,
         issue_number: run.issue_number,
         sha: run.upstream_sha,
         test_diff: test.diff,
         code_diff: w.diff,
         base_branch: "atavachron/base-" <> String.slice(run.upstream_sha, 0, 7),
         branch: "atavachron/run-#{run.id}-issue-#{run.issue_number}",
         date: w.finished_at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
       })}
    end
  end

  @doc "The GitHub part of `draft/1`: checks, rebuilds and writes. No database."
  @spec publish(map()) :: {:ok, String.t()} | {:error, term()}
  def publish(plan) do
    with :ok <- unreferenced(plan.issue_number),
         {:ok, files} <-
           Patch.build([plan.test_diff, plan.code_diff], &Upstream.file(&1, plan.sha)),
         :ok <- Fork.check(),
         :ok <- Fork.base_branch(plan.base_branch, plan.sha),
         {:ok, base_tree} <- Fork.tree_of(plan.sha),
         :ok <- upload(files),
         {:ok, tree} <- Fork.tree(base_tree, files),
         {:ok, commit} <- Fork.commit(tree, plan.sha, plan.message, plan.date),
         :ok <- Fork.branch(plan.branch, commit, tree, plan.sha) do
      Fork.draft_pr(plan.branch, plan.base_branch, plan.title, plan.body)
    end
  end

  @doc """
  The title, commit message and PR body, in flyctl's pull request template
  (`.github/pull_request_template.md`, which its AGENTS.md asks agents to fill
  in): the change summary and the documentation checklist, then what was and
  wasn't checked. Never linkable to superfly/flyctl. `opts` holds what a person
  changed: `:title` (else Claude's title for its change, else "Fix: " and the bug
  report's title) and `:docs` (else n/a).
  """
  @spec texts(map(), map(), map(), map(), keyword()) :: %{
          title: String.t(),
          message: String.t(),
          body: String.t(),
          docs: String.t()
        }
  def texts(run, test, w, fix, opts \\ []) do
    n = run.issue_number
    short = String.slice(run.upstream_sha, 0, 7)
    problem = inline(run.issue_title)
    title = title(Keyword.get(opts, :title), problem, claude_title(fix.output_tail))
    docs = docs(Keyword.get(opts, :docs))

    changes =
      case Repro.changed_paths(w.diff) do
        [] -> ""
        paths -> "the change is in " <> Enum.map_join(paths, ", ", &"`#{&1}`") <> ". "
      end

    message = """
    #{title}

    Reported in superfly/flyctl issue #{n}: "#{problem}".
    #{plain(test.test)} reproduces it and fails without this change.
    """

    not_proved =
      [
        "It was never run against a real Fly.io machine or organization.",
        "Only the package's own tests ran: not flyctl's whole suite, `make lint` or `go generate`.",
        reads_source?(test.diff) &&
          "The test reads flyctl's source (`go/parser` or `go/ast`) instead of running the command, so it shows the code handles the case, not that the command works end to end."
      ]
      |> Enum.filter(& &1)
      |> Enum.map_join("\n", &("- " <> &1))

    checklist =
      Enum.map_join(@docs_choices, "\n", fn {value, text} ->
        if value == docs, do: "- [x] " <> text, else: "- [ ] " <> text
      end)

    body = """
    ### Change Summary

    What and Why: fixes "#{problem}", reported in `superfly/flyctl##{n}`. A new test, `#{test.test}` in `#{test.package}`, reproduces it.

    How: #{changes}Claude wrote the test, the change and the description below; a person reviewed them.

    #{fenced(description(fix.output_tail))}

    Related to: `superfly/flyctl##{n}`

    ---

    ### Documentation

    #{checklist}

    ### How it was checked
    - On a clean checkout of flyctl at `#{short}`, without the change, the test fails on its assertion in 3 of 3 runs. It was written and reviewed before any change was tried, so it wasn't fitted to one.
    - With the change, the test passes in 3 of 3 runs and #{suite(w)}.

    ### Not checked
    #{not_proved}
    """

    %{title: title, message: message, body: body, docs: docs}
  end

  @doc "A short, plain reason for the page and the log."
  @spec describe(term()) :: String.t()
  def describe({:pr_exists, number}),
    do: "a flyctl pull request (#{number}) now references this bug report, so no draft was made"

  def describe({:pr_check, why}),
    do: "couldn't check GitHub for pull requests that reference this bug report (#{why})"

  def describe({path, :base_mismatch}) when is_binary(path),
    do: "flyctl's #{path} isn't the file the diff was made from"

  def describe({path, :result_mismatch}) when is_binary(path),
    do: "rebuilding #{path} didn't give the file that was tested"

  def describe({:commit_not_in_fork, sha}),
    do:
      "the fork doesn't have flyctl's commit #{String.slice(sha, 0, 7)}: sync it on GitHub, then try again"

  def describe({:branch_taken, name}),
    do: "the branch #{name} already holds a different change: delete it on GitHub, then try again"

  def describe({:blob_mismatch, path}),
    do: "GitHub stored #{path} with a different hash than ours"

  def describe({:http, :find_connector, status}),
    do: "the Sprites gateway answered HTTP #{status} while looking for the github-fork connector"

  def describe({:http, step, status}), do: "GitHub answered HTTP #{status} (#{step})"
  def describe(:no_connector), do: "this Sprite can't use the github-fork connector"
  def describe(:ambiguous_connector), do: "more than one custom API connector, so none was used"
  def describe(:not_the_fork), do: "the github-fork connector doesn't reach alimnastaev/flyctl"
  def describe(:not_ready), do: "this run isn't waiting for a draft PR"
  def describe(:replay_not_passed), do: "the chosen fix has no passing replay"
  def describe(:run_moved), do: "the run changed while the PR was drafted"

  def describe({path, reason}) when is_binary(path),
    do: "couldn't rebuild #{path} (#{short(reason)})"

  def describe(reason), do: short(reason)

  defp short(reason) when is_atom(reason), do: String.replace(Atom.to_string(reason), "_", " ")
  defp short({:original, reason}), do: "reading the original: " <> short(reason)
  defp short({:http, status}) when is_integer(status), do: "HTTP #{status}"
  defp short(%{__exception__: true} = exception), do: inspect(exception.__struct__)
  defp short(_other), do: "unexpected"

  defp ready_run(run_id) do
    case Repo.get(Run, run_id) do
      %Run{state: "pr_drafted", pr_url: url} when is_binary(url) ->
        {:error, {:already_drafted, url}}

      %Run{state: "fix_review", winner_label: label, upstream_sha: sha} = run
      when label in ~w(A B C) and is_binary(sha) ->
        if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha), do: {:ok, run}, else: {:error, :not_ready}

      _other ->
        {:error, :not_ready}
    end
  end

  defp approved_test(%Run{repro: %{"test" => test, "package" => package, "diff" => diff}})
       when is_binary(test) and is_binary(package) and is_binary(diff),
       do: {:ok, %{test: test, package: package, diff: diff}}

  defp approved_test(_run), do: {:error, :no_approved_test}

  defp passed_replay(run) do
    w = latest(run.id, "W")

    if w && Runs.qualifies?(w) && w.finished_at,
      do: {:ok, w},
      else: {:error, :replay_not_passed}
  end

  defp chosen_fix(run) do
    case latest(run.id, run.winner_label) do
      %Attempt{} = fix -> {:ok, fix}
      nil -> {:error, :no_chosen_fix}
    end
  end

  defp latest(run_id, label) do
    from(a in Attempt,
      where: a.run_id == ^run_id and a.label == ^label,
      order_by: [desc: a.try_number, desc: a.id],
      limit: 1
    )
    |> Repo.one()
  end

  # Checked again right before anything is written: unproven means no.
  defp unreferenced(number) do
    case Triage.linked_prs(number) do
      {:ok, prs} ->
        case Enum.find(prs, &(&1.state in [:open, :merged])) do
          nil -> :ok
          pr -> {:error, {:pr_exists, pr.number}}
        end

      {:error, {:http, status}} ->
        {:error, {:pr_check, "HTTP #{status}"}}

      {:error, _other} ->
        {:error, {:pr_check, "network error"}}
    end
  end

  defp upload(files) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case Fork.upload(file) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp save(run_id, url) do
    {count, _} =
      from(r in Run, where: r.id == ^run_id and r.state == "fix_review")
      |> Repo.update_all(
        set: [state: "pr_drafted", pr_url: url, error: nil, updated_at: DateTime.utc_now()]
      )

    if count == 1, do: :ok, else: {:error, :run_moved}
  end

  defp reads_source?(diff), do: String.contains?(diff, @reads_source)

  defp suite(w) do
    case get_in(w.evidence || %{}, ["checks", "package_tests"]) do
      %{"result" => "passes"} ->
        "the package's tests pass"

      %{"failing" => [_ | _] = failing} ->
        "these package tests fail: " <> Enum.join(failing, ", ")

      _other ->
        "the package's tests don't all pass"
    end
  end

  # A person's title; else the one Claude wrote for its change; else "Fix: " and
  # the bug report's title. Every one is cleaned like any untrusted text.
  defp title(given, problem, suggested) do
    case {clean_title(given), suggested} do
      {"", ""} -> String.slice("Fix: " <> problem, 0, 120)
      {"", suggested} -> suggested
      {clean, _suggested} -> clean
    end
  end

  defp clean_title(given) when is_binary(given), do: given |> plain() |> String.slice(0, 120)
  defp clean_title(_none), do: ""

  # The fix prompt asks Claude to end its summary with "Title: <what the change
  # does>". The last such line is its title, cleaned like any untrusted text.
  defp claude_title(text) when is_binary(text) do
    case Regex.scan(~r/^Title:[ \t]*(.*?)[ \t]*$/m, text, capture: :all_but_first) do
      [] -> ""
      lines -> lines |> List.last() |> hd() |> clean_title()
    end
  end

  defp claude_title(_none), do: ""

  # Claude's summary without that last title line, which became the title.
  defp description(text) when is_binary(text) do
    lines = String.split(text, "\n")

    last_title =
      lines
      |> Enum.with_index()
      |> Enum.filter(fn {line, _i} -> String.starts_with?(line, "Title:") end)
      |> List.last()

    case last_title do
      nil -> text
      {_line, i} -> lines |> List.delete_at(i) |> Enum.join("\n") |> String.trim_trailing()
    end
  end

  defp description(_none), do: "(no description)"

  # A Documentation box from flyctl's list: n/a unless a person picks another.
  defp docs(value) do
    if List.keymember?(@docs_choices, value, 0), do: value, else: "na"
  end

  # Untrusted text in the body's prose: plain, and without the characters
  # Markdown makes links, images, code or HTML from.
  defp inline(text) do
    text
    |> plain()
    |> String.replace(~r/[\[\]()<>`*_|\\!]/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  # Untrusted text, one line, without what GitHub links on: @names, #numbers
  # and web addresses.
  defp plain(text) do
    text
    |> to_string()
    |> String.replace(~r/[\x00-\x1F\x7F@#]/u, " ")
    |> String.replace(~r{://|\bwww\.}iu, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  # A fence longer than any run of backticks inside, so the text can't end it.
  defp fenced(text) do
    longest =
      ~r/`+/
      |> Regex.scan(text)
      |> Enum.map(fn [run] -> String.length(run) end)
      |> Enum.max(fn -> 0 end)

    fence = String.duplicate("`", max(3, longest + 1))
    "#{fence}text\n#{String.trim_trailing(text)}\n#{fence}"
  end
end
