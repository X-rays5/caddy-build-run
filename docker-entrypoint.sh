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
#
# With pinned versions but notification channels configured, the same cron job
# runs in check-only mode: it reports newer Caddy/module releases over the
# configured channels but never rebuilds.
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

notifications_configured() {
  { [ -n "${SMTP_HOST:-}" ] && [ -n "${SMTP_TO:-}" ]; } || [ -n "${DISCORD_WEBHOOK_URL:-}" ]
}

# Install the crontab and start BusyBox crond. Build settings are written to
# /run because cron jobs do not inherit the container environment. The mode
# tells caddy-update.sh whether to rebuild (1) or only check for newer pinned
# releases (0).
start_cron_updater() {
  mode="$1"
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
  printf '%s\n' "$mode" >/run/caddy-auto-update
  chmod 600 /run/caddy-version /run/caddy-modules /run/caddy-auto-update

  crontab_dir=/var/spool/cron/crontabs
  mkdir -p "$crontab_dir"
  {
    printf 'SHELL=/bin/sh\n'
    printf 'PATH=%s\n' "$PATH"
    printf '%s /usr/local/bin/caddy-update.sh >>/proc/1/fd/1 2>&1\n' "$cron"
  } >"$crontab_dir/root"
  chmod 600 "$crontab_dir/root"

  if [ "$mode" = "1" ]; then
    log "Auto-update enabled (cron: ${cron})"
  else
    log "Update checks enabled for pinned versions (cron: ${cron})"
  fi
  if ! crond -b -l 8 -c "$crontab_dir"; then
    log "Auto-update: failed to start crond"
  fi
}

# Write msmtp command-line settings for the cron job (which does not inherit
# the container environment). One argument per line; the password goes to a
# separate file so it never appears in the process list or argv.
setup_mail_notifications() {
  if [ -z "${SMTP_HOST:-}" ] || [ -z "${SMTP_TO:-}" ]; then
    log "Mail notifications disabled (set SMTP_HOST and SMTP_TO to enable)"
    return 0
  fi

  tls="${SMTP_TLS:-starttls}"
  case "$tls" in
    starttls|on|true|yes)
      port="${SMTP_PORT:-587}"; tls_on=1; starttls_on=1 ;;
    smtps|implicit|ssl|tls)
      port="${SMTP_PORT:-465}"; tls_on=1; starttls_on=0 ;;
    none|off|false|no|plain)
      port="${SMTP_PORT:-25}"; tls_on=0; starttls_on=0 ;;
    *)
      log "Ignoring invalid SMTP_TLS='${tls}'; using starttls"
      port="${SMTP_PORT:-587}"; tls_on=1; starttls_on=1 ;;
  esac

  from="${SMTP_FROM:-${SMTP_USER:-caddy@$(hostname)}}"

  mkdir -p /run
  {
    printf '%s\n' "--host=${SMTP_HOST}"
    printf '%s\n' "--port=${port}"
    printf '%s\n' "--timeout=20"
    printf '%s\n' "--from=${from}"
    printf '%s\n' "--set-from-header=on"
    if [ "$tls_on" -eq 1 ]; then
      printf '%s\n' "--tls=on"
      if [ "$starttls_on" -eq 1 ]; then
        printf '%s\n' "--tls-starttls=on"
      else
        printf '%s\n' "--tls-starttls=off"
      fi
      printf '%s\n' "--tls-trust-file=/etc/ssl/certs/ca-certificates.crt"
    else
      printf '%s\n' "--tls=off"
    fi
    if [ -n "${SMTP_USER:-}" ]; then
      printf '%s\n' "--auth=on"
      printf '%s\n' "--user=${SMTP_USER}"
      printf '%s\n' "--passwordeval=cat /run/smtp-password"
    else
      printf '%s\n' "--auth=off"
    fi
  } >/run/smtp-args
  chmod 600 /run/smtp-args

  printf '%s\n' "$SMTP_TO" >/run/smtp-to
  chmod 600 /run/smtp-to

  if [ -n "${SMTP_USER:-}" ]; then
    printf '%s' "${SMTP_PASSWORD:-}" >/run/smtp-password
    chmod 600 /run/smtp-password
    if [ -z "${SMTP_PASSWORD:-}" ]; then
      log "Warning: SMTP_USER is set but SMTP_PASSWORD is empty"
    fi
  else
    rm -f /run/smtp-password
  fi

  log "Mail notifications enabled (${SMTP_HOST}:${port}, to ${SMTP_TO})"
}

# Store the webhook URL where the cron job can read it. It is not logged and
# the file is only readable by root.
setup_discord_notifications() {
  if [ -z "${DISCORD_WEBHOOK_URL:-}" ]; then
    log "Discord notifications disabled (set DISCORD_WEBHOOK_URL to enable)"
    return 0
  fi

  mkdir -p /run
  printf '%s\n' "$DISCORD_WEBHOOK_URL" >/run/discord-webhook
  chmod 600 /run/discord-webhook
  log "Discord notifications enabled"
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
  updater_mode=1
elif notifications_configured; then
  # Pinned versions: do not rebuild, but report newer releases.
  updater_mode=0
else
  exec "$@"
fi

start_cron_updater "$updater_mode"
setup_mail_notifications
setup_discord_notifications
run_supervised "$@"
