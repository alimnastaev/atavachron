defmodule AtavachronWeb.CodeViewTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AtavachronWeb.CodeView

  @added ~s|if cmdline := flag.GetString(ctx, "command"); cmdline != "" { // -C|
  @diff Enum.join(
          [
            "diff --git a/internal/command/ssh/sftp.go b/internal/command/ssh/sftp.go",
            "index f487911..37ab18b 100644",
            "--- a/internal/command/ssh/sftp.go",
            "+++ b/internal/command/ssh/sftp.go",
            "@@ -954,6 +975,22 @@ func runShell(ctx context.Context) error {",
            " defer ftp.Close()",
            "+" <> @added,
            "-return nil"
          ],
          "\n"
        )

  test "each line takes its kind from the diff: file, header, hunk, added, removed, context" do
    kinds = for {kind, sign, _tokens} <- CodeView.lines(@diff), do: {kind, sign}

    assert kinds == [
             {:file, ""},
             {:meta, ""},
             {:meta, ""},
             {:meta, ""},
             {:hunk, ""},
             {:context, " "},
             {:add, "+"},
             {:del, "-"}
           ]
  end

  test "lines of .go files are split into Go tokens, and nothing is lost" do
    {:add, "+", tokens} = Enum.at(CodeView.lines(@diff), 6)
    classes = Map.new(tokens, fn {css, text} -> {text, css} end)

    assert classes["if"] == "text-secondary"
    assert classes[~s("command")] == "text-warning"
    assert classes["// -C"] =~ "italic"
    assert classes["flag"] == nil
    assert Enum.map_join(tokens, &elem(&1, 1)) == @added
  end

  test "other files are coloured by line only" do
    lines =
      CodeView.lines(
        "diff --git a/go.mod b/go.mod\nindex 1..2 100644\n--- a/go.mod\n+++ b/go.mod\n@@ -1 +1 @@\n+go 1.25 // if"
      )

    assert List.last(lines) == {:add, "+", [{nil, "go 1.25 // if"}]}
  end

  test "the text is escaped, and nothing renders without a diff" do
    html =
      render_component(&CodeView.diff/1,
        text: ~s|diff --git a/x.go b/x.go\n@@ -1 +1 @@\n+s := "<script>alert(1)</script>"|
      )

    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>"
    assert html =~ "bg-success/15"
    assert String.trim(render_component(&CodeView.diff/1, text: nil)) == ""
  end
end
