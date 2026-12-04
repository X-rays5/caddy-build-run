# Shared helpers for docker-entrypoint.sh and caddy-update.sh.
# Sourced, not executed.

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

# build_caddy <output-path>: compile Caddy with CADDY_VERSION / CADDY_MODULES.
build_caddy() {
  output="$1"
  version="$(normalize_version "${CADDY_VERSION:-latest}")"
  modules="${CADDY_MODULES:-}"

  set --
  if [ -n "$version" ]; then
    set -- "$version"
  fi
  # Expand the whitespace/comma separated module list into --with flags.
  for module in $(printf '%s' "$modules" | tr ',' ' '); do
    set -- "$@" --with "$module"
  done

  xcaddy build --output "$output" "$@"
}
