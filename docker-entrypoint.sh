#!/bin/sh
# Builds Caddy with xcaddy using CADDY_VERSION / CADDY_MODULES, then runs the
# command passed to the container. With no command, runs:
#   caddy run --config "$CADDY_CONFIG" --adapter "$CADDY_ADAPTER"
# (CADDY_CONFIG defaults to /etc/caddy/Caddyfile, CADDY_ADAPTER to caddyfile;
# set CADDY_ADAPTER to an empty string for Caddy's native JSON config.)
set -eu

log() { printf '==> %s\n' "$*" >&2; }

# Accept "2.11.9" (tag without the v), "v2.11.9", a branch, a commit SHA,
# "latest", or empty. Only values that look like version numbers get a "v".
normalize_version() {
  case "$1" in
    ""|latest)        printf '' ;;
    v[0-9]*)          printf '%s' "$1" ;;
    [0-9]*.[0-9]*)    printf 'v%s' "$1" ;;
    *)                printf '%s' "$1" ;;
  esac
}

build_caddy() {
  version="$(normalize_version "${CADDY_VERSION:-latest}")"
  modules="${CADDY_MODULES:-}"

  if [ -n "$version" ]; then
    log "Building Caddy ${version}"
  else
    log "Building latest Caddy"
  fi
  log "Modules: ${modules:-<none>}"

  # Expand the whitespace/comma separated module list into --with flags.
  set --
  if [ -n "$version" ]; then
    set -- "$version"
  fi
  for module in $(printf '%s' "$modules" | tr ',' ' '); do
    set -- "$@" --with "$module"
  done

  xcaddy build --output /usr/bin/caddy "$@"
}

build_caddy

if [ "$#" -eq 0 ]; then
  config="${CADDY_CONFIG:-/etc/caddy/Caddyfile}"
  # No colon: an explicitly empty CADDY_ADAPTER means "no adapter" (JSON).
  adapter="${CADDY_ADAPTER-caddyfile}"

  log "Running Caddy with config ${config}${adapter:+ (adapter: ${adapter})}"
  set -- caddy run --config "$config"
  if [ -n "$adapter" ]; then
    set -- "$@" --adapter "$adapter"
  fi
fi

exec "$@"
