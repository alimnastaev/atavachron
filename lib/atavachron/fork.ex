defmodule Atavachron.Fork do
  @moduledoc """
  The only code that writes to GitHub: branches, one commit and draft PRs in
  `alimnastaev/flyctl`, through the home Sprite's `github-fork` connector. The
  connector holds the token (fine-grained, this repository only) and its allow
  list holds only the paths used here; every path built here starts with the
  fork's too. Nothing here can reach `superfly/flyctl`.

  The connector's URL comes from GET /v1/gateway/list, which answers only
  inside an authorized Sprite: on a laptop, drafting is unavailable. Responses
  are never logged.
  """
  @list "https://api.sprites.dev/v1/gateway/list"
  @owner "alimnastaev"
  @repo "/repos/alimnastaev/flyctl"
  @pulls "https://github.com/alimnastaev/flyctl/pull/"
  @who %{name: "atavachron", email: "atavachron@example.invalid"}

  @github [
    {"accept", "application/vnd.github+json"},
    {"x-github-api-version", "2022-11-28"},
    {"user-agent", "atavachron"}
  ]

  @type file :: %{path: String.t(), content: binary(), sha: String.t()}

  @doc "The connector must reach this fork: GitHub has to call it `alimnastaev/flyctl`, a fork."
  @spec check() :: :ok | {:error, term()}
  def check do
    case call(:get, "") do
      {:ok, 200, %{"full_name" => "alimnastaev/flyctl", "fork" => true}} -> :ok
      {:ok, 200, _other} -> {:error, :not_the_fork}
      other -> failed(other, :check_fork)
    end
  end

  @doc "Branch `name` at commit `sha`: created if it's missing, refused if it holds another commit."
  @spec base_branch(String.t(), String.t()) :: :ok | {:error, term()}
  def base_branch(name, sha) do
    case read_branch(name) do
      {:ok, ^sha} ->
        :ok

      {:ok, _other} ->
        {:error, {:branch_taken, name}}

      :missing ->
        case create_branch(name, sha) do
          {:exists, _other} -> {:error, {:branch_taken, name}}
          :refused -> {:error, {:commit_not_in_fork, sha}}
          result -> result
        end

      error ->
        error
    end
  end

  @doc "The tree of commit `sha`."
  @spec tree_of(String.t()) :: {:ok, String.t()} | {:error, term()}
  def tree_of(sha) do
    case call(:get, "/git/commits/" <> sha) do
      {:ok, 200, %{"tree" => %{"sha" => tree}}} when is_binary(tree) -> {:ok, tree}
      other -> failed(other, :read_commit)
    end
  end

  @doc "Uploads a file. GitHub's hash of it must be the one we computed."
  @spec upload(file()) :: :ok | {:error, term()}
  def upload(%{path: path, content: content, sha: sha}) do
    case call(:post, "/git/blobs", %{content: Base.encode64(content), encoding: "base64"}) do
      {:ok, 201, %{"sha" => ^sha}} -> :ok
      {:ok, 201, _other} -> {:error, {:blob_mismatch, path}}
      other -> failed(other, :upload)
    end
  end

  @doc "A tree: `base_tree` with `files` added or replaced (all mode 100644)."
  @spec tree(String.t(), [file()]) :: {:ok, String.t()} | {:error, term()}
  def tree(base_tree, files) do
    entries = for f <- files, do: %{path: f.path, mode: "100644", type: "blob", sha: f.sha}

    case call(:post, "/git/trees", %{base_tree: base_tree, tree: entries}) do
      {:ok, 201, %{"sha" => tree}} when is_binary(tree) -> {:ok, tree}
      other -> failed(other, :tree)
    end
  end

  @doc """
  One commit with a fixed author, committer and date, so the same change makes
  the same commit again on a retry.
  """
  @spec commit(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def commit(tree, parent, message, date) do
    who = Map.put(@who, :date, date)
    body = %{message: message, tree: tree, parents: [parent], author: who, committer: who}

    case call(:post, "/git/commits", body) do
      {:ok, 201, %{"sha" => commit}} when is_binary(commit) -> {:ok, commit}
      other -> failed(other, :commit)
    end
  end

  @doc """
  Branch `name` at `commit`. If it exists already, it's reused only when it
  holds the same change: the same tree on the same parent.
  """
  @spec branch(String.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def branch(name, commit, tree, parent) do
    case create_branch(name, commit) do
      {:exists, existing} ->
        case call(:get, "/git/commits/" <> existing) do
          {:ok, 200, %{"tree" => %{"sha" => ^tree}, "parents" => [%{"sha" => ^parent}]}} -> :ok
          {:ok, 200, _other_change} -> {:error, {:branch_taken, name}}
          other -> failed(other, :read_commit)
        end

      :refused ->
        {:error, {:http, :create_branch, 422}}

      result ->
        result
    end
  end

  @doc "The open draft PR from `head` into `base`: an existing one is reused."
  @spec draft_pr(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def draft_pr(head, base, title, body) do
    with :none <- open_pr(head, base) do
      pr = %{title: title, head: head, base: base, body: body, draft: true}

      case call(:post, "/pulls", pr) do
        {:ok, 201, %{"html_url" => url}} -> pr_url(url)
        # Opened at the same moment by another click: use that one.
        {:ok, 422, _} -> with :none <- open_pr(head, base), do: {:error, {:http, :open_pr, 422}}
        other -> failed(other, :open_pr)
      end
    end
  end

  @doc false
  def forget, do: :persistent_term.erase({__MODULE__, :base})

  defp open_pr(head, base) do
    case call(:get, "/pulls", nil, head: @owner <> ":" <> head, state: "open") do
      {:ok, 200, [%{"html_url" => url, "base" => %{"ref" => ^base}} | _]} -> pr_url(url)
      {:ok, 200, [_other_base | _]} -> {:error, :pr_with_other_base}
      {:ok, 200, []} -> :none
      other -> failed(other, :find_pr)
    end
  end

  defp pr_url(url) when is_binary(url) do
    if String.starts_with?(url, @pulls), do: {:ok, url}, else: {:error, :unexpected_pr_url}
  end

  defp pr_url(_url), do: {:error, :unexpected_pr_url}

  defp read_branch(name) do
    case call(:get, "/git/ref/heads/" <> name) do
      {:ok, 200, %{"object" => %{"sha" => sha}}} when is_binary(sha) -> {:ok, sha}
      {:ok, 404, _} -> :missing
      other -> failed(other, :read_branch)
    end
  end

  # 422 means the branch exists already, or GitHub refused the commit.
  defp create_branch(name, sha) do
    case call(:post, "/git/refs", %{ref: "refs/heads/" <> name, sha: sha}) do
      {:ok, 201, _} ->
        :ok

      {:ok, 422, _} ->
        case read_branch(name) do
          {:ok, ^sha} -> :ok
          {:ok, other} -> {:exists, other}
          :missing -> :refused
          error -> error
        end

      other ->
        failed(other, :create_branch)
    end
  end

  defp failed({:ok, status, _body}, step), do: {:error, {:http, step, status}}
  defp failed({:error, _} = error, _step), do: error

  defp call(method, path, json \\ nil, params \\ []) do
    with {:ok, base} <- base_url() do
      options =
        options(headers: @github, method: method, url: base <> @repo <> path, params: params)
        |> then(&if(json, do: Keyword.put(&1, :json, json), else: &1))

      case Req.request(options) do
        {:ok, %{status: status, body: body}} -> {:ok, status, body}
        {:error, exception} -> {:error, exception}
      end
    end
  end

  # Found once, then kept; a recreated connector is found again after a restart.
  defp base_url do
    case :persistent_term.get({__MODULE__, :base}, nil) do
      nil ->
        with {:ok, base} <- discover() do
          :persistent_term.put({__MODULE__, :base}, base)
          {:ok, base}
        end

      base ->
        {:ok, base}
    end
  end

  defp discover do
    case Req.request(options(method: :get, url: @list)) do
      {:ok, %{status: 200, body: %{"connections" => connections}}} when is_list(connections) ->
        connections
        |> Enum.filter(
          &match?(%{"provider" => "custom_api", "gateway_base_url" => "https://" <> _}, &1)
        )
        |> pick()

      {:ok, %{status: status}} ->
        {:error, {:http, :find_connector, status}}

      {:error, exception} ->
        {:error, exception}
    end
  end

  # The connector named github-fork, or the only custom API connector there is.
  defp pick(found) do
    named = Enum.filter(found, &("github-fork" in [&1["provider_account_name"], &1["name"]]))

    case {named, found} do
      {[%{"gateway_base_url" => url}], _} -> {:ok, url}
      {[], [%{"gateway_base_url" => url}]} -> {:ok, url}
      {[], []} -> {:error, :no_connector}
      _many -> {:error, :ambiguous_connector}
    end
  end

  # GitHub's headers go only to GitHub: the Sprites gateway's own list answers
  # 406 to GitHub's Accept header.
  defp options(extra) do
    [receive_timeout: 30_000, retry: false]
    |> Keyword.merge(extra)
    |> Keyword.merge(Application.get_env(:atavachron, :fork_req_options, []))
  end
end
