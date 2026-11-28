defmodule Atavachron.Records.Attempt do
  @moduledoc """
  One fix attempt (A, B or C) for a run. `diff` is the single source of truth:
  it is what the clean replay judges and what the PR contains.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @states ~w(queued running finished failed killed timed_out)

  schema "attempts" do
    belongs_to :run, Atavachron.Records.Run
    belongs_to :worker, Atavachron.Records.Worker

    field :label, :string
    field :try_number, :integer, default: 1
    field :state, :string, default: "queued"
    field :diff, :string
    field :stripped, {:array, :string}, default: []
    field :evidence, :map, default: %{}
    field :output_tail, :string
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  def states, do: @states

  @doc false
  def changeset(attempt, attrs) do
    attempt
    |> cast(attrs, [
      :run_id,
      :worker_id,
      :label,
      :try_number,
      :state,
      :diff,
      :stripped,
      :evidence,
      :output_tail,
      :error,
      :started_at,
      :finished_at
    ])
    |> validate_required([:run_id, :worker_id, :label, :try_number, :state])
    |> validate_inclusion(:label, ~w(A B C R V W))
    |> validate_inclusion(:state, @states)
    |> validate_number(:try_number, greater_than: 0)
    |> unique_constraint([:run_id, :label, :try_number])
  end
end
