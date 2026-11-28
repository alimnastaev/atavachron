defmodule Atavachron.Patch do
  @moduledoc """
  Rebuilds the files a reviewed diff produces, strictly, so a draft PR holds
  exactly the code a worker tested (step 7).

  Input: `git diff` text (the approved test, the replayed fix) and a function
  that returns a file's original content at the run's upstream commit. For
  every file:

    * the original's git blob hash must match the diff's `index <old>..` hash;
    * every hunk applies at its stated line, and every unchanged or removed
      line must equal the original's line exactly (no fuzz, no offsets);
    * the result's blob hash must match the diff's `..<new>` hash.

  Anything else is refused: renames, copies, deletions, mode changes, binary
  patches, quoted or unsafe paths, a file changed by two diffs, or a diff that
  doesn't parse. Pure code: no network, no files.
  """

  @max_files 20
  @max_bytes 1_000_000
  @mode "100644"
  @hunk ~r/\A@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/
  @index ~r/\Aindex ([0-9a-f]{7,40})\.\.([0-9a-f]{7,40})(?: (\d{6}))?\z/
  @refused ~w(rename copy similarity dissimilarity deleted old new Binary GIT)

  @type file :: %{path: String.t(), content: binary(), sha: String.t()}

  @doc """
  The files `diffs` produce, each checked against the hashes in its diff.
  `original.(path)` returns `{:ok, content}` at the upstream commit; it is
  never called for new files.
  """
  @spec build([String.t()], (String.t() -> {:ok, binary()} | {:error, term()})) ::
          {:ok, [file()]} | {:error, term()}
  def build(diffs, original) when is_list(diffs) and is_function(original, 1) do
    with {:ok, patches} <- parse_all(diffs) do
      patches
      |> Enum.reduce_while({:ok, []}, fn patch, {:ok, built} ->
        case build_file(patch, original) do
          {:ok, file} -> {:cont, {:ok, [file | built]}}
          {:error, reason} -> {:halt, {:error, {patch.path, reason}}}
        end
      end)
      |> case do
        {:ok, built} -> {:ok, Enum.reverse(built)}
        error -> error
      end
    end
  end

  @doc "Git's blob hash of `content` (what `git hash-object` prints)."
  @spec blob_sha(binary()) :: String.t()
  def blob_sha(content) when is_binary(content) do
    :crypto.hash(:sha, ["blob ", Integer.to_string(byte_size(content)), 0, content])
    |> Base.encode16(case: :lower)
  end

  defp build_file(patch, original) do
    with {:ok, base} <- original_of(patch, original),
         :ok <- matches(base, patch.old_blob, patch.new_file?, :base_mismatch),
         {:ok, content} <- apply_hunks(base, patch.hunks),
         :ok <- matches(content, patch.new_blob, false, :result_mismatch) do
      {:ok, %{path: patch.path, content: content, sha: blob_sha(content)}}
    end
  end

  defp original_of(%{new_file?: true}, _original), do: {:ok, ""}

  defp original_of(%{path: path}, original) do
    case original.(path) do
      {:ok, content} when is_binary(content) and byte_size(content) <= @max_bytes ->
        {:ok, content}

      {:ok, content} when is_binary(content) ->
        {:error, :too_large}

      {:error, reason} ->
        {:error, {:original, reason}}

      _other ->
        {:error, {:original, :unexpected}}
    end
  end

  # A new file's old hash is all zeros; every other hash is a prefix of git's.
  defp matches(_content, abbrev, true, _reason) do
    if String.trim(abbrev, "0") == "", do: :ok, else: {:error, :base_mismatch}
  end

  defp matches(content, abbrev, false, reason) do
    if String.starts_with?(blob_sha(content), abbrev), do: :ok, else: {:error, reason}
  end

  ## Parsing

  @doc false
  @spec parse(String.t()) :: {:ok, [map()]} | {:error, term()}
  def parse(diff) when is_binary(diff) do
    diff
    |> String.split("\n")
    |> files([])
  end

  defp parse_all(diffs) do
    with {:ok, patches} <- collect(diffs, []),
         :ok <- distinct(patches) do
      cond do
        patches == [] -> {:error, :empty_diff}
        length(patches) > @max_files -> {:error, :too_many_files}
        true -> {:ok, patches}
      end
    end
  end

  defp collect([], acc), do: {:ok, acc}

  defp collect([diff | rest], acc) do
    case parse(diff) do
      {:ok, patches} -> collect(rest, acc ++ patches)
      error -> error
    end
  end

  defp distinct(patches) do
    paths = Enum.map(patches, & &1.path)
    if paths == Enum.uniq(paths), do: :ok, else: {:error, :file_in_two_diffs}
  end

  defp files([], acc), do: {:ok, Enum.reverse(acc)}
  defp files(["" | rest], acc), do: files(rest, acc)

  defp files(["diff --git " <> names | rest], acc) do
    with {:ok, path} <- git_path(names),
         {:ok, header, rest} <- header(rest, %{path: path, new_file?: false}),
         {:ok, hunks, rest} <- hunks(rest, []) do
      if hunks == [] and not header.new_file?,
        do: {:error, {path, :no_hunks}},
        else: files(rest, [Map.put(header, :hunks, hunks) | acc])
    end
  end

  defp files([_other | _rest], _acc), do: {:error, :not_a_git_diff}

  # "a/<path> b/<path>", the same path twice: no renames, no quoted names.
  defp git_path(names) when byte_size(names) < 7, do: {:error, :unsupported_header}

  defp git_path(names) do
    half = div(byte_size(names) - 1, 2)

    with "a/" <> a <- binary_part(names, 0, half),
         " b/" <> b <- binary_part(names, half, byte_size(names) - half),
         true <- a == b,
         :ok <- safe_path(a) do
      {:ok, a}
    else
      {:error, _} = error -> error
      _other -> {:error, :unsupported_header}
    end
  end

  defp safe_path(path) do
    segments = String.split(path, "/")

    cond do
      String.starts_with?(path, "\"") -> {:error, :quoted_path}
      String.length(path) > 255 -> {:error, :unsafe_path}
      Enum.any?(segments, &(&1 in ["", ".", ".."])) -> {:error, :unsafe_path}
      Enum.any?(segments, &(String.downcase(&1) == ".git")) -> {:error, :unsafe_path}
      String.match?(path, ~r/[\x00-\x1F\x7F\\]/) -> {:error, :unsafe_path}
      true -> :ok
    end
  end

  defp header(["new file mode " <> mode | rest], h) do
    if mode == @mode,
      do: header(rest, %{h | new_file?: true}),
      else: {:error, {h.path, :unsupported_mode}}
  end

  defp header(["index " <> _ = line | rest], h) do
    case Regex.run(@index, line, capture: :all_but_first) do
      [old, new, mode] when mode == @mode ->
        header(rest, Map.merge(h, %{old_blob: old, new_blob: new}))

      [old, new] when h.new_file? ->
        header(rest, Map.merge(h, %{old_blob: old, new_blob: new}))

      _other ->
        {:error, {h.path, :unsupported_mode}}
    end
  end

  defp header(["--- " <> old, "+++ " <> new | rest], h) do
    expected_old = if h.new_file?, do: "/dev/null", else: "a/" <> h.path

    if Map.has_key?(h, :old_blob) and old == expected_old and new == "b/" <> h.path,
      do: {:ok, h, rest},
      else: {:error, {h.path, :unsupported_header}}
  end

  # A new empty file has no ---/+++ lines and no hunks.
  defp header([] = rest, %{new_file?: true, old_blob: _} = h), do: {:ok, h, rest}
  defp header(["" | _] = rest, %{new_file?: true, old_blob: _} = h), do: {:ok, h, rest}

  defp header(["diff --git " <> _ | _] = rest, %{new_file?: true, old_blob: _} = h),
    do: {:ok, h, rest}

  defp header([line | _rest], h) do
    word = line |> String.split(" ", parts: 2) |> hd()

    if word in @refused,
      do: {:error, {h.path, :unsupported_change}},
      else: {:error, {h.path, :unsupported_header}}
  end

  defp header([], h), do: {:error, {h.path, :unsupported_header}}

  defp hunks(["@@" <> _ = line | rest], acc) do
    case Regex.run(@hunk, line, capture: :all_but_first) do
      [old_start, old_count | new] ->
        [new_start | new_count] = new

        hunk = %{
          old_start: String.to_integer(old_start),
          old_count: count(old_count),
          new_start: String.to_integer(new_start),
          new_count: count(List.first(new_count, "")),
          lines: [],
          old_eol?: true,
          new_eol?: true
        }

        with {:ok, hunk, rest} <- hunk_lines(rest, hunk, hunk.old_count, hunk.new_count) do
          hunks(rest, [hunk | acc])
        end

      _other ->
        {:error, :bad_hunk_header}
    end
  end

  defp hunks(rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp count(""), do: 1
  defp count(n), do: String.to_integer(n)

  # Lines are read by the counts in the hunk header, as git writes them. An
  # empty line counts as an empty unchanged line (a stripped trailing space).
  defp hunk_lines(rest, hunk, 0, 0), do: {:ok, %{hunk | lines: Enum.reverse(hunk.lines)}, rest}

  # The text ran out with only unchanged lines missing. A stored diff can lose
  # only trailing whitespace, so they are taken as empty lines; the hashes
  # still decide whether the result is right.
  defp hunk_lines(end_of_text, hunk, n, n) when end_of_text in [[], [""]] and n > 0,
    do: hunk_lines([], Enum.reduce(1..n, hunk, fn _, h -> push(h, :same, "") end), 0, 0)

  defp hunk_lines([line | rest], hunk, old, new) do
    case classify(line, old, new) do
      {kind, text, old, new} ->
        {hunk, rest} = no_newline_marker(rest, push(hunk, kind, text))
        hunk_lines(rest, hunk, old, new)

      :error ->
        {:error, :hunk_does_not_match_its_counts}
    end
  end

  defp hunk_lines([], _hunk, _old, _new), do: {:error, :truncated_hunk}

  defp classify(" " <> text, old, new) when old > 0 and new > 0,
    do: {:same, text, old - 1, new - 1}

  defp classify("", old, new) when old > 0 and new > 0, do: {:same, "", old - 1, new - 1}
  defp classify("-" <> text, old, new) when old > 0, do: {:del, text, old - 1, new}
  defp classify("+" <> text, old, new) when new > 0, do: {:add, text, old, new - 1}
  defp classify(_line, _old, _new), do: :error

  defp push(hunk, kind, text), do: %{hunk | lines: [{kind, text} | hunk.lines]}

  # "\ No newline at end of file" applies to the line just read.
  defp no_newline_marker(
         ["\\ No newline at end of file" | rest],
         %{lines: [{kind, _} | _]} = hunk
       ) do
    hunk =
      case kind do
        :del -> %{hunk | old_eol?: false}
        :add -> %{hunk | new_eol?: false}
        :same -> %{hunk | old_eol?: false, new_eol?: false}
      end

    {hunk, rest}
  end

  defp no_newline_marker(rest, hunk), do: {hunk, rest}

  ## Applying

  @doc false
  @spec apply_hunks(binary(), [map()]) :: {:ok, binary()} | {:error, term()}
  def apply_hunks(original, hunks) do
    {lines, eol?} = split_lines(original)
    tuple = List.to_tuple(lines)

    with {:ok, out, pos} <- each_hunk(hunks, tuple, 0, []) do
      rest = for i <- pos..(tuple_size(tuple) - 1)//1, do: elem(tuple, i)
      new_lines = Enum.reverse(out, rest)
      {:ok, join_lines(new_lines, new_eol?(hunks, eol?))}
    end
  end

  defp each_hunk([], _tuple, pos, out), do: {:ok, out, pos}

  defp each_hunk([hunk | rest], tuple, pos, out) do
    start = if hunk.old_count == 0, do: hunk.old_start, else: hunk.old_start - 1

    cond do
      start < pos or start > tuple_size(tuple) ->
        {:error, :hunk_out_of_order}

      true ->
        copied = for i <- pos..(start - 1)//1, reduce: out, do: (acc -> [elem(tuple, i) | acc])

        with {:ok, out, pos} <- each_line(hunk.lines, tuple, start, copied) do
          each_hunk(rest, tuple, pos, out)
        end
    end
  end

  defp each_line([], _tuple, pos, out), do: {:ok, out, pos}

  defp each_line([{:add, text} | rest], tuple, pos, out),
    do: each_line(rest, tuple, pos, [text | out])

  defp each_line([{kind, text} | rest], tuple, pos, out) do
    if pos < tuple_size(tuple) and elem(tuple, pos) == text do
      out = if kind == :same, do: [text | out], else: out
      each_line(rest, tuple, pos + 1, out)
    else
      {:error, :context_mismatch}
    end
  end

  # The last hunk's markers decide the end of the file; untouched, it stays.
  defp new_eol?(hunks, original_eol?) do
    cond do
      Enum.any?(hunks, &(not &1.new_eol?)) -> false
      Enum.any?(hunks, &(not &1.old_eol?)) -> true
      true -> original_eol?
    end
  end

  defp split_lines(""), do: {[], true}

  defp split_lines(text) do
    if String.ends_with?(text, "\n"),
      do: {text |> binary_part(0, byte_size(text) - 1) |> String.split("\n"), true},
      else: {String.split(text, "\n"), false}
  end

  defp join_lines([], _eol?), do: ""
  defp join_lines(lines, true), do: Enum.join(lines, "\n") <> "\n"
  defp join_lines(lines, false), do: Enum.join(lines, "\n")
end
