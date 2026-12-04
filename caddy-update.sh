#!/bin/sh
# One auto-update check, executed by crond. The entrypoint writes the build
# and notification settings to /run so this job does not depend on cron's
# environment.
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

# Do not let a slow check overlap the next cron run.
exec 9>/tmp/caddy-update.lock
if ! flock -n 9; then
  log "Auto-update: previous check still running; skipping"
  exit 0
fi

# Invoke msmtp with the settings written by the entrypoint (one argv per line).
send_mail() {
  [ -s /run/smtp-args ] || return 1
  set --
  while IFS= read -r arg; do
    set -- "$@" "$arg"
  done </run/smtp-args
  msmtp "$@" -t
}

# Escape quotes, backslashes and newlines for a JSON string value.
json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
    | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
}

# POST the notification to Discord. The webhook URL is a secret, so error
# output goes to a file instead of the log (it can contain the URL).
send_discord() {
  [ -s /run/discord-webhook ] || return 1
  url="$(cat /run/discord-webhook)"
  printf '%s' "$1" | curl -fsS --max-time 20 -o /dev/null \
    -H 'Content-Type: application/json' --data-binary @- "$url" 2>/tmp/discord-error
}

notify_mail() {
  old_version="$1"
  new_version="$2"
  restarted="$3"

  if [ ! -s /run/smtp-args ] || [ ! -s /run/smtp-to ]; then
    log "Auto-update: mail notifications not configured"
    return 0
  fi

  to="$(cat /run/smtp-to)"
  new_short="$(printf '%s' "$new_version" | cut -d' ' -f1)"
  subject="Caddy rebuilt on $(hostname): ${new_short:-unknown}"

  if {
    printf 'To: %s\n' "$to"
    printf 'Subject: %s\n' "$subject"
    printf 'Auto-Submitted: auto-generated\n'
    printf '\n'
    printf 'Caddy was rebuilt on %s at %s.\n\n' "$(hostname)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    printf 'Previous version: %s\n' "${old_version:-unknown}"
    printf 'New version:      %s\n' "${new_version:-unknown}"
    printf 'Modules:          %s\n' "${CADDY_MODULES:-<none>}"
    if [ "$restarted" -eq 1 ]; then
      printf 'Restart:          Caddy restarted successfully\n'
    else
      printf 'Restart:          not confirmed, check the container logs\n'
    fi
  } | send_mail; then
    log "Auto-update: mail notification sent"
  else
    log "Auto-update: failed to send mail notification"
  fi
}

notify_discord() {
  old_version="$1"
  new_version="$2"
  restarted="$3"

  if [ ! -s /run/discord-webhook ]; then
    log "Auto-update: Discord notifications not configured"
    return 0
  fi

  if [ "$restarted" -eq 1 ]; then
    restart_text="Caddy restarted successfully"
  else
    restart_text="not confirmed, check the container logs"
  fi

  payload="$(printf '{"content":"**Caddy rebuilt on %s**\\nPrevious version: `%s`\\nNew version: `%s`\\nModules: `%s`\\nRestart: %s"}' \
    "$(json_escape "$(hostname)")" \
    "$(json_escape "${old_version:-unknown}")" \
    "$(json_escape "${new_version:-unknown}")" \
    "$(json_escape "${CADDY_MODULES:-<none>}")" \
    "$restart_text")"

  if send_discord "$payload"; then
    log "Auto-update: Discord notification sent"
  else
    log "Auto-update: failed to send Discord notification (details: /tmp/discord-error)"
  fi
}

# A failed rebuild leaves the running binary untouched, but is worth telling
# someone about; include the tail of the build log.
notify_failure() {
  version="${CADDY_VERSION:-latest}"
  modules="${CADDY_MODULES:-<none>}"
  current="$(/usr/bin/caddy version 2>/dev/null | head -n 1 || true)"
  log_tail="$(tail -n 10 /tmp/caddy-update-build.log 2>/dev/null | cut -c1-200 | head -c 1200)"

  if [ -s /run/smtp-args ] && [ -s /run/smtp-to ]; then
    to="$(cat /run/smtp-to)"
    if {
      printf 'To: %s\n' "$to"
      printf 'Subject: Caddy update FAILED on %s\n' "$(hostname)"
      printf 'Auto-Submitted: auto-generated\n'
      printf '\n'
      printf 'Caddy could not be rebuilt on %s at %s.\n\n' "$(hostname)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
      printf 'Requested version: %s\n' "$version"
      printf 'Modules:           %s\n' "$modules"
      printf 'Current binary:    %s\n\n' "${current:-unknown}"
      printf 'Nothing was replaced; the running Caddy was not restarted.\n\n'
      printf 'Build log (last lines):\n%s\n' "$log_tail"
    } | send_mail; then
      log "Auto-update: failure mail sent"
    else
      log "Auto-update: failed to send failure mail"
    fi
  else
    log "Auto-update: mail notifications not configured"
  fi

  if [ -s /run/discord-webhook ]; then
    content="$(printf '**Caddy update FAILED on %s**\nRequested version: `%s`\nModules: `%s`\nCurrent binary: `%s`\nNothing was replaced; the running Caddy was not restarted.\nBuild log:\n```\n%s\n```' \
      "$(hostname)" "$version" "$modules" "${current:-unknown}" "$log_tail")"
    payload="$(printf '{"content":"%s"}' "$(json_escape "$content")")"
    if send_discord "$payload"; then
      log "Auto-update: failure Discord notification sent"
    else
      log "Auto-update: failed to send failure Discord notification (details: /tmp/discord-error)"
    fi
  else
    log "Auto-update: Discord notifications not configured"
  fi
}

notify_update() {
  notify_mail "$1" "$2" "$3"
  notify_discord "$1" "$2" "$3"
}

log "Auto-update: checking for a newer build"
if ! build_caddy /usr/bin/caddy.next >/tmp/caddy-update-build.log 2>&1; then
  log "Auto-update: build failed; keeping current binary (log: /tmp/caddy-update-build.log)"
  rm -f /usr/bin/caddy.next
  notify_failure
  exit 0
fi

if cmp -s /usr/bin/caddy /usr/bin/caddy.next; then
  log "Auto-update: no changes"
  rm -f /usr/bin/caddy.next
  exit 0
fi

old_version="$(/usr/bin/caddy version 2>/dev/null | head -n 1 || true)"

log "Auto-update: new build detected; replacing binary and restarting Caddy"
# Same directory, so this rename is atomic and keeps file capabilities.
mv -f /usr/bin/caddy.next /usr/bin/caddy
new_version="$(/usr/bin/caddy version 2>/dev/null | head -n 1 || true)"

old_pid="$(cat /tmp/caddy.pid 2>/dev/null || true)"
: >/tmp/.caddy-restart-requested
if [ -n "$old_pid" ]; then
  kill -TERM "$old_pid" 2>/dev/null || true
fi

# Wait for the supervisor to start the new binary.
restarted=0
i=0
while [ "$i" -lt 60 ]; do
  new_pid="$(cat /tmp/caddy.pid 2>/dev/null || true)"
  if [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ] && kill -0 "$new_pid" 2>/dev/null; then
    restarted=1
    break
  fi
  sleep 1
  i=$((i + 1))
done

if [ "$restarted" -eq 1 ]; then
  log "Auto-update: Caddy restarted successfully, now running ${new_version:-unknown}"
else
  log "Auto-update: restart not confirmed within 60s"
fi

notify_update "$old_version" "$new_version" "$restarted"
