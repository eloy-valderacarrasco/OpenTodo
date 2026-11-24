#!/usr/bin/env bash
# A throwaway instance running this checkout in Podman, seeded with sample data.
#
#   scripts/dev-container.sh [up|logs|shell|down|clean]
#
#   up      build the dev image if needed, start the container, seed the sample account,
#           wait for the API and the web app, print the URL to open
#   logs    the API and Vite output
#   shell   a shell in the container, at /work (the checkout)
#   down    stop and remove the container: the seeded data goes with it
#   clean   `down` and remove the image and the caches
#
# Nothing persists. The data lives in the container, so every `up` starts from the sample
# account and `down` leaves nothing behind. The checkout is mounted read-only, so edits
# are live: Vite hot-reloads the web app and `go run` rebuilds the API on restart.
#
# Sample data (cmd/devseed, a development tool that is never part of the server):
#   dev@example.com / dev-password   owner
#   projects (Website redesign, Personal, Bugs), labels, tasks around today, a subtask
#   pair, a comment, a time entry, a note and a saved view. LARGE=1 seeds the 10,000-task
#   performance account (cmd/perfseed) instead, same owner and password.
#
# Environment:
#   PORT=5173            host port for the web app; open this one
#   API_PORT=8080        host port for the API (the web app reaches it inside the container)
#   IMAGE=opentodo-dev   image tag; the container is named after it
#   LARGE=1              seed the 10,000-task account
#   REFRESH=1            rebuild the image even if it looks up to date
#   OPEN=1               open the URL in a browser when it is ready
set -uo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo" || exit 1

IMAGE=${IMAGE:-opentodo-dev}
NAME=$IMAGE
# Whether a port was named: a named one is used as is, a default that is taken is moved
# to a free one instead (8080 and 5173 are often taken on a laptop).
PORT_NAMED=0
[ -n "${PORT:-}${WEB_PORT:-}" ] && PORT_NAMED=1
API_PORT_NAMED=0
[ -n "${API_PORT:-}" ] && API_PORT_NAMED=1
WEB_PORT=${PORT:-${WEB_PORT:-5173}}
API_PORT=${API_PORT:-8080}
TAG=$IMAGE:local
# node_modules, the Go caches and the npm cache are named volumes: they are not data,
# and reinstalling or recompiling everything on each `up` is slow.
CACHES="opentodo-dev-node opentodo-dev-npm opentodo-dev-gocache opentodo-dev-gomod"

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

require_podman() {
  have podman || die "podman is not installed (see https://podman.io/docs/installation)"
  podman info >/dev/null 2>&1 || die "podman is not running (podman machine start, or the Podman Desktop app)"
}

# The dev image: the toolchains only. The source, node_modules and the caches come in as
# mounts, so an edit on the host is what the container runs. The golang tag follows
# go.mod's toolchain; both are pinned by digest, as Dockerfile's bases are.
dockerfile() {
  local toolchain
  toolchain=$(grep -oE '^toolchain go[0-9.]+' go.mod | cut -d' ' -f2)
  [ -n "$toolchain" ] || toolchain=$(grep -oE '^go [0-9.]+' go.mod | cut -d' ' -f2)
  cat <<EOF
FROM golang:${toolchain}-alpine@sha256:0a5f7fe796599ff487605987432e7619ae45beeb2fba4c2ce0b907879932aebf
RUN apk add --no-cache nodejs npm ca-certificates
ENV GOTOOLCHAIN=local \\
    GOCACHE=/home/dev/.cache/go-build \\
    GOMODCACHE=/home/dev/go/pkg/mod \\
    GOPATH=/home/dev/go \\
    HOME=/home/dev \\
    NPM_CONFIG_CACHE=/home/dev/.cache/npm \\
    OPENTODO_DATA_DIR=/data \\
    CGO_ENABLED=0
RUN adduser -D -u 1000 dev \\
    && mkdir -p /work /data /home/dev/.cache /home/dev/go \\
    && chown -R dev:dev /work /data /home/dev
USER dev
WORKDIR /work
EOF
}

# Build the image when it is missing (REFRESH=1 rebuilds it): it holds only the
# toolchains, so a source edit never needs a rebuild, because the source is mounted.
build() {
  require_podman
  if [ "${REFRESH:-0}" != 1 ] && podman image exists "$TAG"; then
    say "reusing $TAG (REFRESH=1 rebuilds it)"
    return 0
  fi
  say "building $TAG (Go and Node toolchains)"
  local stamp
  stamp=$(mktemp)
  dockerfile > "$stamp"
  podman build --tag "$TAG" --file "$stamp" . || { rm -f "$stamp"; die "the dev image did not build"; }
  rm -f "$stamp"
}

ensure_caches() {
  local v
  for v in $CACHES; do
    podman volume exists "$v" || podman volume create "$v" >/dev/null || die "could not create $v"
  done
}

# A free TCP port on 127.0.0.1: the default ports are often taken on a laptop.
free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()' 2>/dev/null
}

# A default port that is taken gets a free one; a port the person named is used as is,
# so a clash there is reported by the engine rather than silently moved.
pick_port() {
  local want=$1 named=$2 free
  [ "$named" = 1 ] && { printf '%s' "$want"; return 0; }
  free=$(free_port)
  printf '%s' "${free:-$want}"
}

