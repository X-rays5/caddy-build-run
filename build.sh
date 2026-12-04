#!/usr/bin/env bash
# Build the runtime-builder image. Caddy itself is NOT compiled here: the
# container builds it on start from CADDY_VERSION / CADDY_MODULES.
# Any extra arguments are passed straight to `docker build`.
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

IMAGE="${IMAGE:-caddy-custom:local}"

exec docker build \
  --build-arg "XCADDY_VERSION=${XCADDY_VERSION:-latest}" \
  -t "${IMAGE}" \
  "$@" \
  .
