defmodule Atavachron.PromptsRulesTest do
  use ExUnit.Case, async: true

  alias Atavachron.{Issues, Prompts}

  test "the fix prompt carries the evidence rules learned from the dry runs" do
    issue = %Issues{number: 1, title: "t", body: "b", url: "u", sha256: "s"}
    prompt = Prompts.fix(issue, "3c7f64a2740792d4bf5d30f91a8772ad22120c1f")

    assert prompt =~ "stop: change nothing and explain what you found"
    assert prompt =~ "never text, names or values that your change adds"
    assert prompt =~ "umask"
    assert prompt =~ "that you can't verify in this repository"
  end

  test "R and the fixes get flyctl's lint rules, and a fix ends with a title for its change" do
    issue = %Issues{number: 1, title: "t", body: "b", url: "u", sha256: "s"}
    sha = "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
    target = %{test: "TestX", package: "cmd", files: ["cmd/x_test.go"]}
    reproduce = Prompts.reproduce(issue, sha)
    fix = Prompts.fix_against_test("b", sha, target, :smallest)

    for prompt <- [reproduce, fix] do
      assert prompt =~ "Run gofmt -l and go vet on"
      assert prompt =~ "put a blank line before a return, break or continue"
    end

    assert fix =~ "end with one last line, Title: followed by a commit title for your change"
    refute reproduce =~ "Title:"
  end
end
