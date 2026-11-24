defmodule Atavachron.Repo do
  use Ecto.Repo,
    otp_app: :atavachron,
    adapter: Ecto.Adapters.SQLite3
end
