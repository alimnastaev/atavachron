defmodule Atavachron.Records.Run do
  @moduledoc "One GitHub issue going through the pipeline."
  use Ecto.Schema
  import Ecto.Changeset

  @states ~w(new skipped triage_review reproducing cannot_reproduce repro_review
             attempting judging fix_review pr_drafted failed)

  schema "runs" do
    field :issue_number, :integer
    field :issue_title, :string
    field :issue_url, :string
    field :upstream_sha, :string
    field :state, :string, default: "new"
    field :attempt_count, :integer, default: 1
    field :triage, :map, default: %{}
    field :repro, :map, default: %{}
    field :winner_label, :string
    field :pr_url, :string
    field :error, :string

    has_many :attempts, Atavachron.Records.Attempt

    timestamps(type: :utc_datetime_usec)
  end

  def states, do: @states

  @doc false
  def changeset(run, attrs) do
    run
    |> cast(attrs, [
      :issue_number,
      :issue_title,
      :issue_url,
      :upstream_sha,
      :state,
      :triage,
      :repro,
      :winner_label,
      :pr_url,
      :error
    ])
    |> validate_required([:issue_number, :issue_title, :issue_url, :upstream_sha, :state])
    |> validate_inclusion(:state, @states)
    |> validate_inclusion(:winner_label, ~w(A B C))
  end
end
