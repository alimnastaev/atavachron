defmodule Atavachron.Repro do
  @moduledoc """
  The reproduction gate's checks, and the checks on fixes made against an
  approved test. Code runs them; Claude never grades its own work.

    * `check_diff/1` accepts R's diff only if it changes nothing but plain
      `_test.go` files, adds exactly one `func TestXxx(t *testing.T)`, and
      doesn't read flyctl's source (no `go/parser` or `go/ast`): the test must
      call flyctl code.
    * `verify_argv/2` (V) applies that test to a freshly cleaned copy and runs
      it three times; `result/4` reads the exit code and `verdict/3` the
      `go test -json` output. Every run must build, run the test and fail it
      through a `t.Error`/`t.Fatal` report.
    * For fixes A, B and C: `apply_argv/1` puts the approved test in first,
      committed on the worker. After the fix, `rerun_argv/2` and `after_fix/4`
      require the test to pass in all three runs, and `suite_argv/1` and
      `suite/2` run the package's tests once and name any that fail.

  The diff, test name, package and boundary reach the shell only as arguments,
  never as part of a script. Runs are separated by a random boundary, so
  ordinary test output can't fake extra runs. A test written to cheat runs as
  the same user and could still find the boundary, so these results are
  evidence for a person, not a replacement for one. Test output is untrusted:
  it's stored cut short and shown escaped.
  """

  @runs 3
  @max_diff 32_768
  # Exit codes of the scripts below; keep them in step.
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
  # Packages for reading Go source as data. A test that imports them checks the
  # code's text, not its behaviour (bug report #3577, run 10).
  @source_reading ["\"go/parser\"", "\"go/ast\"", "\"golang.org/x/tools/go/"]

  # V: apply R's test to a clean copy, then 3 runs of it. Each run gets 2
  # minutes, so a hanging test ends as "not reproduced" inside the attempt's
  # timeout, instead of timing out the attempt (an infra error, retried).
  @verify_script ~S"""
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

  # A, B, C: the approved test goes in first and is committed on the worker
  # (never pushed: the worker is restored afterwards), so the fix's diff is the
  # fix alone. git's hooks, fsmonitor and signing are off.
  @apply_script ~S"""
  # atavachron apply test
  set -eu
  printf '%s' "$1" | git -c core.fsmonitor=false -c core.hooksPath=/dev/null apply --whitespace=nowarn - 2>&1
  git -c core.fsmonitor=false add -A
  git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c commit.gpgsign=false -c user.name=atavachron -c user.email=atavachron@example.invalid commit -q --no-verify -m "atavachron: the approved test" 2>&1
  """

  # After a fix: the approved test, 3 runs, the same way V ran it.
  @rerun_script ~S"""
  # atavachron rerun
  set -eu
  command -v go >/dev/null 2>&1 || exit 91
  i=1
  while [ "$i" -le 3 ]; do
    echo "$3 run $i"
    go test -count=1 -json -timeout 2m -run "^$1\$" "./$2" 2>&1 || true
    i=$((i + 1))
  done
  """

  # After a fix: the package's own tests, once. exec keeps go's exit code.
  @suite_script ~S"""
  # atavachron suite
  command -v go >/dev/null 2>&1 || exit 91
  exec go test -count=1 -json -timeout 5m "./$1" 2>&1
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
         :ok <- calls_code(lines),
         {:ok, test, path} <- one_new_test(lines) do
      {:ok, %{test: test, package: Path.dirname(path), diff: diff}}
    end
  end

  @doc "V's command: a fixed script; the diff, test, package and boundary are arguments."
  @spec verify_argv(repro(), String.t()) :: [String.t()]
  def verify_argv(%{diff: diff, test: test, package: package}, boundary),
    do: ["/bin/sh", "-c", @verify_script, "verify", newline(diff), test, package, boundary]

  @doc "A fresh run boundary for one verification."
  @spec boundary() :: String.t()
  def boundary, do: "ATAVACHRON-RUN-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @doc """
  Reads V's exit code and output. A diff that doesn't apply to the clean copy
  is a verdict ("not reproduced"); Go missing from the sandbox, or any other
  failure of the script, is an infra error.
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
  Reads V's output. "reproduced" only if all #{@runs} runs failed the test
  through a t.Error/t.Fatal report; otherwise "not_reproduced" with a reason.
  Also returns each run's kind and the most telling output, cut short.
  """
  @spec verdict(String.t(), String.t(), String.t()) :: map()
  def verdict(output, test, boundary) do
    results = runs(output, test, boundary)
    kinds = Enum.map(results, &elem(&1, 0))
    record = %{"runs" => Enum.map(kinds, &Atom.to_string/1), "failure" => failure_text(results)}

    if length(kinds) == @runs and Enum.all?(kinds, &(&1 == :assertion_failure)),
      do: Map.put(record, "verdict", "reproduced"),
      else: Map.merge(record, %{"verdict" => "not_reproduced", "reason" => reason(kinds)})
  end

  @doc "Puts the approved test in and commits it on the worker, before a fix."
  @spec apply_argv(repro()) :: [String.t()]
  def apply_argv(%{diff: diff}), do: ["/bin/sh", "-c", @apply_script, "apply", newline(diff)]

  @doc "After a fix: the approved test, 3 runs."
  @spec rerun_argv(repro(), String.t()) :: [String.t()]
  def rerun_argv(%{test: test, package: package}, boundary),
    do: ["/bin/sh", "-c", @rerun_script, "rerun", test, package, boundary]

  @doc """
  After a fix, the approved test must pass in all #{@runs} runs. Returns
  "passes" or "fails", with each run's kind and, when it fails, the failure.
  """
  @spec after_fix(integer(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def after_fix(0, output, test, boundary) do
    results = runs(output, test, boundary)
    kinds = Enum.map(results, &elem(&1, 0))
    passes = length(kinds) == @runs and Enum.all?(kinds, &(&1 == :passed))

    {:ok,
     %{
       "result" => if(passes, do: "passes", else: "fails"),
       "runs" => Enum.map(kinds, &Atom.to_string/1),
       "failure" => if(passes, do: nil, else: failure_text(results))
     }}
  end

  def after_fix(@no_go, _output, _test, _boundary),
    do: {:error, "go isn't on PATH in the sandbox"}

  def after_fix(code, _output, _test, _boundary), do: {:error, "rerun exited #{code}"}

  @doc "After a fix: the package's own tests, once."
  @spec suite_argv(String.t()) :: [String.t()]
  def suite_argv(package), do: ["/bin/sh", "-c", @suite_script, "suite", package]

  @doc """
  Reads the package's test run: go's exit code decides; failing tests are named
  (up to 20), so a judge can tell a failure all fixes share (the sandbox) from
  one a single fix caused.
  """
  @spec suite(integer(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def suite(0, _output), do: {:ok, %{"result" => "passes", "failing" => []}}
  def suite(@no_go, _output), do: {:error, "go isn't on PATH in the sandbox"}

  def suite(_code, output) do
    lines = String.split(output, "\n", trim: true)
    events = events(lines)

    failing =
      for %{"Action" => "fail", "Test" => name} <- events, is_binary(name), uniq: true, do: name

    result = if build_failed?(lines, events), do: "build_failed", else: "fails"
    {:ok, %{"result" => result, "failing" => Enum.take(failing, 20)}}
  end

  @doc "The files a diff touches, by their paths in the repository."
  @spec changed_paths(String.t() | nil) :: [String.t()]
  def changed_paths(diff) when is_binary(diff) do
    for line <- String.split(diff, "\n"),
        path <- paths_in(line),
        path != "/dev/null",
        uniq: true,
        do: path
  end

  def changed_paths(_none), do: []

  @index_line ~r/\Aindex ([0-9a-f]{7,40})\.\.([0-9a-f]{7,40})((?: [0-7]{6})?)\z/

  @doc """
  Whether two diffs make exactly the same change. Git shortens the blob hashes
  on `index` lines to a length that depends on the copy of the repository, so
  two workers can print one change with different lengths (run 15, Nov 29).
  Every other line must be identical, and each pair of `index` lines must have
  the same mode and hashes where one is the start of the other.
  """
  @spec same_change?(String.t() | nil, String.t() | nil) :: boolean()
  def same_change?(a, b) when is_binary(a) and is_binary(b) do
    a_lines = String.split(a, "\n")
    b_lines = String.split(b, "\n")

    length(a_lines) == length(b_lines) and
      Enum.all?(Enum.zip(a_lines, b_lines), fn {x, y} -> x == y or same_index?(x, y) end)
  end

  def same_change?(_a, _b), do: false

  defp same_index?(x, y) do
    with [_, x_old, x_new, x_mode] <- Regex.run(@index_line, x),
         [_, y_old, y_new, y_mode] <- Regex.run(@index_line, y) do
      x_mode == y_mode and same_hash?(x_old, y_old) and same_hash?(x_new, y_new)
    else
      _not_index_lines -> false
    end
  end

  defp same_hash?(x, y), do: String.starts_with?(x, y) or String.starts_with?(y, x)

  # Step 6: a chosen fix's code goes onto the approved test on a clean worker.
  @replay_script ~S"""
  # atavachron replay
  set -eu
  printf '%s' "$1" | git -c core.fsmonitor=false -c core.hooksPath=/dev/null apply --whitespace=nowarn - 2>&1
  """
  @code_path ~r{\A(?:[A-Za-z0-9_][A-Za-z0-9_.-]*/)*[A-Za-z0-9_][A-Za-z0-9_.-]*\.go\z}

  @doc "Applies a chosen fix's code (from `code_only/1`) on top of the approved test."
  @spec replay_argv(String.t()) :: [String.t()]
  def replay_argv(code_diff), do: ["/bin/sh", "-c", @replay_script, "replay", newline(code_diff)]

  @doc """
  The part of a fix that a replay applies and a PR ships: changes to non-test
  `.go` files only. Test files, testdata, go.mod/go.sum and anything else, and
  any rename, deletion, mode change, symlink or binary, are left out; `stripped/1`
  lists them for the person to see.
  """
  @spec code_only(String.t() | nil) :: String.t()
  def code_only(diff), do: diff |> sections() |> Enum.filter(&code_section?/1) |> Enum.join()

  @doc "The files `code_only/1` leaves out of a fix."
  @spec stripped(String.t() | nil) :: [String.t()]
  def stripped(diff) do
    for section <- sections(diff),
        not code_section?(section),
        uniq: true,
        do: section_path(section)
  end

  defp sections(diff) when is_binary(diff) and diff != "" do
    diff
    |> String.split(~r/(?=^diff --git )/m, trim: true)
    |> Enum.filter(&String.starts_with?(&1, "diff --git "))
  end

  defp sections(_none), do: []

  defp section_path(section) do
    case section |> String.split("\n", parts: 2) |> hd() |> paths_in() do
      [_a, b] -> b
      [other] -> other
      [] -> "(unknown)"
    end
  end

  defp code_section?(section) do
    path = section_path(section)

    Regex.match?(@code_path, path) and not String.ends_with?(path, "_test.go") and
      not String.contains?("/" <> path, "/testdata/") and
      not Enum.any?(String.split(section, "\n"), &special?/1)
  end

  defp newline(diff), do: String.trim_trailing(diff, "\n") <> "\n"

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

  defp calls_code(lines) do
    if Enum.any?(lines, &reads_source?/1),
      do: {:error, "the test reads flyctl's source instead of calling its code"},
      else: :ok
  end

  defp reads_source?("+++" <> _header), do: false
  defp reads_source?("+" <> line), do: Enum.any?(@source_reading, &String.contains?(line, &1))
  defp reads_source?(_line), do: false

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

  defp runs(output, test, boundary) do
    marker = Regex.compile!("^" <> Regex.escape(boundary) <> " run [0-9]+$", "m")
    output |> String.split(marker) |> tl() |> Enum.map(&run_result(&1, test))
  end

  defp events(lines),
    do: for("{" <> _ = line <- lines, {:ok, %{} = event} <- [Jason.decode(line)], do: event)

  defp run_result(chunk, test) do
    lines = String.split(chunk, "\n", trim: true)
    events = events(lines)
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
