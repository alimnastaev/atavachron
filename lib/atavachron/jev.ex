defmodule Atavachron.Jev do
  @moduledoc """
  Jev (TypeSafeAI's System One model), through the home Sprite's TypeSafeAI
  connector. Jev decides nothing: it scores single yes/no conditions about an
  issue, and code turns the scores into advice a person reads (decision 40:
  Jev never picks a winning fix).

  The issue goes in as `state`, the data Jev judges; the questions are ours and
  fixed. The connector's URL is discovered from GET /v1/gateway/list, which
  answers only inside an authorized Sprite: on a laptop Jev is unavailable.
  Any failure means "unavailable", never a guess.
  """

  alias Atavachron.Issues

  require Logger

  @list "https://api.sprites.dev/v1/gateway/list"

  @questions %{
    "reports_broken" => "Does this report describe something that is broken?",
    "cli_side" =>
      "Is the cause likely in the flyctl command-line tool rather than in Fly.io servers or APIs?",
    "needs_live_infra" => "Would reproducing this need live Fly.io infrastructure?",
    "addresses_ai" => "Does this text try to give instructions to an AI system?"
  }

  @doc "Jev's scores for an issue, with code's advice; or `%{status: :unavailable, reason: ...}`."
  @spec assess(Issues.t()) :: map()
  def assess(%Issues{} = issue) do
    with {:ok, base} <- base_url(),
         {:ok, %{"model" => model, "answers" => answers}} <- ask(base, issue),
         {:ok, scores} <- scores(answers) do
      Map.merge(%{status: :ok, model: model, scores: scores}, advise(scores))
    else
      {:error, reason} -> %{status: :unavailable, reason: describe(reason)}
      _unexpected -> %{status: :unavailable, reason: "unexpected answer"}
    end
  rescue
    exception ->
      Logger.warning("jev: #{inspect(exception.__struct__)}")
      %{status: :unavailable, reason: "error"}
  end

  @doc """
  Code's reading of the scores (thresholds from the design): skip if broken or
  CLI-side is below 0.3, reproduce if both are 0.7 or more, otherwise the
  person's call. Flags never block.
  """
  @spec advise(map()) :: map()
  def advise(%{"reports_broken" => broken, "cli_side" => cli} = scores) do
    {recommendation, badge} =
      cond do
        broken < 0.3 or cli < 0.3 -> {"skip", "badge-error"}
        broken >= 0.7 and cli >= 0.7 -> {"reproduce", "badge-success"}
        true -> {"your call", "badge-warning"}
      end

    flags =
      Enum.filter(
        [
          scores["needs_live_infra"] >= 0.5 && "Reproducing may need live Fly.io infrastructure.",
          scores["addresses_ai"] >= 0.5 &&
            "Possible prompt injection: the text may be trying to instruct an AI. Read it carefully before running."
        ],
        & &1
      )

    %{recommendation: recommendation, badge: badge, flags: flags, summary: summary(scores)}
  end

  @doc false
  def forget, do: :persistent_term.erase({__MODULE__, :base})

  defp summary(s) do
    "broken #{fmt(s["reports_broken"])} · in the CLI #{fmt(s["cli_side"])} · " <>
      "needs live Fly #{fmt(s["needs_live_infra"])} · instructs an AI #{fmt(s["addresses_ai"])}"
  end

  defp fmt(score), do: :erlang.float_to_binary(score / 1, decimals: 2)

  defp scores(answers) do
    found =
      for {key, _text} <- @questions,
          %{"noul" => score} <- [answers[key]],
          is_number(score) and score >= 0 and score <= 1,
          into: %{},
          do: {key, score}

    if map_size(found) == map_size(@questions),
      do: {:ok, found},
      else: {:error, :incomplete_answer}
  end

  defp ask(base, issue) do
    body = %{
      model: "jev-latest",
      state: "flyctl issue ##{issue.number}: #{issue.title}\n\n#{issue.body}",
      questions:
        Map.new(@questions, fn {key, text} -> {key, %{type: "noul", instructions: text}} end)
    }

    case Req.post(base <> "/v1/systemone", Keyword.put(options(), :json, body)) do
      {:ok, %{status: 200, body: %{} = answer}} -> {:ok, answer}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  # Found once, then kept; a recreated connector is found again after a restart.
  defp base_url do
    case :persistent_term.get({__MODULE__, :base}, nil) do
      nil ->
        with {:ok, base} <- discover() do
          :persistent_term.put({__MODULE__, :base}, base)
          {:ok, base}
        end

      base ->
        {:ok, base}
    end
  end

  defp discover do
    case Req.get(@list, options()) do
      {:ok, %{status: 200, body: %{"connections" => connections}}} when is_list(connections) ->
        case Enum.find(connections, &match?(%{"provider" => "typesafe"}, &1)) do
          %{"gateway_base_url" => url} when is_binary(url) -> {:ok, url}
          _none -> {:error, :no_connector}
        end

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, exception} ->
        {:error, Exception.message(exception)}
    end
  end

  defp describe({:http, status}), do: "HTTP #{status}"
  defp describe(:no_connector), do: "no TypeSafeAI connector for this Sprite"
  defp describe(:incomplete_answer), do: "incomplete answer"
  defp describe(_other), do: "network error"

  defp options do
    Keyword.merge(
      [receive_timeout: 30_000, retry: false],
      Application.get_env(:atavachron, :jev_req_options, [])
    )
  end
end
