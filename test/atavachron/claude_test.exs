defmodule Atavachron.ClaudeTest do
  use ExUnit.Case, async: true

  alias Atavachron.Claude

  test "Claude never gets web tools, whatever the options" do
    for opts <- [[], [budget_usd: 1.0], [model: "opus", budget_usd: 0.1]] do
      argv = Claude.argv("fix the bug", opts)
      tools = Enum.find_index(argv, &(&1 == "--disallowedTools"))
      assert tools, "no --disallowedTools in #{inspect(argv)}"
      assert Enum.at(argv, tools + 1) == "WebFetch,WebSearch"
      # The flag takes several values, so another flag must follow: it can't swallow anything.
      assert String.starts_with?(Enum.at(argv, tools + 2), "--")
    end
  end

  test "the prompt stays the argument right after -p" do
    assert [_claude, "-p", "fix the bug" | _] = Claude.argv("fix the bug")
  end
end
