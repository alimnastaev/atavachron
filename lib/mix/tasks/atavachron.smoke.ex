defmodule Mix.Tasks.Atavachron.Smoke do
  @shortdoc "Runs one smoke attempt on a real worker and prints what happened"
  @moduledoc """
  Starts the app, queues one smoke attempt, prints the controller's events as
  they happen, then the stored result and the worker's checkpoints.

      mix atavachron.smoke            # scripted fixer, no AI
      mix atavachron.smoke --claude   # Claude as the fixer, capped at $0.30

  Needs SPRITES_TOKEN (the atavachron harness token); --claude also needs
  ANTHROPIC_GATEWAY_URL.
  """
  use Mix.Task
  import Ecto.Query

  @requirements ["app.start"]

  @impl true
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [claude: :boolean])
    Logger.configure(level: :info)
    :ok = Phoenix.PubSub.subscribe(Atavachron.PubSub, "admission")

    run = if opts[:claude], do: Atavachron.Runs.claude_smoke!(), else: Atavachron.Runs.smoke!()
    Mix.shell().info("run #{run.id}: queued attempt A")
    wait(run.id, System.monotonic_time(:millisecond))
  end

  defp wait(run_id, started) do
    receive do
      {:admission, event} ->
        seconds = div(System.monotonic_time(:millisecond) - started, 1000)
        Mix.shell().info("#{seconds}s  #{inspect(event)}")
        if done?(event, run_id), do: report(run_id), else: wait(run_id, started)
    after
      :timer.minutes(20) -> Mix.raise("no result after 20 minutes")
    end
  end

  defp done?({kind, {run_id, _label}}, run_id) when kind in [:finished, :killed, :timed_out],
    do: true

  defp done?({:failed, {run_id, _label}, _why}, run_id), do: true
  defp done?(_event, _run_id), do: false

  defp report(run_id) do
    query =
      from a in Atavachron.Records.Attempt,
        where: a.run_id == ^run_id,
        order_by: [a.label, a.try_number],
        preload: :worker

    for a <- Atavachron.Repo.all(query) do
      Mix.shell().info("""

      attempt #{a.label} try #{a.try_number} on #{a.worker.name}: #{a.state}#{if a.error, do: " (#{a.error})", else: ""}
      fixer: #{inspect(a.evidence["fixer"])}
      output: #{a.output_tail}
      diff:
      #{a.diff || "(none)"}
      """)

      {:ok, checkpoints} = Atavachron.SpriteClient.list_checkpoints(a.worker.name)
      Mix.shell().info("checkpoints on #{a.worker.name}:")
      for c <- checkpoints, do: Mix.shell().info("  #{c.id}  #{inspect(c.comment)}")
    end
  end
end
