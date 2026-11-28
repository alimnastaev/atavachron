import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :atavachron, Atavachron.Repo,
  database: Path.expand("../atavachron_test.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :atavachron, AtavachronWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "WHl4CgDZtwA0+kz40GUS4nnFS/d+I8Mcs5yPdlo63NwnMZCeIqUIzSmAJXCzaBAw",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Worker Sprites: an in-memory fake, so tests never touch a real Sprite.
config :atavachron, :sprite_client, Atavachron.SpriteClient.Fake

# Tests start their own named Settings and controller copies.
config :atavachron, start_harness: false

# A placeholder gateway; tests never call it.
config :atavachron, :anthropic_gateway_url, "https://gateway.test/anthropic"

config :atavachron, :github_req_options, plug: {Req.Test, Atavachron.Issues}

# Jev (TypeSafeAI) in tests: Req.Test stubs, never the gateway.
config :atavachron, :jev_req_options, plug: {Req.Test, Atavachron.Jev}

# The fork (github-fork connector) in tests: Req.Test stubs, never the gateway.
config :atavachron, :fork_req_options, plug: {Req.Test, Atavachron.Fork}
