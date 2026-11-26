defmodule Atavachron.LogRedact do
  @moduledoc """
  A primary logger filter that replaces secrets with [REDACTED] in every log
  event, crash reports included. The Sprites SDK keeps the token in plain
  structs (its client and request headers), so any crash report that prints
  one would otherwise print the token.

  If redaction itself fails, the event is dropped rather than passed through:
  the logger silently removes a filter that crashes, which would turn
  redaction off for good.
  """

  @mask "[REDACTED]"

  @doc "Installs the filter for these secrets. Blank ones are ignored; none removes it."
  def install(secrets) do
    _ = :logger.remove_primary_filter(__MODULE__)

    case Enum.reject(secrets, &(is_nil(&1) or &1 == "")) do
      [] -> :ok
      secrets -> :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, secrets})
    end
  end

  @doc false
  def filter(%{msg: msg} = event, secrets) do
    text = render(msg)

    if Enum.any?(secrets, &String.contains?(text, &1)) do
      %{event | msg: {:string, Enum.reduce(secrets, text, &String.replace(&2, &1, @mask))}}
    else
      event
    end
  rescue
    _ -> %{event | msg: {:string, "[log event dropped: redaction failed]"}}
  end

  defp render({:string, chardata}), do: IO.chardata_to_string(chardata)

  defp render({:report, report}),
    do: inspect(report, limit: :infinity, printable_limit: :infinity)

  defp render({format, args}), do: format |> :io_lib.format(args) |> IO.chardata_to_string()
end
