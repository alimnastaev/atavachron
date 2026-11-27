defmodule Atavachron.Triage do
  @moduledoc """
  Checks that run after a preview and before any model is paid. Code decides;
  issue text is never read as instructions here. `check/1` gathers them:

    * pull requests in superfly/flyctl that reference the issue, from its
      timeline. GitHub's "Development" box misses PRs that only mention an
      issue (#5491 and #5494, #5363 and #5473); the timeline doesn't. An open
      or merged one blocks a run, and so does a check that couldn't finish:
      unproven means no;
    * files the issue names that aren't in flyctl at the baseline commit. Only
      a flag for the person reading: #5491 named a wrong path for a real bug.
  """
  import Ecto.Query

  alias Atavachron.{Issues, Jev}
  alias Atavachron.Records.Worker
  alias Atavachron.Repo

  @api "https://api.github.com/repos/superfly/flyctl/"
  @pulls "https://github.com/superfly/flyctl/pull/"
  @per_page 100
  @max_pages 3
  @blocked "An open or merged flyctl pull request already references this issue, so it isn't run."

  # A path with at least one folder and a source-like extension. Linear: no
  # nested quantifiers over the same characters, so it is safe on untrusted text.
  @path ~r{(?:[A-Za-z0-9_.-]+/)+[A-Za-z0-9_.-]+\.(?:go|mod|sum|toml|json|ya?ml|sh)\b}
  # flyctl's own module path and GitHub links reduce to the file's path.
  @flyctl ~r{\Agithub\.com/superfly/flyctl/(?:(?:blob|tree)/[^/]+/)?}
  # A first segment like github.com or golang.org: another project's files.
  @domain ~r/\A[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/i

  @type pr :: %{
          number: pos_integer(),
          title: String.t(),
          url: String.t(),
          state: :open | :merged | :closed
        }

  @doc """
  Everything the preview shows under triage: `prs`, `block` (a reason, or nil
  when a run may start), `baseline` (short sha) and `missing` (files the issue
  names that aren't in flyctl, or :unknown).
  """
  @spec check(Issues.t()) :: map()
  def check(%Issues{} = issue) do
    sha = baseline_sha()

    issue.number
    |> pull_requests()
    |> Map.merge(%{
      baseline: sha && String.slice(sha, 0, 7),
      missing: if(sha, do: missing_paths(issue, sha), else: :unknown)
    })
    |> add_jev(issue)
  end

  @doc "Pull requests in superfly/flyctl that reference issue `number`."
  @spec linked_prs(pos_integer()) :: {:ok, [pr()]} | {:error, term()}
  def linked_prs(number) when is_integer(number) and number > 0, do: pages(number, 1, [])

  @doc "A run must not start when an open or merged PR already references the issue."
  @spec blocks?([pr()]) :: boolean()
  def blocks?(prs), do: Enum.any?(prs, &(&1.state in [:open, :merged]))

  @doc "Files the issue names that aren't in flyctl at `sha`; :unknown if the file list can't be read."
  @spec missing_paths(Issues.t(), String.t()) :: [String.t()] | :unknown
  def missing_paths(%Issues{} = issue, sha) do
    case paths_named("#{issue.title}\n#{issue.body}") do
      [] ->
        []

      named ->
        case files(sha) do
          {:ok, files} -> Enum.reject(named, &exists?(files, &1))
          {:error, _reason} -> :unknown
        end
    end
  end

  # Jev is asked only when a run could start: a blocked issue costs nothing more.
  defp add_jev(%{block: nil} = triage, issue), do: Map.put(triage, :jev, Jev.assess(issue))
  defp add_jev(triage, _issue), do: Map.put(triage, :jev, %{status: :skipped})

  @doc "The triage result as plain JSON, for the run's record."
  @spec to_record(map()) :: map()
  def to_record(triage) do
    %{
      "prs" =>
        Enum.map(
          triage.prs,
          &%{"number" => &1.number, "title" => &1.title, "state" => to_string(&1.state)}
        ),
      "missing" =>
        if(is_list(triage.missing), do: triage.missing, else: to_string(triage.missing)),
      "baseline" => triage.baseline,
      "jev" => jev_record(triage.jev)
    }
  end

  defp jev_record(%{status: :ok} = jev) do
    %{
      "model" => jev.model,
      "scores" => jev.scores,
      "recommendation" => jev.recommendation,
      "flags" => jev.flags
    }
  end

  defp jev_record(jev),
    do: %{"status" => to_string(jev.status), "reason" => Map.get(jev, :reason)}

  defp pull_requests(number) do
    case linked_prs(number) do
      {:ok, prs} ->
        %{prs: prs, block: if(blocks?(prs), do: @blocked, else: nil)}

      {:error, {:http, status}} ->
        %{
          prs: [],
          block:
            "Couldn't check for existing pull requests (GitHub answered HTTP #{status}). Try again later."
        }

      {:error, _other} ->
        %{prs: [], block: "Couldn't check for existing pull requests. Try again later."}
    end
  end

  defp pages(_number, page, _found) when page > @max_pages, do: {:error, :timeline_too_long}

  defp pages(number, page, found) do
    case Req.get(@api <> "issues/#{number}/timeline", options(per_page: @per_page, page: page)) do
      {:ok, %{status: 200, body: events}} when is_list(events) ->
        found = found ++ Enum.flat_map(events, &pr/1)

        if length(events) < @per_page,
          do: {:ok, Enum.uniq_by(found, & &1.number)},
          else: pages(number, page + 1, found)

      {:ok, %{status: 200}} ->
        {:error, :unexpected_body}

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  # Only cross-references from pull requests in superfly/flyctl count.
  defp pr(%{
         "event" => "cross-referenced",
         "source" => %{"issue" => %{"pull_request" => %{} = pull} = issue}
       }) do
    with %{"number" => number, "title" => title, "state" => state, "html_url" => url}
         when is_integer(number) and is_binary(title) and is_binary(url) <- issue,
         true <- String.starts_with?(url, @pulls) do
      [%{number: number, title: title, url: url, state: state(state, pull)}]
    else
      _not_a_flyctl_pr -> []
    end
  end

  defp pr(_other_event), do: []

  defp state(_state, %{"merged_at" => merged_at}) when is_binary(merged_at), do: :merged
  defp state("open", _pull), do: :open
  defp state(_closed, _pull), do: :closed

  defp paths_named(text) do
    @path
    |> Regex.scan(text)
    |> List.flatten()
    |> Enum.map(fn path ->
      path |> String.replace(@flyctl, "") |> String.replace_prefix("./", "")
    end)
    |> Enum.reject(&other_project?/1)
    |> Enum.uniq()
    |> Enum.take(20)
  end

  defp other_project?(path), do: Regex.match?(@domain, hd(String.split(path, "/", parts: 2)))

  # A reporter may give only part of a path ("tokens/create.go").
  defp exists?(files, path),
    do: MapSet.member?(files, path) or Enum.any?(files, &String.ends_with?(&1, "/" <> path))

  # flyctl's file list at a commit never changes, so it is fetched once per commit.
  defp files(sha) do
    key = {__MODULE__, :files, sha}

    case :persistent_term.get(key, nil) do
      nil ->
        with {:ok, files} <- fetch_files(sha) do
          :persistent_term.put(key, files)
          {:ok, files}
        end

      files ->
        {:ok, files}
    end
  end

  defp fetch_files(sha) do
    case Req.get(@api <> "git/trees/" <> sha, options(recursive: 1)) do
      {:ok, %{status: 200, body: %{"tree" => entries, "truncated" => false}}} ->
        {:ok, for(%{"type" => "blob", "path" => path} <- entries, into: MapSet.new(), do: path)}

      {:ok, %{status: 200}} ->
        {:error, :truncated_or_unexpected}

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  defp baseline_sha do
    Repo.one(from w in Worker, order_by: [asc: w.id], limit: 1, select: w.upstream_sha)
  end

  defp options(params) do
    Keyword.merge(
      [
        headers: [{"accept", "application/vnd.github+json"}, {"user-agent", "atavachron"}],
        params: params,
        receive_timeout: 15_000,
        retry: false
      ],
      Application.get_env(:atavachron, :github_req_options, [])
    )
  end
end
