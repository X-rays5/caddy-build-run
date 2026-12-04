#!/bin/sh
# Builds Caddy with xcaddy using CADDY_VERSION / CADDY_MODULES, then runs the
# command passed to the container. With no command, runs:
#   caddy run --config "$CADDY_CONFIG" --adapter "$CADDY_ADAPTER"
# (CADDY_CONFIG defaults to /etc/caddy/Caddyfile, CADDY_ADAPTER to caddyfile;
# set CADDY_ADAPTER to an empty string for Caddy's native JSON config.)
#
# When an auto version is in use (CADDY_VERSION=latest/empty, or modules
# without @version), a crond job runs caddy-update.sh on the
# CADDY_AUTO_UPDATE_CRON schedule; it swaps the binary when a rebuild differs
# and gracefully restarts Caddy. CADDY_AUTO_UPDATE can force it on (1) or off
# (0); the default is "auto".
set -eu

. /usr/local/bin/caddy-lib.sh

auto_versions_in_use() {
  case "${CADDY_VERSION:-latest}" in
    ""|latest) return 0 ;;
  esac
  for module in $(printf '%s' "${CADDY_MODULES:-}" | tr ',' ' '); do
    case "$module" in
      *@*) ;;
      *) return 0 ;;
    esac
  done
  return 1
}

auto_update_enabled() {
  case "${CADDY_AUTO_UPDATE:-auto}" in
    0|false|no|off) return 1 ;;
    1|true|yes|on)  return 0 ;;
    ""|auto)        auto_versions_in_use ;;
    *)
      log "Ignoring invalid CADDY_AUTO_UPDATE='${CADDY_AUTO_UPDATE}'"
      auto_versions_in_use
      ;;
  esac
}

# Install the crontab and start BusyBox crond. Build settings are written to
# /run because cron jobs do not inherit the container environment.
start_cron_updater() {
  cron="${CADDY_AUTO_UPDATE_CRON:-17 3 * * *}"

  # Count fields without glob-expanding the asterisks.
  set -f
  set -- $cron
  fields=$#
  set +f

  if [ "$fields" -ne 5 ]; then
    log "Auto-update disabled: CADDY_AUTO_UPDATE_CRON needs 5 fields, got '${cron}'"
    return 0
  fi

  mkdir -p /run
  printf '%s\n' "${CADDY_VERSION:-latest}" >/run/caddy-version
  printf '%s\n' "${CADDY_MODULES:-}" >/run/caddy-modules
  chmod 600 /run/caddy-version /run/caddy-modules

  crontab_dir=/var/spool/cron/crontabs
  mkdir -p "$crontab_dir"
  {
    printf 'SHELL=/bin/sh\n'
    printf 'PATH=%s\n' "$PATH"
    printf '%s /usr/local/bin/caddy-update.sh >>/proc/1/fd/1 2>&1\n' "$cron"
  } >"$crontab_dir/root"
  chmod 600 "$crontab_dir/root"

  log "Auto-update enabled (cron: ${cron})"
  if ! crond -b -l 8 -c "$crontab_dir"; then
    log "Auto-update: failed to start crond"
  fi
}

# Run the command as a child so the updater can restart it. Exits when the
# child exits, unless the restart was requested by the updater.
run_supervised() {
  pidfile=/tmp/caddy.pid
  restart_request=/tmp/.caddy-restart-requested
  rm -f "$pidfile" "$restart_request"

  stopping=0
  caddy_pid=""
  trap 'stopping=1; if [ -n "$caddy_pid" ]; then kill -TERM "$caddy_pid" 2>/dev/null || true; fi' TERM INT

  while :; do
    "$@" &
    caddy_pid=$!
    printf '%s\n' "$caddy_pid" >"$pidfile"

    status=0
    wait "$caddy_pid" || status=$?

    if [ "$stopping" -eq 1 ]; then
      exit "$status"
    fi

    if [ -e "$restart_request" ]; then
      rm -f "$restart_request"
      log "Restarting Caddy with the updated binary"
      continue
    fi

    log "Caddy exited with status ${status}"
    exit "$status"
  done
}

version="$(normalize_version "${CADDY_VERSION:-latest}")"
if [ -n "$version" ]; then
  log "Building Caddy ${version}"
else
  log "Building latest Caddy"
fi
log "Modules: ${CADDY_MODULES:-<none>}"
build_caddy /usr/bin/caddy

# An explicit command replaces the default `caddy run` (and is not supervised).
if [ "$#" -gt 0 ]; then
  exec "$@"
fi

config="${CADDY_CONFIG:-/etc/caddy/Caddyfile}"
# No colon: an explicitly empty CADDY_ADAPTER means "no adapter" (JSON).
adapter="${CADDY_ADAPTER-caddyfile}"

log "Running Caddy with config ${config}${adapter:+ (adapter: ${adapter})}"
set -- caddy run --config "$config"
if [ -n "$adapter" ]; then
  set -- "$@" --adapter "$adapter"
fi

if auto_update_enabled; then
  start_cron_updater
  run_supervised "$@"
else
  exec "$@"
fi
