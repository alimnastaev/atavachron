#!/usr/bin/env bash
# Builds, tests and installs atavachron, then recreates its service. Runs ON
# THE HOME SPRITE, started by scripts/deploy_home.sh from the laptop. Needs no
# credential of any kind, and puts none on the Sprite.
set -euo pipefail

src="/home/sprite/deploy/src"
build="/home/sprite/build/atavachron"
app="/home/sprite/app"
data="/home/sprite/data"

# Non-secret settings only. SECRET_KEY_BASE is generated at every start
# (config/runtime.exs). Erlang distribution is off: no remote shell, no cookie.
service_env="RELEASE_DISTRIBUTION=none,SPRITES_TOKEN_FILE=/home/sprite/secrets/sprites_token,PHX_SERVER=true,PHX_HOST=atavachron-b6txc.sprites.app,PORT=8080,DATABASE_PATH=$data/atavachron.db,ANTHROPIC_GATEWAY_URL=https://api.sprites.dev/v1/gateway/anthropic/hV4XWILpESvpSqG9sUbZbw"

mkdir -p "$build" "$data"
cd "$build"
# Replace the sources; keep deps/ and _build/ so later builds are fast.
rm -rf DEPLOY_INFO mix.exs mix.lock .formatter.exs config lib priv assets test scripts
cp -a "$src"/. "$build"/

echo "== $(head -1 DEPLOY_INFO) on $(elixir --version | tail -1)"

mix local.hex --force --if-missing
mix local.rebar --force --if-missing

echo "== deps"
mix deps.get

echo "== tests, the gate: a failure stops the deploy"
MIX_ENV=test mix test

echo "== assets and release"
# Compile first: LiveView writes colocated CSS and JS into _build/prod, and
# the asset build imports them (phoenix-colocated/atavachron/...).
MIX_ENV=prod mix compile
MIX_ENV=prod mix assets.setup
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release --overwrite

echo "== install"
# The service definition is recreated on every deploy, so it is always exactly
# what this script says.
if sprite-env services get atavachron >/dev/null 2>&1; then
  sprite-env services delete atavachron
fi
rm -rf "$app.new" "$app.old"
cp -a "$build/_build/prod/rel/atavachron" "$app.new"
cp DEPLOY_INFO "$app.new/DEPLOY_INFO"
if [ -d "$app" ]; then mv "$app" "$app.old"; fi
mv "$app.new" "$app"

echo "== setup: migrations and workers"
env $(echo "$service_env" | tr ',' ' ') "$app/bin/atavachron" eval "Atavachron.Release.setup()"

echo "== service"
sprite-env services create atavachron --cmd "$app/bin/atavachron" --args start \
  --dir "$app" --env "$service_env" --http-port 8080 --duration 20s

echo "== deployed $(head -1 "$app/DEPLOY_INFO")"
