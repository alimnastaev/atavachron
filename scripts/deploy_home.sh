#!/usr/bin/env bash
# Deploys atavachron to the home Sprite. Runs on the LAPTOP.
#
# Pushes an explicit list of source paths (never _build, deps, local databases
# or env files) and builds on the Sprite: the release has to be built there
# (Linux x86_64, the native SQLite driver). The tests gate the build.
# Never runs the sprite CLI anywhere but here.
set -euo pipefail

sprite_name="atavachron"
tarball="/tmp/atavachron-src-$$.tgz"

cd "$(git rev-parse --show-toplevel)"

# A label for what's deployed: the commit the working tree is based on, plus
# "-dirty" when there are uncommitted changes. Nothing is committed or pushed.
commit="$(git rev-parse --short HEAD)"
if [ -n "$(git status --porcelain)" ]; then commit="$commit-dirty"; fi
printf 'commit %s\nat %s\n' "$commit" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > DEPLOY_INFO

# COPYFILE_DISABLE: no macOS "._*" metadata files in the archive.
COPYFILE_DISABLE=1 tar --no-xattrs --no-mac-metadata -czf "$tarball" \
  --exclude='priv/static/assets' --exclude='*.db' --exclude='*.db-*' \
  DEPLOY_INFO mix.exs mix.lock .formatter.exs config lib priv assets test scripts/build_on_home.sh
rm -f DEPLOY_INFO
echo "== source $(du -h "$tarball" | cut -f1), deploying $commit"

# -p creates /home/sprite/deploy on the Sprite if it's missing.
sprite file push -s "$sprite_name" -p "$tarball" /home/sprite/deploy/atavachron-src.tgz
rm -f "$tarball"

sprite exec -s "$sprite_name" --no-stdin -- bash -lc \
  "rm -rf /home/sprite/deploy/src && mkdir -p /home/sprite/deploy/src && tar -xzf /home/sprite/deploy/atavachron-src.tgz -C /home/sprite/deploy/src && bash /home/sprite/deploy/src/scripts/build_on_home.sh"
