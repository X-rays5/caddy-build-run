#!/bin/sh
# One auto-update check, executed by crond. The entrypoint writes the build
# and notification settings to /run so this job does not depend on cron's
# environment.
#
# With auto versions (CADDY_VERSION=latest/empty or unpinned modules) the job
# rebuilds Caddy and swaps the binary when the result differs. With everything
# pinned it only checks the Go module proxy for newer releases and notifies.
set -eu

if [ -r /run/caddy-version ]; then
  CADDY_VERSION="$(cat /run/caddy-version)"
fi
if [ -r /run/caddy-modules ]; then
  CADDY_MODULES="$(cat /run/caddy-modules)"
fi
# 1 = rebuild when a newer build appears; 0 = pinned setup, only report
# whether updates are available.
if [ -r /run/caddy-auto-update ]; then
  AUTO_UPDATE="$(cat /run/caddy-auto-update)"
else
  AUTO_UPDATE=1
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

# ---------------------------------------------------------------------------
# Transports. Each returns 0 when sent, 2 when the channel is not configured,
# 1 on failure.
# ---------------------------------------------------------------------------

# Invoke msmtp with the settings written by the entrypoint (one argv per line).
send_mail() {
  [ -s /run/smtp-args ] || return 1
  set --
  while IFS= read -r arg; do
    set -- "$@" "$arg"
  done </run/smtp-args
  msmtp "$@" -t
}

send_mail_text() {
  [ -s /run/smtp-args ] && [ -s /run/smtp-to ] || return 2
  to="$(cat /run/smtp-to)"
  if {
    printf 'To: %s\n' "$to"
    printf 'Subject: %s\n' "$1"
    printf 'Auto-Submitted: auto-generated\n'
    printf '\n'
    printf '%s\n' "$2"
  } | send_mail; then
    return 0
  fi
  return 1
}

# Escape quotes, backslashes and newlines for a JSON string value.
json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
    | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
}

# POST to Discord. The webhook URL is a secret, so error output goes to a file
# instead of the log (it can contain the URL).
send_discord() {
  [ -s /run/discord-webhook ] || return 1
  url="$(cat /run/discord-webhook)"
  printf '%s' "$1" | curl -fsS --max-time 20 -o /dev/null \
    -H 'Content-Type: application/json' --data-binary @- "$url" 2>/tmp/discord-error
}

send_discord_text() {
  [ -s /run/discord-webhook ] || return 2
  payload="$(printf '{"content":"%s"}' "$(json_escape "$1")")"
  if send_discord "$payload"; then
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Notifications for a completed rebuild.
# ---------------------------------------------------------------------------

notify_update() {
  old_version="$1"
  new_version="$2"
  restarted="$3"

  if [ "$restarted" -eq 1 ]; then
    restart_text="Caddy restarted successfully"
  else
    restart_text="not confirmed, check the container logs"
  fi

  new_short="$(printf '%s' "$new_version" | cut -d' ' -f1)"
  subject="Caddy rebuilt on $(hostname): ${new_short:-unknown}"
  body="$(printf 'Caddy was rebuilt on %s at %s.\n\nPrevious version: %s\nNew version:      %s\nModules:          %s\nRestart:          %s' \
    "$(hostname)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" \
    "${old_version:-unknown}" "${new_version:-unknown}" \
    "${CADDY_MODULES:-<none>}" "$restart_text")"

  status=0
  send_mail_text "$subject" "$body" || status=$?
  case "$status" in
    0) log "Auto-update: mail notification sent" ;;
    1) log "Auto-update: failed to send mail notification" ;;
    2) log "Auto-update: mail notifications not configured" ;;
  esac

  content="$(printf '**Caddy rebuilt on %s**\nPrevious version: `%s`\nNew version: `%s`\nModules: `%s`\nRestart: %s' \
    "$(hostname)" "${old_version:-unknown}" "${new_version:-unknown}" \
    "${CADDY_MODULES:-<none>}" "$restart_text")"
  status=0
  send_discord_text "$content" || status=$?
  case "$status" in
    0) log "Auto-update: Discord notification sent" ;;
    1) log "Auto-update: failed to send Discord notification (details: /tmp/discord-error)" ;;
    2) log "Auto-update: Discord notifications not configured" ;;
  esac
}

# A failed rebuild leaves the running binary untouched, but is worth telling
# someone about; include the tail of the build log. A repeatedly failing build
# is only reported once per version/module combination, so cron does not send
# the same failure notification on every run.
notify_failure() {
  version="${CADDY_VERSION:-latest}"
  modules="${CADDY_MODULES:-<none>}"
  key="${version}|${modules}"
  if [ -s /tmp/caddy-failure.notified ] && [ "$(cat /tmp/caddy-failure.notified)" = "$key" ]; then
    log "Auto-update: failure already reported for ${version}; not repeating"
    return 0
  fi

  current="$(/usr/bin/caddy version 2>/dev/null | head -n 1 || true)"
  log_tail="$(tail -n 10 /tmp/caddy-update-build.log 2>/dev/null | cut -c1-200 | head -c 1200)"

  subject="Caddy update FAILED on $(hostname)"
  body="$(printf 'Caddy could not be rebuilt on %s at %s.\n\nRequested version: %s\nModules:           %s\nCurrent binary:    %s\n\nNothing was replaced; the running Caddy was not restarted.\n\nBuild log (last lines):\n%s' \
    "$(hostname)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" \
    "$version" "$modules" "${current:-unknown}" "$log_tail")"

  sent=0
  status=0
  send_mail_text "$subject" "$body" || status=$?
  case "$status" in
    0) log "Auto-update: failure mail sent"; sent=1 ;;
    1) log "Auto-update: failed to send failure mail" ;;
    2) log "Auto-update: mail notifications not configured" ;;
  esac

  content="$(printf '**Caddy update FAILED on %s**\nRequested version: `%s`\nModules: `%s`\nCurrent binary: `%s`\nNothing was replaced; the running Caddy was not restarted.\nBuild log:\n```\n%s\n```' \
    "$(hostname)" "$version" "$modules" "${current:-unknown}" "$log_tail")"
  status=0
  send_discord_text "$content" || status=$?
  case "$status" in
    0) log "Auto-update: failure Discord notification sent"; sent=1 ;;
    1) log "Auto-update: failed to send failure Discord notification (details: /tmp/discord-error)" ;;
    2) log "Auto-update: Discord notifications not configured" ;;
  esac

  if [ "$sent" -eq 1 ]; then
    printf '%s' "$key" >/tmp/caddy-failure.notified
  fi
}

