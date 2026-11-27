defmodule Atavachron.Repro do
  @moduledoc """
  The reproduction gate: before any fix, Claude writes one test (attempt R), and
  code proves it reproduces the bug (attempt V).

    * `check_diff/1` accepts R's diff only if it changes nothing but plain
      `_test.go` files and adds exactly one `func TestXxx(t *testing.T)`.
    * `verify_argv/2` applies that test to a freshly cleaned copy and runs it
      three times; `result/4` reads the exit code and `verdict/3` the
      `go test -json` output. Every run must build, run the test and fail it
      through a `t.Error`/`t.Fatal` report. A pass, a skip, a hang, a panic, a
      build failure, a flaky result or a diff that doesn't apply means
      "not reproduced".

  The diff, the test name and the package reach the shell only as arguments,
  never as part of the script. Runs are separated by a random boundary, so
  ordinary test output can't fake extra runs. A test written to cheat runs as
  the same user and could still find the boundary, so the verdict is evidence
  for the human review, not a replacement for it. Test output is untrusted: it's
  stored cut short and shown escaped.
  """

  @runs 3
  @max_diff 32_768
  # Exit codes of @script; keep them in step with it.
  @apply_failed 90
  @no_go 91

  @test_func ~r/^\+func (Test(?:[A-Z0-9_][A-Za-z0-9_]*)?)\(t \*testing\.T\)/
  @test_path ~r{\A(?:[A-Za-z0-9_][A-Za-z0-9_.-]*/)*[A-Za-z0-9_][A-Za-z0-9_.-]*_test\.go\z}
  @mode_line ~r/\A(?:new file mode|index [0-9a-f]+\.\.[0-9a-f]+) [0-7]+\z/
  @reported ~r/^\s+\S+\.go:[0-9]+: /m
  @forbidden [
    "GIT binary patch",
    "Binary files ",
    "rename from ",
    "rename to ",
    "copy from ",
    "copy to ",
    "deleted file mode ",
    "old mode ",
    "new mode ",
    "similarity index "
  ]

  # Each run gets 2 minutes, so a hanging test ends as "not reproduced" inside
  # the attempt's timeout, instead of timing out the attempt (an infra error the
  # controller would retry).
  @script ~S"""
  set -eu
  command -v go >/dev/null 2>&1 || exit 91
  printf '%s' "$1" | git -c core.fsmonitor=false -c core.hooksPath=/dev/null apply --whitespace=nowarn - 2>&1 || exit 90
  i=1
  while [ "$i" -le 3 ]; do
    echo "$4 run $i"
    go test -count=1 -json -timeout 2m -run "^$2\$" "./$3" 2>&1 || true
    i=$((i + 1))
  done
  """

  @type repro :: %{test: String.t(), package: String.t(), diff: String.t()}

  @doc "Accepts R's diff, or says why not."
  @spec check_diff(String.t() | nil) :: {:ok, repro()} | {:error, String.t()}
  def check_diff(diff) when diff in [nil, ""], do: {:error, "no test was written"}

  def check_diff(diff) when is_binary(diff) and byte_size(diff) > @max_diff,
    do: {:error, "the test diff is over #{div(@max_diff, 1024)} KB"}

  def check_diff(diff) when is_binary(diff) do
    lines = String.split(diff, "\n")

    with :ok <- plain_changes(lines),
         :ok <- only_test_files(lines),
         {:ok, test, path} <- one_new_test(lines) do
      {:ok, %{test: test, package: Path.dirname(path), diff: diff}}
    end
  end

  @doc """
  The verify command: a fixed script; the diff, test, package and boundary are
  its arguments. The diff gets exactly one final newline, which git apply needs.
  """
  @spec verify_argv(repro(), String.t()) :: [String.t()]
  def verify_argv(%{diff: diff, test: test, package: package}, boundary) do
    diff = String.trim_trailing(diff, "\n") <> "\n"
    ["/bin/sh", "-c", @script, "verify", diff, test, package, boundary]
  end

  @doc "A fresh run boundary for one verification."
  @spec boundary() :: String.t()
  def boundary, do: "ATAVACHRON-RUN-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @doc """
  Reads the verify command's exit code and output. A diff that doesn't apply to
  the clean copy is a verdict ("not reproduced"); Go missing from the sandbox,
  or any other failure of the script, is an infra error.
  """
  @spec result(integer(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def result(0, output, test, boundary), do: {:ok, verdict(output, test, boundary)}

  def result(@apply_failed, output, _test, _boundary) do
    {:ok,
     %{
       "verdict" => "not_reproduced",
       "reason" => "the test diff didn't apply to a clean copy",
       "runs" => [],
       "failure" => cut(output)
     }}
  end

  def result(@no_go, _output, _test, _boundary), do: {:error, "go isn't on PATH in the sandbox"}
  def result(code, _output, _test, _boundary), do: {:error, "verify exited #{code}"}

  @doc """
  Reads the output of a verify run that applied cleanly. "reproduced" only if
  all #{@runs} runs failed the test through a t.Error/t.Fatal report; otherwise
  "not_reproduced" with a reason. Also returns each run's kind and the most
  telling output, cut short.
  """
  @spec verdict(String.t(), String.t(), String.t()) :: map()
  def verdict(output, test, boundary) do
    marker = Regex.compile!("^" <> Regex.escape(boundary) <> " run [0-9]+$", "m")
    results = output |> String.split(marker) |> tl() |> Enum.map(&run_result(&1, test))
    kinds = Enum.map(results, &elem(&1, 0))
    record = %{"runs" => Enum.map(kinds, &Atom.to_string/1), "failure" => failure_text(results)}

    if length(kinds) == @runs and Enum.all?(kinds, &(&1 == :assertion_failure)),
      do: Map.put(record, "verdict", "reproduced"),
      else: Map.merge(record, %{"verdict" => "not_reproduced", "reason" => reason(kinds)})
  end

  defp plain_changes(lines) do
    if Enum.any?(lines, &special?/1),
      do: {:error, "renames, deletions, mode changes, symlinks and binary files aren't allowed"},
      else: :ok
  end

  # Anything but a plain text file with mode 100644 (a symlink is mode 120000).
  defp special?(line) do
    Enum.any?(@forbidden, &String.starts_with?(line, &1)) or
      (Regex.match?(@mode_line, line) and not String.ends_with?(line, " 100644"))
  end

  defp only_test_files(lines) do
    paths = for line <- lines, path <- paths_in(line), path != "/dev/null", uniq: true, do: path

    case Enum.reject(paths, &Regex.match?(@test_path, &1)) do
      [] when paths != [] ->
        :ok

      [] ->
        {:error, "the diff changes no files"}

      other ->
        {:error, "only _test.go files may change, not " <> Enum.join(Enum.take(other, 3), ", ")}
    end
  end

  defp paths_in("diff --git a/" <> rest) do
    case String.split(rest, " b/", parts: 2) do
      [a, b] -> [a, b]
      _unparsable -> ["(unparsable diff header)"]
    end
  end

  # git quotes unusual names ("a/..."); those can't be checked, so refuse them.
  defp paths_in("diff --git " <> _quoted), do: ["(unparsable diff header)"]
  defp paths_in("--- a/" <> path), do: [path]
  defp paths_in("+++ b/" <> path), do: [path]
  defp paths_in("--- " <> path), do: [path]
  defp paths_in("+++ " <> path), do: [path]
  defp paths_in(_line), do: []

  defp one_new_test(lines) do
    {_file, found} =
      Enum.reduce(lines, {nil, []}, fn
        "+++ b/" <> path, {_file, found} ->
          {path, found}

        line, {file, found} ->
          case Regex.run(@test_func, line) do
            [_, name] -> {file, [{name, file} | found]}
            nil -> {file, found}
          end
      end)

    case Enum.reverse(found) do
      [{name, file}] when is_binary(file) ->
        {:ok, name, file}

      [] ->
        {:error, "the diff adds no test function"}

      several ->
        {:error, "the diff adds #{length(several)} test functions; exactly one is allowed"}
    end
  end

  defp run_result(chunk, test) do
    lines = String.split(chunk, "\n", trim: true)
    events = for "{" <> _ = line <- lines, {:ok, %{} = event} <- [Jason.decode(line)], do: event
    own = Enum.filter(events, &(&1["Test"] == test))

    final =
      own |> Enum.map(& &1["Action"]) |> Enum.filter(&(&1 in ~w(pass fail skip))) |> List.last()

    said = test_output(events, test)
    text = all_output(lines, events)

    kind =
      cond do
        build_failed?(lines, events) -> :build_failed
        own == [] -> :not_run
        final == "pass" -> :passed
        final == "skip" -> :skipped
        text =~ ~r/^panic: test timed out/m -> :timed_out
        text =~ ~r/^panic: /m -> :panicked
        final == "fail" and Regex.match?(@reported, said) -> :assertion_failure
        true -> :incomplete
      end

    {kind, if(said == "", do: text, else: said)}
  end

  # What the test and its subtests printed.
  defp test_output(events, test) do
    for %{"Action" => "output", "Test" => name, "Output" => text} <- events,
        is_binary(name) and is_binary(text),
        name == test or String.starts_with?(name, test <> "/"),
        into: "",
        do: text
  end

  # Everything the run printed: all output and build output, plus plain lines
  # (older Go versions print compiler errors outside the JSON).
  defp all_output(lines, events) do
    said = for %{"Output" => text} <- events, is_binary(text), into: "", do: text
    plain = for line <- lines, not String.starts_with?(line, "{"), into: "", do: line <> "\n"
    said <> plain
  end

  defp build_failed?(lines, events) do
    Enum.any?(events, &(&1["Action"] == "build-fail")) or
      Enum.any?(
        lines,
        &(String.contains?(&1, "[build failed]") or String.contains?(&1, "[setup failed]"))
      )
  end

  defp reason(kinds) do
    failed = Enum.count(kinds, &(&1 == :assertion_failure))

    cond do
      length(kinds) != @runs ->
        "the test didn't run #{@runs} times"

      :build_failed in kinds ->
        "the test doesn't build on the original code"

      :not_run in kinds ->
        "the test didn't run (check its name and package)"

      :skipped in kinds ->
        "the test skips itself"

      :timed_out in kinds ->
        "the test hangs (it timed out after 2 minutes)"

      :panicked in kinds ->
        "the test panics instead of failing on an assertion"

      failed > 0 ->
        "the test failed on an assertion in only #{failed} of #{@runs} runs, so it's flaky"

      Enum.all?(kinds, &(&1 == :passed)) ->
        "the test passes on the original code, so it doesn't show the bug"

      true ->
        "the test didn't fail on an assertion in every run"
    end
  end

  # The most telling output: a build error, hang or panic if any run had one,
  # else the assertion failure, else the first run.
  defp failure_text(results) do
    shown =
      Enum.find(results, &(elem(&1, 0) in [:build_failed, :timed_out, :panicked])) ||
        Enum.find(results, &(elem(&1, 0) == :assertion_failure)) || List.first(results)

    if shown, do: cut(elem(shown, 1))
  end

  defp cut(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.match?(&1, ~r/\A(=== (RUN|PAUSE|CONT)|--- (FAIL|PASS|SKIP))/))
    |> Enum.take(20)
    |> Enum.join("\n")
    |> String.slice(0, 2000)
  end
end
