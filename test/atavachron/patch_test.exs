defmodule Atavachron.PatchTest do
  use ExUnit.Case, async: true

  alias Atavachron.Patch

  # Fixtures are real `git diff` output; the hashes are git's.
  @hello ~s|package cmd\nimport "fmt"\nfunc Hello() {\n    fmt.Println("hello")\n}\n|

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

  defp upstream(files), do: fn path -> Map.fetch(files, path) |> or_missing() end
  defp or_missing(:error), do: {:error, :not_found}
  defp or_missing(found), do: found

  test "rebuilds the fixed file and the new test file, each checked against git's hashes" do
    assert {:ok, [test_file, fixed]} =
             Patch.build([@test_diff, @fix], upstream(%{"cmd/hello.go" => @hello}))

    assert test_file.path == "cmd/hello_test.go"
    assert test_file.sha == "9b245caa376ff0f663f72b823e2b0f825328c9a6"
    assert test_file.content =~ ~s|t.Error("says hello")|

    assert fixed.path == "cmd/hello.go"
    assert fixed.sha == "56385e303dd17e438407ab01df3c677dcb8e77b5"
    assert fixed.content == String.replace(@hello, ~s|"hello"|, ~s|"hello, world"|)
  end

  test "an original that isn't the diff's base is refused before anything is applied" do
    changed = String.replace(@hello, "fmt", "log")

    assert Patch.build([@fix], upstream(%{"cmd/hello.go" => changed})) ==
             {:error, {"cmd/hello.go", :base_mismatch}}

    assert Patch.build([@fix], upstream(%{})) ==
             {:error, {"cmd/hello.go", {:original, :not_found}}}
  end

  test "a diff edited after it was made is caught by the result's hash" do
    edited = String.replace(@fix, "hello, world", "hello, World")

    assert Patch.build([edited], upstream(%{"cmd/hello.go" => @hello})) ==
             {:error, {"cmd/hello.go", :result_mismatch}}
  end

  test "a missing newline at the end of a file, either way round" do
    adds_newline =
      "diff --git a/n.txt b/n.txt\nindex 0a207c0..0f7bc76 100644\n--- a/n.txt\n+++ b/n.txt\n" <>
        "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n"

    drops_newline =
      "diff --git a/e.txt b/e.txt\nindex 422c2b7..817f660 100644\n--- a/e.txt\n+++ b/e.txt\n" <>
        "@@ -1,2 +1,2 @@\n a\n-b\n+c\n\\ No newline at end of file\n"

    assert {:ok, [%{content: "a\nc\n"}, %{content: "a\nc"}]} =
             Patch.build(
               [adds_newline, drops_newline],
               upstream(%{"n.txt" => "a\nb", "e.txt" => "a\nb\n"})
             )
  end

  test "an empty unchanged line whose space was stripped still applies" do
    stripped =
      "diff --git a/b.txt b/b.txt\nindex a1a53b5..bc8fe6d 100644\n--- a/b.txt\n+++ b/b.txt\n" <>
        "@@ -1,3 +1,3 @@\n a\n\n-b\n+c\n"

    assert {:ok, [%{content: "a\n\nc\n"}]} =
             Patch.build([stripped], upstream(%{"b.txt" => "a\n\nb\n"}))

    # A diff stored trimmed loses its last line when that line is blank.
    trimmed =
      "diff --git a/t.txt b/t.txt\nindex bfdaa0f..f58c2ef 100644\n--- a/t.txt\n+++ b/t.txt\n" <>
        "@@ -1,3 +1,3 @@\n a\n-b\n+c"

    assert {:ok, [%{content: "a\nc\n\n"}]} =
             Patch.build([trimmed], upstream(%{"t.txt" => "a\nb\n\n"}))
  end

  test "only plain added or changed files are accepted; everything else is refused" do
    header = fn path -> "diff --git a/#{path} b/#{path}\n" end
    none = upstream(%{})

    refused = [
      {header.("x.go") <>
         "deleted file mode 100644\nindex 587be6b..0000000\n--- a/x.go\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\n",
       {"x.go", :unsupported_change}},
      {header.("x.go") <> "old mode 100644\nnew mode 100755\n", {"x.go", :unsupported_change}},
      {header.("x.dat") <>
         "index bdc955b..8835708 100644\nBinary files a/x.dat and b/x.dat differ\n",
       {"x.dat", :unsupported_change}},
      {"diff --git a/old.go b/new.go\nsimilarity index 100%\nrename from old.go\nrename to new.go\n",
       :unsupported_header},
      {header.("x.go") <>
         "index 587be6b..7f41e55 100755\n--- a/x.go\n+++ b/x.go\n@@ -1 +1 @@\n-x\n+y\n",
       {"x.go", :unsupported_mode}},
      {~s|diff --git "a/x\\ty.go" "b/x\\ty.go"\n|, :unsupported_header},
      {header.("../x.go") <> "index 587be6b..7f41e55 100644\n", :unsafe_path},
      {header.(".git/config") <> "index 587be6b..7f41e55 100644\n", :unsafe_path},
      {header.("x.go") <>
         "index 587be6b..7f41e55 100644\n--- a/x.go\n+++ b/x.go\n@@ -1,2 +1,2 @@\n-x\n",
       :truncated_hunk},
      {"just some text\n", :not_a_git_diff},
      {"", :empty_diff}
    ]

    for {diff, reason} <- refused do
      assert Patch.build([diff], none) == {:error, reason}, "expected #{inspect(reason)}"
    end

    assert Patch.build([@fix, @fix], none) == {:error, :file_in_two_diffs}
  end

  test "an unchanged line that doesn't match the original is refused, never fuzzed" do
    {:ok, [%{hunks: hunks}]} = Patch.parse(@fix)
    shifted = String.replace(@hello, "func Hello", "func Hi")

    assert Patch.apply_hunks(shifted, hunks) == {:error, :context_mismatch}
    assert Patch.apply_hunks("package cmd\n", hunks) == {:error, :context_mismatch}
  end

  test "blob_sha is git's hash-object" do
    assert Patch.blob_sha("hello\n") == "ce013625030ba8dba906f756967f9e9ca394464a"
    assert Patch.blob_sha("") == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
  end
end