# ---------------------------------------------------------------------------
# Notifications for pinned setups: report newer releases without rebuilding.
# ---------------------------------------------------------------------------

# Go module proxy paths use ! escapes for uppercase letters (A -> !a).
encode_module_path() {
  printf '%s' "$1" | awk '{
    s = ""
    for (i = 1; i <= length($0); i++) {
      c = substr($0, i, 1)
      if (c ~ /[A-Z]/) s = s "!" tolower(c)
      else s = s c
    }
    print s
  }'
}

latest_version() {
  path="$(encode_module_path "$1")"
  curl -fsSL --max-time 20 "https://proxy.golang.org/${path}/@latest" 2>/dev/null \
    | sed -n 's/.*"Version":"\([^"]*\)".*/\1/p'
}

# True when the candidate is newer than the current version, using the
# conventional vMAJOR.MINOR.PATCH ordering.
is_version_newer() {
  [ "$1" = "$2" ] && return 1
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$2" ]
}

notify_available() {
  updates="$1"

  subject="Caddy update available on $(hostname)"
  body="$(printf 'Update(s) available on %s at %s.\n\n%s\n\nThese versions are pinned, so Caddy was not rebuilt. Update CADDY_VERSION / CADDY_MODULES and restart the container to apply.' \
    "$(hostname)" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" "$updates")"

  sent=0
  status=0
  send_mail_text "$subject" "$body" || status=$?
  case "$status" in
    0) log "Auto-update: availability mail sent"; sent=1 ;;
    1) log "Auto-update: failed to send availability mail" ;;
    2) log "Auto-update: mail notifications not configured" ;;
  esac

  content="$(printf '**Caddy update available on %s**\n%s\nThese versions are pinned; nothing was rebuilt.' \
    "$(hostname)" "$updates")"
  status=0
  send_discord_text "$content" || status=$?
  case "$status" in
    0) log "Auto-update: availability Discord notification sent"; sent=1 ;;
    1) log "Auto-update: failed to send availability Discord notification (details: /tmp/discord-error)" ;;
    2) log "Auto-update: Discord notifications not configured" ;;
  esac

  # Remember what was reported so the same set is not sent on every run.
  if [ "$sent" -eq 1 ]; then
    cp /tmp/caddy-available.txt /tmp/caddy-available.notified
  fi
}

check_available_versions() {
  available=/tmp/caddy-available.txt
  : >"$available"

  case "${CADDY_VERSION:-latest}" in
    ""|latest) ;;
    *)
      pinned="$(normalize_version "$CADDY_VERSION")"
      case "$pinned" in
        v[0-9]*.[0-9]*)
          latest="$(latest_version github.com/caddyserver/caddy/v2)"
          if [ -z "$latest" ]; then
            log "Auto-update: could not resolve the latest Caddy version"
          elif is_version_newer "$latest" "$pinned"; then
            printf 'Caddy: pinned %s, latest %s\n' "$pinned" "$latest" >>"$available"
          fi
          ;;
        *)
          log "Auto-update: cannot compare Caddy version '${pinned}'; skipping"
          ;;
      esac
      ;;
  esac

  for module in $(printf '%s' "${CADDY_MODULES:-}" | tr ',' ' '); do
    case "$module" in
      *=*) continue ;;
      *@*) ;;
      *) continue ;;
    esac
    path="${module%@*}"
    pinned="${module##*@}"
    case "$pinned" in
      v[0-9]*.[0-9]*) ;;
      *) continue ;;
    esac
    latest="$(latest_version "$path")"
    if [ -z "$latest" ]; then
      log "Auto-update: could not resolve the latest version of ${path}"
    elif is_version_newer "$latest" "$pinned"; then
      printf '%s: pinned %s, latest %s\n' "$path" "$pinned" "$latest" >>"$available"
    fi
  done

  if [ ! -s "$available" ]; then
    log "Auto-update: pinned versions are up to date"
    rm -f /tmp/caddy-available.notified
    return 0
  fi

  if cmp -s "$available" /tmp/caddy-available.notified 2>/dev/null; then
    log "Auto-update: available updates were already reported"
    return 0
  fi

  log "Auto-update: update(s) available; notifying"
  notify_available "$(cat "$available")"
}

# ---------------------------------------------------------------------------

if [ "$AUTO_UPDATE" != "1" ]; then
  log "Auto-update: checking pinned versions for newer releases"
  check_available_versions
  exit 0
fi

log "Auto-update: checking for a newer build"
if ! build_caddy /usr/bin/caddy.next >/tmp/caddy-update-build.log 2>&1; then
  log "Auto-update: build failed; keeping current binary (log: /tmp/caddy-update-build.log)"
  rm -f /usr/bin/caddy.next
  notify_failure
  exit 0
fi

# The build works again, so a later failure of this configuration is news
# again rather than a repeat.
rm -f /tmp/caddy-failure.notified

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
