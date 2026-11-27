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
end
