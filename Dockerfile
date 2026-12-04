# syntax=docker/dockerfile:1

# Runtime build image: xcaddy and the Go toolchain are baked in, but Caddy
# itself is compiled when the container starts, from CADDY_VERSION /
# CADDY_MODULES. One image can therefore produce any version/module
# combination without rebuilding the image.
FROM golang:alpine

# Version of xcaddy installed in the image (usually "latest").
ARG XCADDY_VERSION=latest

ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=auto \
    GOBIN=/usr/local/bin \
    XCADDY_SETCAP=1 \
    XDG_CONFIG_HOME=/config \
    XDG_DATA_HOME=/data \
    GOCACHE=/go/cache \
    GOMODCACHE=/go/pkg/mod

# git is needed to resolve branches/commits; libcap provides setcap (xcaddy
# uses it so the binary can bind ports 80/443 as a non-root user); mailcap is
# used by Caddy for MIME type detection; msmtp sends update mail and curl
# posts Discord webhook notifications.
RUN apk add --no-cache ca-certificates curl git libcap mailcap msmtp

RUN go install "github.com/caddyserver/xcaddy/cmd/xcaddy@${XCADDY_VERSION}"

# Same file locations as the official Caddy image.
RUN mkdir -p /config/caddy /data/caddy /etc/caddy /usr/share/caddy \
    && chmod 1777 /config/caddy /data/caddy

COPY scripts/docker-entrypoint.sh scripts/caddy-lib.sh scripts/caddy-update.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/docker-entrypoint.sh /usr/local/bin/caddy-update.sh

COPY examples/Caddyfile /etc/caddy/Caddyfile

EXPOSE 80 443 443/udp 2019

WORKDIR /srv

# The entrypoint compiles Caddy into /usr/bin/caddy, then execs the given
# command. With no command it runs Caddy against CADDY_CONFIG (default
# /etc/caddy/Caddyfile) using CADDY_ADAPTER (default caddyfile; empty = native
# JSON config). There is deliberately no CMD so those env vars can apply.
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
