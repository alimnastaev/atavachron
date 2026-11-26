defmodule Atavachron.Claude do
  @moduledoc """
  Claude Code as an attempt's fixer: its command line, its environment and its
  result. It runs sealed on the worker. The worker never holds an Anthropic
  key: the Sprites gateway injects it, so ANTHROPIC_API_KEY is a placeholder.
  """

  @claude "/home/sprite/.local/bin/claude"
  @summary_chars 4_000

  @doc "argv for one unattended run. Options: `:model` (\"sonnet\"), `:budget_usd` (0.75)."
  def argv(prompt, opts \\ []) do
    [
      @claude,
      "-p",
      prompt,
      # Unattended edits and commands. Acceptable only because it runs sealed on
      # a disposable worker that is restored before every attempt.
      "--permission-mode",
      "bypassPermissions",
      # No web tools: WebSearch is carried out by the API, beyond the worker
      # firewall, and WebFetch could only time out against it.
      "--disallowedTools",
      "WebFetch,WebSearch",
      "--max-budget-usd",
      to_string(Keyword.get(opts, :budget_usd, 0.75)),
      "--model",
      Keyword.get(opts, :model, "sonnet"),
      "--output-format",
      "stream-json",
      "--verbose"
    ]
  end

  def env do
    [
      {"ANTHROPIC_BASE_URL", Application.fetch_env!(:atavachron, :anthropic_gateway_url)},
      {"ANTHROPIC_API_KEY", "gateway-injects-the-real-key"},
      # No auto-updates, telemetry or error reports in the middle of an attempt.
      {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"}
    ]
  end

  @doc "Claude's final result event from stream-json output, or nil if it never finished."
  def result(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      case Jason.decode(line) do
        {:ok, %{"type" => "result"} = result} -> result
        _other -> nil
      end
    end)
  end

  def summary(result) do
    result |> Map.get("result", "") |> to_string() |> String.slice(0, @summary_chars)
  end

  def meta(result) do
    %{
      "cost_usd" => result["total_cost_usd"],
      "turns" => result["num_turns"],
      "outcome" => result["subtype"],
      "duration_ms" => result["duration_ms"]
    }
  end
end
