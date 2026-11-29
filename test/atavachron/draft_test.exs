defmodule Atavachron.DraftTest do
  use Atavachron.DataCase, async: false
  @moduletag :capture_log

  alias Atavachron.{Draft, Fork, Patch, Repo, Workers}
  alias Atavachron.Records.{Attempt, Run}

  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @fork "/custom_api/gh/repos/alimnastaev/flyctl"
  # What a person gives on the Draft PR card.
  @form [title: "Run the -C command in fly ssh sftp shell", docs: "na"]
  @hello ~s|package cmd\nimport "fmt"\nfunc Hello() {\n    fmt.Println("hello")\n}\n|

  # Real `git diff` output (the same fixtures as PatchTest).
  @fix ~S"""
  diff --git a/cmd/hello.go b/cmd/hello.go
  index a4af3ba..56385e3 100644
  --- a/cmd/hello.go
  +++ b/cmd/hello.go
  @@ -1,5 +1,5 @@
   package cmd
   import "fmt"
   func Hello() {
  -    fmt.Println("hello")
  +    fmt.Println("hello, world")
   }
  """

  @test_diff ~S"""
  diff --git a/cmd/hello_test.go b/cmd/hello_test.go
  new file mode 100644
  index 0000000..9b245ca
  --- /dev/null
  +++ b/cmd/hello_test.go
  @@ -0,0 +1,5 @@
  +package cmd
  +import "testing"
  +func TestHello(t *testing.T) {
  +    t.Error("says hello")
  +}
  """

  @passes %{
    "approved_test" => %{"result" => "passes"},
    "package_tests" => %{"result" => "passes"},
    "test_untouched" => true
  }

  setup do
    Fork.forget()
    on_exit(&Fork.forget/0)

    {:ok, _} =
      Workers.register("atavachron-worker-a", "atavachron baseline flyctl 3c7f64a sealed", @sha)

    :ok
  end

  defp run_in_fix_review(opts \\ []) do
    run =
      %Run{}
      |> Run.changeset(%{
        issue_number: 3577,
        issue_title: "flyctl ssh sftp shell -C not working @someone #12",
        issue_url: "https://github.com/superfly/flyctl/issues/3577",
        upstream_sha: @sha,
        state: Keyword.get(opts, :state, "fix_review"),
        winner_label: "B"
      })
      |> Ecto.Changeset.put_change(:repro, %{
        "test" => "TestHello",
        "package" => "cmd",
        "diff" => @test_diff
      })
      |> Repo.insert!()

    worker = Workers.get!("atavachron-worker-a")
    at = ~U[2026-11-28 16:47:12.123456Z]

    for {label, evidence, summary} <- [
          {"B", %{"strategy" => "root cause", "checks" => @passes},
           "**Cause:** see #5494, ask @maintainer"},
          {"W", %{"strategy" => "replay of B", "checks" => Keyword.get(opts, :w_checks, @passes)},
           nil}
        ] do
      %Attempt{}
      |> Attempt.changeset(%{
        run_id: run.id,
        worker_id: worker.id,
        label: label,
        try_number: 1,
        state: "finished",
        started_at: at,
        finished_at: at,
        diff: @fix,
        output_tail: summary,
        evidence: evidence
      })
      |> Repo.insert!()
    end

    run
  end

  # Public GitHub (the bug report's timeline, flyctl's files) and the fork
  # through the connector. Every fork request is sent to the test.
  defp github(overrides \\ %{}) do
    test = self()

    Req.Test.stub(Atavachron.Issues, fn conn ->
      case conn.request_path do
        "/repos/superfly/flyctl/issues/3577/timeline" ->
          Req.Test.json(conn, Map.get(overrides, :timeline, []))

        "/repos/superfly/flyctl/contents/cmd/hello.go" ->
          Plug.Conn.send_resp(conn, 200, Map.get(overrides, :hello, @hello))
      end
    end)

    Req.Test.stub(Atavachron.Fork, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      json = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test, {:github, conn.method, conn.request_path, json})

      # Like the real gateway, its list answers 406 to GitHub's Accept header.
      gateway_list? = conn.request_path == "/v1/gateway/list"
      github_accept? = Enum.any?(Plug.Conn.get_req_header(conn, "accept"), &(&1 =~ "github"))

      case if(gateway_list? and github_accept?, do: :refused, else: conn.request_path) do
        :refused ->
          reply(conn, 406, %{})

        "/v1/gateway/list" ->
          reply(conn, 200, %{
            "connections" => [
              %{
                "provider" => "typesafe",
                "gateway_base_url" => "https://gateway.test/typesafe/j"
              },
              %{
                "provider" => "custom_api",
                "provider_account_name" => "github-fork",
                "gateway_base_url" => "https://gateway.test/custom_api/gh"
              }
            ]
          })

        @fork <> path ->
          case Map.fetch(overrides, {conn.method, path}) do
            {:ok, answer} -> answer.(conn, json)
            :error -> fake_github(conn, conn.method, path, json)
          end
      end
    end)
  end

  defp fake_github(conn, "GET", "", _),
    do: reply(conn, 200, %{"full_name" => "alimnastaev/flyctl", "fork" => true})

  defp fake_github(conn, "GET", "/git/ref/heads/" <> _, _), do: reply(conn, 404, %{})
  defp fake_github(conn, "POST", "/git/refs", _), do: reply(conn, 201, %{})

  defp fake_github(conn, "GET", "/git/commits/" <> sha, _) when sha == @sha,
    do: reply(conn, 200, %{"tree" => %{"sha" => "basetree"}})

  defp fake_github(conn, "POST", "/git/blobs", %{"content" => content}),
    do: reply(conn, 201, %{"sha" => Patch.blob_sha(Base.decode64!(content))})

  defp fake_github(conn, "POST", "/git/trees", _), do: reply(conn, 201, %{"sha" => "newtree"})
  defp fake_github(conn, "POST", "/git/commits", _), do: reply(conn, 201, %{"sha" => "newcommit"})
  defp fake_github(conn, "GET", "/pulls", _), do: reply(conn, 200, [])

  defp fake_github(conn, "POST", "/pulls", _),
    do: reply(conn, 201, %{"html_url" => "https://github.com/alimnastaev/flyctl/pull/1"})

  defp reply(conn, status, data) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(data))
  end

  defp requests(acc \\ []) do
    receive do
      {:github, method, path, json} -> requests([{method, path, json} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp body_of(requests, method, path) do
    Enum.find_value(requests, fn
      {^method, ^path, json} -> json
      _other -> nil
    end)
  end

  test "drafts the PR: files rebuilt and checked, every write inside the fork, the link kept" do
    run = run_in_fix_review()
    github()

    assert Draft.draft(run.id, @form) == {:ok, "https://github.com/alimnastaev/flyctl/pull/1"}

    assert %{state: "pr_drafted", pr_url: "https://github.com/alimnastaev/flyctl/pull/1"} =
             Repo.get!(Run, run.id)

    requests = requests()

    for {method, path, _json} <- requests, method != "GET" do
      assert String.starts_with?(path, @fork <> "/"), "a write outside the fork: #{path}"
    end

    blobs = for {"POST", @fork <> "/git/blobs", json} <- requests, do: json["content"]
    assert length(blobs) == 2

    commit = body_of(requests, "POST", @fork <> "/git/commits")
    assert commit["parents"] == [@sha] and commit["tree"] == "newtree"
    assert commit["author"]["name"] == "atavachron"
    assert commit["author"]["date"] == "2026-11-28T16:47:12Z"

    pr = body_of(requests, "POST", @fork <> "/pulls")
    assert pr["draft"] == true
    assert pr["head"] == "atavachron/run-#{run.id}-issue-3577"
    assert pr["base"] == "atavachron/base-3c7f64a"
    refute pr["title"] =~ ~r/[@#]/

    # Drafting again only returns the link: nothing is asked of GitHub.
    assert Draft.draft(run.id, @form) == {:ok, "https://github.com/alimnastaev/flyctl/pull/1"}
    assert requests() == []
  end

  test "a flyctl PR that now references the bug report stops everything, before any write" do
    run = run_in_fix_review()

    github(%{
      timeline: [
        %{
          "event" => "cross-referenced",
          "source" => %{
            "issue" => %{
              "number" => 5494,
              "title" => "fix it",
              "state" => "open",
              "html_url" => "https://github.com/superfly/flyctl/pull/5494",
              "pull_request" => %{"merged_at" => nil}
            }
          }
        }
      ]
    })

    assert Draft.draft(run.id, @form) == {:error, {:pr_exists, 5494}}
    assert requests() == []
    assert %{state: "fix_review", pr_url: nil} = Repo.get!(Run, run.id)
  end

  test "a flyctl file that isn't the diff's base stops before the fork is touched" do
    run = run_in_fix_review()
    github(%{hello: @hello <> "// changed upstream\n"})

    assert Draft.draft(run.id, @form) == {:error, {"cmd/hello.go", :base_mismatch}}
    assert requests() == []
  end

  test "a retry reuses a branch holding the same change, and the open PR" do
    run = run_in_fix_review()
    branch = "atavachron/run-#{run.id}-issue-3577"

    github(%{
      {"POST", "/git/refs"} => fn conn, json ->
        if json["ref"] == "refs/heads/" <> branch,
          do: reply(conn, 422, %{"message" => "Reference already exists"}),
          else: reply(conn, 201, %{})
      end,
      {"GET", "/git/ref/heads/" <> branch} => fn conn, _ ->
        reply(conn, 200, %{"object" => %{"sha" => "earlier"}})
      end,
      {"GET", "/git/commits/earlier"} => fn conn, _ ->
        reply(conn, 200, %{"tree" => %{"sha" => "newtree"}, "parents" => [%{"sha" => @sha}]})
      end,
      {"GET", "/pulls"} => fn conn, _ ->
        reply(conn, 200, [
          %{
            "html_url" => "https://github.com/alimnastaev/flyctl/pull/7",
            "base" => %{"ref" => "atavachron/base-3c7f64a"}
          }
        ])
      end
    })

    assert Draft.draft(run.id, @form) == {:ok, "https://github.com/alimnastaev/flyctl/pull/7"}
    refute body_of(requests(), "POST", @fork <> "/pulls")
  end

  test "a branch holding a different change is never overwritten" do
    run = run_in_fix_review()
    branch = "atavachron/run-#{run.id}-issue-3577"

    github(%{
      {"POST", "/git/refs"} => fn conn, json ->
        if json["ref"] == "refs/heads/" <> branch,
          do: reply(conn, 422, %{}),
          else: reply(conn, 201, %{})
      end,
      {"GET", "/git/ref/heads/" <> branch} => fn conn, _ ->
        reply(conn, 200, %{"object" => %{"sha" => "someone-else"}})
      end,
      {"GET", "/git/commits/someone-else"} => fn conn, _ ->
        reply(conn, 200, %{"tree" => %{"sha" => "othertree"}, "parents" => [%{"sha" => @sha}]})
      end
    })

    assert Draft.draft(run.id, @form) == {:error, {:branch_taken, branch}}
    assert %{state: "fix_review"} = Repo.get!(Run, run.id)
  end

  test "a connector that doesn't reach the fork is refused before any write" do
    run = run_in_fix_review()

    github(%{
      {"GET", ""} => fn conn, _ ->
        reply(conn, 200, %{"full_name" => "someone/else", "fork" => true})
      end
    })

    assert Draft.draft(run.id, @form) == {:error, :not_the_fork}
    assert Enum.all?(requests(), fn {method, _, _} -> method == "GET" end)
  end

  test "only a run whose chosen fix passed its clean replay can be drafted" do
    github()

    choosing = run_in_fix_review(state: "judging")
    assert Draft.draft(choosing.id) == {:error, :not_ready}

    failed_replay =
      run_in_fix_review(w_checks: Map.put(@passes, "approved_test", %{"result" => "fails"}))

    assert Draft.draft(failed_replay.id) == {:error, :replay_not_passed}
    assert requests() == []
  end

  test "the PR text links nothing in superfly/flyctl and says what wasn't proved" do
    run = %Run{
      id: 10,
      issue_number: 3577,
      issue_title: "sftp -C @someone #12 https://github.com/superfly/flyctl/issues/12",
      upstream_sha: @sha
    }

    test = %{test: "TestX", package: "cmd", diff: ~s|+import "go/parser"\n|}

    w = %Attempt{
      finished_at: ~U[2026-11-28 16:47:12Z],
      evidence: %{
        "checks" => %{"package_tests" => %{"result" => "fails", "failing" => ["TestY"]}}
      }
    }

    fix = %Attempt{
      label: "B",
      evidence: %{"strategy" => "root cause"},
      output_tail: "see #5494, ask @maintainer\n```go\nx := 1\n```"
    }

    texts = Draft.texts(run, test, w, fix)
    outside_code = String.replace(texts.body, ~r/^(`{3,})text\n.*?\n\1$/ms, "")
    outside_code = String.replace(outside_code, ~r/`[^`\n]*`/, "")

    refute texts.title =~ ~r/[@#]/
    refute texts.message =~ ~r/[@#]/
    refute outside_code =~ ~r/[@#]\w/
    refute outside_code =~ "://"
    refute texts.message =~ "://"
    assert texts.body =~ "````text\nsee #5494"
    assert texts.body =~ "never run against a real Fly.io machine"
    assert texts.body =~ "reads flyctl's source"
    assert texts.body =~ "these package tests fail: TestY"
  end

  test "the person's title and box go on the PR and the commit, cleaned of @ and #" do
    run = run_in_fix_review()
    github()

    assert {:ok, _url} =
             Draft.draft(run.id, title: "  Reject @x services   #5 without ports ", docs: "fresh")

    requests = requests()
    title = "Reject x services 5 without ports"
    pr = body_of(requests, "POST", @fork <> "/pulls")
    assert pr["title"] == title
    assert pr["body"] =~ "- [x] Fresh Produce\n- [ ] In superfly/docs"
    message = body_of(requests, "POST", @fork <> "/git/commits")["message"]
    assert String.starts_with?(message, title <> "\n\nReported in superfly/flyctl issue 3577: ")
  end

  test "with nothing changed, the title comes from the bug report and n/a is ticked" do
    run = run_in_fix_review()
    github()

    assert {:ok, _url} = Draft.draft(run.id, title: "  @ #  ", docs: "yes")

    pr = body_of(requests(), "POST", @fork <> "/pulls")
    assert String.starts_with?(pr["title"], "Fix: flyctl ssh sftp shell -C not working")
    refute pr["title"] =~ ~r/[@#]/
    assert pr["body"] =~ "- [ ] Fresh Produce\n"
    assert pr["body"] =~ "- [x] n/a\n"
  end

  test "the PR follows flyctl's template and says nothing about the tool" do
    run = %Run{
      id: 10,
      issue_number: 3577,
      issue_title: "sftp [-C](x) `ignored`",
      upstream_sha: @sha
    }

    test = %{test: "TestX", package: "cmd", diff: "+func TestX(t *testing.T) {}\n"}
    w = %Attempt{diff: @fix, evidence: %{"checks" => @passes}}
    fix = %Attempt{label: "B", evidence: %{"strategy" => "root cause"}, output_tail: "Cause: x"}
    texts = Draft.texts(run, test, w, fix, @form)

    for part <- [
          "### Change Summary\n\nWhat and Why: fixes \"sftp -C x ignored\", reported in `superfly/flyctl#3577`.",
          "\n\nHow: the change is in `cmd/hello.go`. Claude wrote the test, the change",
          "```text\nCause: x\n```\n\nRelated to: `superfly/flyctl#3577`\n\n---\n\n",
          "### Documentation\n\n- [ ] Fresh Produce\n- [ ] In superfly/docs, or asked for help from docs team\n- [x] n/a\n",
          "### How it was checked\n",
          "### Not checked\n"
        ] do
      assert texts.body =~ part
    end

    for tool <- ["atavachron", "run 10", "fix B", "root cause", "worker", "replay"] do
      refute texts.body =~ tool
      refute texts.message =~ tool
    end

    assert texts.title == "Run the -C command in fly ssh sftp shell"

    assert texts.message ==
             "Run the -C command in fly ssh sftp shell\n\nReported in superfly/flyctl issue 3577: \"sftp -C x ignored\".\nTestX reproduces it and fails without this change.\n"

    unchanged = Draft.texts(run, test, w, fix, title: " @ # ", docs: "yes")
    assert unchanged.title == "Fix: sftp -C x ignored" and unchanged.docs == "na"
    assert unchanged.body =~ "- [x] n/a\n"
  end

  test "the title starts as Claude's for its change, and that line leaves the description" do
    run = %Run{
      id: 16,
      issue_number: 2521,
      issue_title: "no internal port or protocol",
      upstream_sha: @sha
    }

    test = %{test: "TestX", package: "cmd", diff: "+func TestX(t *testing.T) {}\n"}
    w = %Attempt{diff: @fix, evidence: %{"checks" => @passes}}

    fix = %Attempt{
      label: "B",
      output_tail: "Cause: x\n\nTitle: Reject @services #5 without internal_port \n"
    }

    texts = Draft.texts(run, test, w, fix)
    assert texts.title == "Reject services 5 without internal_port"
    assert String.starts_with?(texts.message, "Reject services 5 without internal_port\n\n")
    assert texts.body =~ "```text\nCause: x\n```"
    refute texts.body =~ "Title:"

    assert Draft.texts(run, test, w, fix, title: "A person's title").title == "A person's title"

    assert Draft.texts(run, test, w, %{fix | output_tail: "Cause: x"}).title ==
             "Fix: no internal port or protocol"
  end
end
