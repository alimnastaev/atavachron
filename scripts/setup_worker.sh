#!/usr/bin/env bash
# Builds a new worker's baseline. Runs on the LAPTOP, and only on a worker the
# harness doesn't know yet: it changes files there, and once a worker is
# registered nobody opens a console on it again.
#
#   sprite create --skip-console atavachron-worker-b   (once: creation spends budget)
#   bash scripts/setup_worker.sh atavachron-worker-b
#
# Then: flyctl at the baseline commit, the sealing program built from
# priv/worker/sealed and owned by root, a proof that the seal holds, Go's caches
# warmed by the full suite run sealed, checks, and the baseline checkpoint.
# Register the worker in Atavachron.Release afterwards.
# Each step can be run again; the checkpoint is taken only once.
set -euo pipefail

name="${1:?usage: bash scripts/setup_worker.sh atavachron-worker-<letter>}"
sha="3c7f64a2740792d4bf5d30f91a8772ad22120c1f"
comment="atavachron baseline flyctl ${sha:0:7} sealed"
repo="https://github.com/superfly/flyctl.git"
# The worker console's PATH minus ~/.local/bin (CLAUDE.md), so these commands
# run with the tools attempts get, and nothing a user could plant.
path_env="/.sprite/languages/ruby/rbenv/bin:/.sprite/languages/ruby/rbenv/shims:/.sprite/languages/python/pyenv/bin:/.sprite/languages/python/pyenv/shims:/.sprite/languages/go/current/bin:/.sprite/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

case "$name" in
  atavachron-worker-a) echo "refusing: worker-a is in use by the harness" >&2; exit 1 ;;
  atavachron-worker-[b-z]) ;;
  *) echo "refusing: a worker is named atavachron-worker-<letter>" >&2; exit 1 ;;
esac

cd "$(git rev-parse --show-toplevel)"

on() { sprite exec -s "$name" --no-stdin -- bash -c "export HOME=/home/sprite PATH='$path_env'; $1"; }
fail() { echo "STOP: $*" >&2; exit 1; }

echo "== $name: exists, and has no baseline yet"
checkpoints="$(sprite checkpoint list -s "$name" 2>&1)" ||
  fail "can't reach $name. Create it first, once: sprite create --skip-console $name"
if grep -qF "$comment" <<<"$checkpoints"; then
  fail "$name already has \"$comment\"; nothing to do"
fi
on "whoami; go version"

echo "== flyctl at ${sha:0:7}"
on "test -d /home/sprite/flyctl || git clone --quiet $repo /home/sprite/flyctl"
on "cd /home/sprite/flyctl && git checkout --quiet --detach $sha"

echo "== the sealing program, built here and owned by root"
sprite file push -s "$name" -p priv/worker/sealed/go.mod priv/worker/sealed/main.go /home/sprite/sealed-src/
on "cd /home/sprite/sealed-src && CGO_ENABLED=0 go build -trimpath -o atavachron-sealed . && sudo install -o root -g root -m 0755 atavachron-sealed /usr/local/bin/atavachron-sealed && cd / && rm -rf /home/sprite/sealed-src"
owners="$(on "stat -c '%U:%G %a' /usr/local/bin /usr/local/bin/atavachron-sealed")"
echo "$owners"
[ "$owners" = "$(printf 'root:root 755\nroot:root 755')" ] || fail "the sealing program or its folder isn't root-owned 755"

echo "== the seal holds"
seal="$(on "/usr/bin/unshare --mount --propagation private --pid --fork --mount-proc --kill-child -- /usr/local/bin/atavachron-sealed /bin/sh -c 'grep -E \"^(CapEff|NoNewPrivs)\" /proc/self/status; sudo -n true 2>/dev/null && echo sudo=open || echo sudo=blocked'")"
echo "$seal"
echo "$seal" | grep -Eq '^CapEff:[[:space:]]+0000000000000000$' || fail "capabilities weren't dropped"
echo "$seal" | grep -Eq '^NoNewPrivs:[[:space:]]+1$' || fail "no_new_privs isn't set"
echo "$seal" | grep -qx 'sudo=blocked' || fail "sudo works inside the seal"

echo "== Go's caches: the full suite once, sealed like every attempt (a few minutes)"
# Unsealed, the sprite user's root-like powers (DAC_OVERRIDE) break two flyctl
# tests that expect a read-only folder to stop a write; sealed, they pass.
on "/usr/bin/unshare --mount --propagation private --pid --fork --mount-proc --kill-child -- /usr/local/bin/atavachron-sealed /bin/sh -c 'export HOME=/home/sprite PATH=$path_env; cd /home/sprite/flyctl && go mod download && go test ./... > /home/sprite/suite.txt 2>&1'; echo \"exit \$?\"; echo \"ok: \$(grep -c '^ok' /home/sprite/suite.txt)\"; grep '^FAIL' /home/sprite/suite.txt | head -20; rm -f /home/sprite/suite.txt" | tee /tmp/"$name"-suite.txt
grep -q '^exit 0$' /tmp/"$name"-suite.txt || fail "the flyctl suite failed on $name (see above)"

echo "== a clean repository at ${sha:0:7}"
state="$(on "cd /home/sprite/flyctl && git rev-parse HEAD && git status --porcelain | wc -l")"
echo "$state"
[ "$state" = "$(printf '%s\n0' "$sha")" ] || fail "flyctl isn't clean at $sha"
on "command -v claude || echo 'claude: not on this PATH (check how worker-a finds it)'"

echo "== the baseline checkpoint"
sprite checkpoint create -s "$name" --comment "$comment"
count="$(sprite checkpoint list -s "$name" | grep -cF "$comment" || true)"
[ "$count" = "1" ] || fail "expected exactly one \"$comment\", found $count"

echo "== $name is ready. Add it to Atavachron.Release's @workers, commit and deploy."
