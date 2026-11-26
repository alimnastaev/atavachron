defmodule Atavachron.Issues do
  @moduledoc """
  Intake for flyctl issues, the only way issue text enters the harness. Code
  decides what gets in (design doc, "Untrusted input"):

    * the only input is an issue number, or the URL of a flyctl issue
      (github.com/superfly/flyctl/issues/ followed by the number), nothing else;
    * the harness fetches the issue itself from GitHub's API; text is never pasted;
    * it must be an open issue, not a pull request, with a title and a body
      under the size cap;
    * text a person reading github.com wouldn't see (HTML comments, link
      reference definitions, invisible or direction-changing Unicode) is
      removed before any model sees it, and listed for the person reviewing.

  Only the title and body are used for now. Comments come later, and then only
  those by flyctl maintainers.
  """
  @derive {Inspect, only: [:number, :url, :sha256, :hidden]}
  defstruct [:number, :title, :body, :url, :updated_at, :sha256, hidden: []]

  @type t :: %__MODULE__{}

  @api "https://api.github.com/repos/superfly/flyctl/issues/"
  @html "https://github.com/superfly/flyctl/issues/"
  @max_chars 20_000

  @doc "Turns what a person typed into an issue number, or refuses it."
  @spec parse_ref(term()) :: {:ok, pos_integer()} | {:error, :not_a_flyctl_issue}
  def parse_ref(number) when is_integer(number) and number > 0, do: {:ok, number}

  def parse_ref(input) when is_binary(input) do
    text = String.trim(input)

    digits =
      cond do
        String.starts_with?(text, @html) ->
          text |> String.replace_prefix(@html, "") |> String.replace_suffix("/", "")

        String.starts_with?(text, "#") ->
          String.replace_prefix(text, "#", "")

        true ->
          text
      end

    with true <- Regex.match?(~r/\A[0-9]{1,6}\z/, digits),
         number when number > 0 <- String.to_integer(digits) do
      {:ok, number}
    else
      _not_a_number -> {:error, :not_a_flyctl_issue}
    end
  end

  def parse_ref(_other), do: {:error, :not_a_flyctl_issue}

  @doc "Fetches one flyctl issue from GitHub's API and checks it (see the moduledoc)."
  @spec fetch(pos_integer()) :: {:ok, t()} | {:error, term()}
  def fetch(number) when is_integer(number) and number > 0 do
    options =
      Keyword.merge(
        [
          headers: [{"accept", "application/vnd.github+json"}, {"user-agent", "atavachron"}],
          receive_timeout: 15_000,
          retry: false
        ],
        Application.get_env(:atavachron, :github_req_options, [])
      )

    case Req.get(@api <> Integer.to_string(number), options) do
      {:ok, %{status: 200, body: %{} = body}} -> from_api(number, body)
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  @doc """
  Fetches and checks an issue, then prints it for a person to read before
  anything runs: exactly the text Claude will see, and what was removed.
  Returns the issue to pass on, so what runs is what was read, even if the
  issue is edited on GitHub afterwards.
  """
  @spec preview(term()) :: {:ok, t()} | {:error, term()}
  def preview(ref) do
    with {:ok, number} <- parse_ref(ref),
         {:ok, issue} <- fetch(number) do
      IO.puts(render(issue))
      {:ok, issue}
    end
  end

  @doc """
  Removes what a person reading the issue on github.com wouldn't see, and lists
  what was removed: HTML comments (an unclosed one hides the rest), link
  reference definitions, and invisible or direction-changing Unicode.
  """
  @spec strip_hidden(String.t()) :: {String.t(), [String.t()]}
  def strip_hidden(text) do
    {text, comments} = take(text, ~r/<!--.*?(?:-->|\z)/s, "HTML comment")
    {text, refs} = take(text, ~r/^[ \t]{0,3}\[[^\]\n]+\]:[^\n]*$/m, "link reference definition")
    chars = invisible() |> Regex.scan(text) |> List.flatten()
    text = Regex.replace(invisible(), text, "")

    found =
      if chars == [],
        do: [],
        else: ["invisible Unicode: #{length(chars)} characters (#{codes(chars)})"]

    {text, comments ++ refs ++ found}
  end

  defp from_api(number, body) do
    title = body["title"]
    text = body["body"]

    cond do
      Map.has_key?(body, "pull_request") ->
        {:error, :pull_request}

      body["number"] != number or body["html_url"] != @html <> Integer.to_string(number) ->
        {:error, :not_this_flyctl_issue}

      body["state"] != "open" ->
        {:error, :not_open}

      not (is_binary(title) and is_binary(text)) ->
        {:error, :no_text}

      String.length(title) + String.length(text) > @max_chars ->
        {:error, :too_long}

      true ->
        {clean_title, title_found} = strip_hidden(title)
        {clean_body, body_found} = strip_hidden(text)

        if String.trim(clean_title) == "" or String.trim(clean_body) == "" do
          {:error, :no_text}
        else
          {:ok,
           %__MODULE__{
             number: number,
             title: String.trim(clean_title),
             body: String.trim(clean_body),
             url: body["html_url"],
             updated_at: body["updated_at"],
             sha256: digest(title, text),
             hidden: title_found ++ body_found
           }}
        end
    end
  end

  defp take(text, regex, kind) do
    found =
      regex
      |> Regex.scan(text)
      |> Enum.map(fn [match | _] ->
        "#{kind}: " <>
          (match |> String.slice(0, 200) |> String.replace(~r/\s+/, " ") |> printable())
      end)

    {Regex.replace(regex, text, ""), found}
  end

  # Zero-width and invisible characters, direction controls, and tag characters.
  defp invisible,
    do:
      ~r/[\x{00AD}\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}-\x{2064}\x{2066}-\x{2069}\x{FEFF}\x{E0000}-\x{E007F}]/u

  defp codes(chars) do
    chars
    |> Enum.uniq()
    |> Enum.take(8)
    |> Enum.map_join(", ", fn <<cp::utf8>> ->
      "U+" <> String.pad_leading(Integer.to_string(cp, 16), 4, "0")
    end)
  end

  defp digest(title, text),
    do: :crypto.hash(:sha256, title <> "\n" <> text) |> Base.encode16(case: :lower)

  defp render(issue) do
    hidden =
      case issue.hidden do
        [] -> "  none"
        found -> Enum.map_join(found, "\n", &("  - " <> &1))
      end

    """
    ===== flyctl issue ##{issue.number}: fetched from GitHub, untrusted text =====
    url:      #{issue.url}
    updated:  #{issue.updated_at}
    sha256:   #{issue.sha256}
    removed before any model sees it:
    #{hidden}
    ----- title -----
    #{printable(issue.title)}
    ----- body, exactly as Claude will see it -----
    #{printable(issue.body)}
    ===== end of issue ##{issue.number} =====
    """
  end

  # Terminal control codes in untrusted text could rewrite what the terminal
  # shows, so they're replaced before printing.
  defp printable(text),
    do: String.replace(text, ~r/[\x00-\x08\x0B-\x1F\x7F]|[\x{80}-\x{9F}]/u, "?")
end
