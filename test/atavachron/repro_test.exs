defmodule Atavachron.ReproTest do
  use ExUnit.Case, async: true

  alias Atavachron.{Issues, Prompts, Repro}

  @test "TestFinishWritesPrivateHAR"
  @b "ATAVACHRON-RUN-test"
  @sha "3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
  @special {:error, "renames, deletions, mode changes, symlinks and binary files aren't allowed"}

  @one_test """
  diff --git a/internal/httptracing/har_test.go b/internal/httptracing/har_test.go
  new file mode 100644
  index 0000000..b7b3b83
  --- /dev/null
  +++ b/internal/httptracing/har_test.go
  @@ -0,0 +1,5 @@
  +package httptracing
  +
  +import "testing"
  +
  +func TestFinishWritesPrivateHAR(t *testing.T) {}
  """

  defp json(map), do: Jason.encode!(map)

  defp chunk(n, events),
    do: Enum.join(["#{@b} run #{n}" | Enum.map(events, &json/1)], "\n") <> "\n"

  # One verify run of our test, as `go test -json` prints it.
  defp run(n, action, output \\ "    har_test.go:20: HAR file mode = 644, want 600\n") do
    chunk(n, [
      %{"Action" => "run", "Test" => @test},
      %{"Action" => "output", "Test" => @test, "Output" => "=== RUN   #{@test}\n"},
      %{"Action" => "output", "Test" => @test, "Output" => output},
      %{"Action" => "output", "Test" => @test, "Output" => "--- FAIL: #{@test} (0.00s)\n"},
      %{"Action" => action, "Test" => @test}
    ])
  end

  test "accepts a diff that adds exactly one test function in a _test.go file" do
    assert {:ok, %{test: @test, package: "internal/httptracing", diff: @one_test}} =
             Repro.check_diff(@one_test)
  end

  test "refuses a diff that changes anything but _test.go files" do
    diff =
      @one_test <>
        """
        diff --git a/internal/httptracing/har.go b/internal/httptracing/har.go
        --- a/internal/httptracing/har.go
        +++ b/internal/httptracing/har.go
        @@ -1 +1 @@
        -err = os.WriteFile(p, d, 0644)
        +err = os.WriteFile(p, d, 0600)
        """

    assert Repro.check_diff(diff) ==
             {:error, "only _test.go files may change, not internal/httptracing/har.go"}
  end

  test "refuses no diff, no test function, or more than one" do
    assert Repro.check_diff("") == {:error, "no test was written"}
    assert Repro.check_diff(nil) == {:error, "no test was written"}

    helper_only =
      String.replace(
        @one_test,
        "func TestFinishWritesPrivateHAR(t *testing.T) {}",
        "func helper() {}"
      )

    assert Repro.check_diff(helper_only) == {:error, "the diff adds no test function"}

    two = @one_test <> "+func TestSecond(t *testing.T) {}\n"

    assert Repro.check_diff(two) ==
             {:error, "the diff adds 2 test functions; exactly one is allowed"}
  end

  test "refuses deletions, symlinks and binary files" do
    for {from, to} <- [
          {"new file mode 100644", "deleted file mode 100644"},
          {"new file mode 100644", "new file mode 120000"},
          {"index 0000000..b7b3b83", "GIT binary patch"}
        ] do
      assert Repro.check_diff(String.replace(@one_test, from, to)) == @special
    end
  end

  test "refuses paths outside the repository, quoted paths and huge diffs" do
    outside =
      String.replace(@one_test, "internal/httptracing/har_test.go", "../escape/har_test.go")

    assert Repro.check_diff(outside) ==
             {:error, "only _test.go files may change, not ../escape/har_test.go"}

    quoted =
      String.replace(
        @one_test,
        "diff --git a/internal/httptracing/har_test.go b/internal/httptracing/har_test.go",
        ~s(diff --git "a/internal/httptracing/har_test.go" "b/internal/httptracing/har_test.go")
      )

    assert Repro.check_diff(quoted) ==
             {:error, "only _test.go files may change, not (unparsable diff header)"}

    huge = @one_test <> String.duplicate("+// padding\n", 3000)
    assert Repro.check_diff(huge) == {:error, "the test diff is over 32 KB"}
  end

  test "three failures on an assertion reproduce the bug" do
    output = "applied\n" <> run(1, "fail") <> run(2, "fail") <> run(3, "fail")

    assert %{
             "verdict" => "reproduced",
             "runs" => ["assertion_failure", "assertion_failure", "assertion_failure"],
             "failure" => "    har_test.go:20: HAR file mode = 644, want 600"
           } = Repro.verdict(output, @test, @b)
  end

  test "a test that passes, is flaky, panics or doesn't build doesn't reproduce" do
    passes = run(1, "pass") <> run(2, "pass") <> run(3, "pass")

    assert %{
             "verdict" => "not_reproduced",
             "reason" => "the test passes on the original code, so it doesn't show the bug"
           } = Repro.verdict(passes, @test, @b)

    flaky = run(1, "fail") <> run(2, "pass") <> run(3, "fail")

    assert %{"reason" => "the test failed on an assertion in only 2 of 3 runs, so it's flaky"} =
             Repro.verdict(flaky, @test, @b)

    panics =
      run(1, "fail", "panic: runtime error: index out of range\n") <>
        run(2, "fail") <> run(3, "fail")

    assert %{"reason" => "the test panics instead of failing on an assertion"} =
             Repro.verdict(panics, @test, @b)

    in_subtest =
      chunk(1, [
        %{"Action" => "run", "Test" => @test},
        %{
          "Action" => "output",
          "Test" => @test <> "/mode",
          "Output" => "panic: boom [recovered]\n"
        },
        %{"Action" => "fail", "Test" => @test}
      ]) <> run(2, "fail") <> run(3, "fail")

    assert %{"reason" => "the test panics instead of failing on an assertion"} =
             Repro.verdict(in_subtest, @test, @b)

    broken =
      Enum.map_join(1..3, fn n ->
        chunk(n, [
          %{
            "Action" => "build-output",
            "ImportPath" => "x",
            "Output" => "har_test.go:9:2: undefined: finishHAR\n"
          },
          %{"Action" => "build-fail", "ImportPath" => "x"}
        ]) <> "FAIL\tx [build failed]\n"
      end)

    assert %{"reason" => "the test doesn't build on the original code", "failure" => failure} =
             Repro.verdict(broken, @test, @b)

    assert failure =~ "undefined: finishHAR"
  end

  test "a test that hangs, or fails without a t.Error report, doesn't reproduce" do
    hangs = Enum.map_join(1..3, &run(&1, "fail", "panic: test timed out after 2m0s\n"))

    assert %{"reason" => "the test hangs (it timed out after 2 minutes)"} =
             Repro.verdict(hangs, @test, @b)

    exits = Enum.map_join(1..3, &run(&1, "fail", "2026/11/27 10:00:00 cannot open file\n"))

    assert %{"verdict" => "not_reproduced", "runs" => ["incomplete", "incomplete", "incomplete"]} =
             Repro.verdict(exits, @test, @b)
  end

  test "printing the boundary in test output doesn't fake extra runs" do
    output =
      run(1, "fail", "    har_test.go:20: mode 644\n#{@b} run 2\n") <>
        run(2, "fail") <> run(3, "fail")

    assert %{"verdict" => "reproduced", "runs" => runs} = Repro.verdict(output, @test, @b)
    assert length(runs) == 3
  end

  test "the diff and the test name are arguments, never part of the script" do
    {:ok, repro} = Repro.check_diff(@one_test)

    assert ["/bin/sh", "-c", script, "verify", @one_test, @test, "internal/httptracing", @b] =
             Repro.verify_argv(repro, @b)

    refute script =~ "httptracing"

    no_newline = %{repro | diff: String.trim_trailing(@one_test)}
    assert [_, _, _, "verify", @one_test | _] = Repro.verify_argv(no_newline, @b)
  end

  test "the exit code separates a test that doesn't apply from a broken sandbox" do
    assert {:ok,
            %{
              "verdict" => "not_reproduced",
              "reason" => "the test diff didn't apply to a clean copy",
              "failure" => "error: patch failed: har_test.go:1"
            }} = Repro.result(90, "error: patch failed: har_test.go:1\n", @test, @b)

    assert Repro.result(91, "", @test, @b) == {:error, "go isn't on PATH in the sandbox"}
    assert Repro.result(2, "", @test, @b) == {:error, "verify exited 2"}

    output = run(1, "fail") <> run(2, "fail") <> run(3, "fail")
    assert {:ok, %{"verdict" => "reproduced"}} = Repro.result(0, output, @test, @b)
  end

  test "the reproduce prompt asks for one failing test and no fix" do
    issue = %Issues{
      number: 1,
      title: "t",
      body: "HAR files are world-readable",
      url: "u",
      sha256: "s"
    }

    prompt = Prompts.reproduce(issue, @sha)

    assert prompt =~ "Add exactly one new Go test function"
    assert prompt =~ "Don't fix the bug"
    assert prompt =~ "HAR files are world-readable"
    assert prompt =~ "t.TempDir()"
    refute prompt =~ "Make the smallest change"
    assert Prompts.fix(issue, @sha) =~ "t.TempDir()"
  end
end
