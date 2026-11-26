defmodule Atavachron.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Before anything can log: the Sprites SDK keeps the token in plain structs.
    Atavachron.TokenFile.load()
    Atavachron.LogRedact.install([Application.get_env(:atavachron, :sprites_token)])

    children = [
      AtavachronWeb.Telemetry,
      Atavachron.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:atavachron, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:atavachron, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Atavachron.PubSub},
      {Task.Supervisor, name: Atavachron.TaskSupervisor},
      {DynamicSupervisor, name: Atavachron.SpriteClient.Relays, strategy: :one_for_one},
      Atavachron.Harness,
      # Start a worker by calling: Atavachron.Worker.start_link(arg)
      # {Atavachron.Worker, arg},
      # Start to serve requests, typically the last entry
      AtavachronWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Atavachron.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    AtavachronWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
