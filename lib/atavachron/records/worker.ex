defmodule Atavachron.Records.Worker do
  @moduledoc "A worker Sprite and the baseline checkpoint every attempt starts from."
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(ready busy broken missing)

  schema "workers" do
    field :name, :string
    field :baseline_comment, :string
    field :upstream_sha, :string
    field :known_failures, {:array, :string}, default: []
    field :status, :string, default: "ready"

    has_many :attempts, Atavachron.Records.Attempt

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(worker, attrs) do
    worker
    |> cast(attrs, [:name, :baseline_comment, :upstream_sha, :known_failures, :status])
    |> validate_required([:name, :baseline_comment, :upstream_sha, :status])
    # The harness token is scoped to this prefix; anything else is out of reach.
    |> validate_format(:name, ~r/^atavachron-worker-[a-z0-9-]+$/)
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:name)
  end
end