# Wait for one URL, printing the container's output if it never answers.
wait_for() {
  local what=$1 url=$2
  for _ in $(seq 1 240); do
    curl -fsS -o /dev/null "$url" 2>/dev/null && return 0
    if [ "$(podman inspect --format '{{.State.Running}}' "$NAME" 2>/dev/null)" = "false" ]; then
      logs
      die "$NAME exited while starting ($what did not come up)"
    fi
    sleep 0.5
  done
  logs
  die "$what did not come up within 120 s: $url"
}

up() {
  require_podman
  build || exit 1
  ensure_caches

  if podman container exists "$NAME"; then
    say "replacing the previous $NAME (its data goes with it)"
    podman rm -f "$NAME" >/dev/null
  fi
  API_PORT=$(pick_port "$API_PORT" "$API_PORT_NAMED")
  WEB_PORT=$(pick_port "$WEB_PORT" "$PORT_NAMED")
  say "starting $NAME: API :$API_PORT, web app :$WEB_PORT (from $repo)"
  # --read-only with a writable /tmp and the caches: the checkout is mounted read-only
  # (it is the host's) and the only writable paths are the volumes below.
  podman run --detach \
    --name "$NAME" \
    --publish "127.0.0.1:$API_PORT:8080" \
    --publish "127.0.0.1:$WEB_PORT:5173" \
    --volume "$repo:/work:ro,Z" \
    --volume opentodo-dev-gocache:/home/dev/.cache/go-build \
    --volume opentodo-dev-gomod:/home/dev/go/pkg/mod \
    --volume opentodo-dev-npm:/home/dev/.cache/npm \
    --volume opentodo-dev-node:/work/web/node_modules \
    --tmpfs /tmp \
    --tmpfs /data:rw,mode=1777 \
    --read-only \
    --security-opt no-new-privileges \
    --cap-drop all \
    --workdir /work \
    --env HOME=/home/dev \
    --env GOCACHE=/home/dev/.cache/go-build \
    --env GOMODCACHE=/home/dev/go/pkg/mod \
    --env GOPATH=/home/dev/go \
    --env GOTOOLCHAIN=local \
    --env NPM_CONFIG_CACHE=/home/dev/.cache/npm \
    --env CGO_ENABLED=0 \
    --env OPENTODO_ADDR=:8080 \
    --env OPENTODO_DATA_DIR=/data \
    --env OPENTODO_LOG_LEVEL=info \
    --env VITE_API_TARGET=http://127.0.0.1:8080 \
    --env NODE_ENV=development \
    --env LARGE=${LARGE:-0} \
    "$TAG" sh -uc '
      # Dependencies, once per node_modules volume and again when the lockfile changes.
      MODULES=/work/web/node_modules
      if [ ! -f "$MODULES/.stamp" ] || [ /work/web/package-lock.json -nt "$MODULES/.stamp" ]; then
        echo "== npm ci (first start or a changed lockfile)"
        ( cd /work/web && npm ci --no-audit --no-fund ) || exit 1
        touch "$MODULES/.stamp"
      fi
      # A fresh instance, seeded before the server opens the database. /data belongs to
      # the container, so it is thrown away with it.
      cd /work || exit 1
      if [ "${LARGE:-0}" = 1 ]; then
        echo "== seeding the 10,000-task account (cmd/perfseed)"
        go run ./cmd/perfseed -data /data -summary /data/perfseed.json || exit 1
      else
        echo "== seeding the sample account (cmd/devseed)"
        go run ./cmd/devseed -data /data || exit 1
      fi
      # The API and the web app together; a failure of either stops both.
      echo "== go run ./cmd/opentodo on :8080 and npm run dev (Vite) on :5173"
      trap "kill 0" INT TERM EXIT
      go run ./cmd/opentodo &
      cd /work/web || exit 1
      exec npm run dev -- --host 0.0.0.0
    ' >/dev/null || die "the container did not start"

  say "waiting for the API and the web app (the first start installs dependencies)"
  wait_for "the API" "http://127.0.0.1:$API_PORT/healthz"
  wait_for "the web app" "http://127.0.0.1:$WEB_PORT/"
  local url="http://localhost:$WEB_PORT"
  say "ready — open $url"
  echo "  sign in:  dev@example.com / dev-password"
  echo "  the API:  http://localhost:$API_PORT (the web app proxies /api to it)"
  echo "  edits:    the checkout is mounted at /work: Vite hot-reloads, Go rebuilds on up"
  echo "  logs:     scripts/dev-container.sh logs"
  echo "  stop:     scripts/dev-container.sh down (the data goes with the container)"
  if [ "${OPEN:-0}" = 1 ]; then
    (xdg-open "$url" || open "$url") >/dev/null 2>&1 &
  fi
}

shell_in() {
  require_podman
  podman container exists "$NAME" || die "$NAME is not running: run '$0 up' first"
  podman exec --interactive --tty "$NAME" sh -c 'cd /work && exec sh'
}

logs() { podman logs --tail 80 "$NAME" 2>&1 || true; }

down() {
  require_podman
  if podman container exists "$NAME"; then
    say "stopping and removing $NAME (its data goes with it)"
    podman rm --force "$NAME" >/dev/null
  else
    say "no $NAME to stop"
  fi
}

clean() {
  down
  require_podman
  podman image exists "$TAG" && { say "removing the image $TAG"; podman rmi "$TAG" >/dev/null; }
  local v
  for v in $CACHES; do
    podman volume exists "$v" && { say "removing the cache $v"; podman volume rm "$v" >/dev/null; }
  done
}

case "${1:-up}" in
  up) up ;;
  shell) shell_in ;;
  logs) logs ;;
  down) down ;;
  clean) clean ;;
  *) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
