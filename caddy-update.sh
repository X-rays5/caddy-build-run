#!/bin/sh
# One auto-update check, executed by crond. The entrypoint writes the build
# settings to /run so this job does not depend on cron's environment.
set -eu

if [ -r /run/caddy-version ]; then
  CADDY_VERSION="$(cat /run/caddy-version)"
fi
if [ -r /run/caddy-modules ]; then
  CADDY_MODULES="$(cat /run/caddy-modules)"
fi

# cron does not inherit the image's ENV directives.
: "${CGO_ENABLED:=0}"; export CGO_ENABLED
: "${GOTOOLCHAIN:=auto}"; export GOTOOLCHAIN
: "${XCADDY_SETCAP:=1}"; export XCADDY_SETCAP
: "${GOCACHE:=/go/cache}"; export GOCACHE
: "${GOMODCACHE:=/go/pkg/mod}"; export GOMODCACHE

. /usr/local/bin/caddy-lib.sh

log "Auto-update: checking for a newer build"
if ! build_caddy /usr/bin/caddy.next >/tmp/caddy-update-build.log 2>&1; then
  log "Auto-update: build failed; keeping current binary (log: /tmp/caddy-update-build.log)"
  rm -f /usr/bin/caddy.next
  exit 0
fi

if cmp -s /usr/bin/caddy /usr/bin/caddy.next; then
  log "Auto-update: no changes"
  rm -f /usr/bin/caddy.next
  exit 0
fi

log "Auto-update: new build detected; replacing binary and restarting Caddy"
# Same directory, so this rename is atomic and keeps file capabilities.
mv -f /usr/bin/caddy.next /usr/bin/caddy
: >/tmp/.caddy-restart-requested
pid="$(cat /tmp/caddy.pid 2>/dev/null || true)"
if [ -n "$pid" ]; then
  kill -TERM "$pid" 2>/dev/null || true
fi
