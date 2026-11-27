defmodule Atavachron.TriageTest do
  use ExUnit.Case, async: true

  alias Atavachron.{Issues, Triage}

  @pulls "https://github.com/superfly/flyctl/pull/"

  defp event(number, state, opts \\ []) do
    issue = %{
      "number" => number,
      "title" => "PR #{number}",
      "state" => state,
      "html_url" => Keyword.get(opts, :url, @pulls <> Integer.to_string(number))
    }

    issue =
      if Keyword.get(opts, :pr, true),
        do: Map.put(issue, "pull_request", %{"merged_at" => Keyword.get(opts, :merged_at)}),
        else: issue

    %{"event" => Keyword.get(opts, :event, "cross-referenced"), "source" => %{"issue" => issue}}
  end

  defp files_are(paths) do
    Req.Test.stub(Atavachron.Issues, fn conn ->
      Req.Test.json(conn, %{
        "truncated" => false,
        "tree" => Enum.map(paths, &%{"type" => "blob", "path" => &1})
      })
    end)
  end

  # A made-up commit per test, so the cached file list can't leak between tests.
  defp sha, do: "test-#{System.unique_integer([:positive])}"

  test "classifies flyctl pull requests from the timeline and ignores everything else" do
    Req.Test.stub(Atavachron.Issues, fn conn ->
      Req.Test.json(conn, [
        event(5494, "open"),
        event(5500, "closed", merged_at: "2026-11-20T00:00:00Z"),
        event(5501, "closed"),
        event(1, "open", url: "https://github.com/someone/flyctl/pull/1"),
        event(5502, "open", pr: false),
        event(5503, "open", event: "mentioned"),
        event(5494, "open")
      ])
    end)

    assert {:ok, prs} = Triage.linked_prs(5491)

    assert Enum.map(prs, &{&1.number, &1.state}) == [
             {5494, :open},
             {5500, :merged},
             {5501, :closed}
           ]
  end

  test "only an open or merged pull request blocks a run" do
    pr = %{number: 1, title: "t", url: "u", state: :closed}
    refute Triage.blocks?([])
    refute Triage.blocks?([pr])
    assert Triage.blocks?([%{pr | state: :open}])
    assert Triage.blocks?([%{pr | state: :merged}])
  end

  test "a check that can't finish is an error, never an empty list" do
    Req.Test.stub(Atavachron.Issues, &Plug.Conn.send_resp(&1, 403, "rate limited"))
    assert Triage.linked_prs(5491) == {:error, {:http, 403}}
  end

  test "names the files an issue mentions that aren't in flyctl" do
    files_are([
      "internal/httptracing/har.go",
      "internal/command/tokens/create.go",
      ".github/workflows/ci.yml"
    ])

    body = """
    The bug is in `internal/har/har.go` line 42, near internal/sftp/server.go:10.
    Compare github.com/superfly/flyctl/blob/v0.5.2/internal/command/tokens/create.go#L682 and tokens/create.go.
    CI is .github/workflows/ci.yml. It uses github.com/superfly/fly-go/flaps/flaps.go and ./internal/sftp/server.go.
    """

    issue = %Issues{number: 1, title: "t", body: body}

    assert Triage.missing_paths(issue, sha()) == [
             "internal/har/har.go",
             "internal/sftp/server.go"
           ]
  end

  test "an issue that names no files needs no file list" do
    Req.Test.stub(Atavachron.Issues, fn _conn -> flunk("GitHub must not be called") end)
    issue = %Issues{number: 1, title: "Deploy hangs", body: "It hangs on step 3."}
    assert Triage.missing_paths(issue, sha()) == []
  end

  test "a file list that can't be read means unknown, never missing" do
    Req.Test.stub(Atavachron.Issues, &Plug.Conn.send_resp(&1, 403, "rate limited"))
    issue = %Issues{number: 1, title: "t", body: "See internal/sftp/server.go."}
    assert Triage.missing_paths(issue, sha()) == :unknown
  end
end
