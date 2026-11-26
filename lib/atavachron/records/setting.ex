defmodule Atavachron.Records.Setting do
  @moduledoc """
  Live settings that must survive the chaos button. One row, owned by the
  settings process.
  """
  use Ecto.Schema
  import Ecto.Changeset

  # One slot per worker. 0 stops admissions and lets running attempts drain.
  @max_limit 3

  schema "settings" do
    field :concurrency_limit, :integer, default: 1

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  def changeset(setting, attrs) do
    setting
    |> cast(attrs, [:concurrency_limit])
    |> validate_required([:concurrency_limit])
    |> validate_number(:concurrency_limit,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: @max_limit
    )
  end
end
