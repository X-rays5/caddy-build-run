# syntax=docker/dockerfile:1

# Runtime build image: xcaddy and the Go toolchain are baked in, but Caddy
# itself is compiled when the container starts, from CADDY_VERSION /
# CADDY_MODULES. One image can therefore produce any version/module
# combination without rebuilding the image.
#
# The final image is distroless (Debian 13/trixie): no package manager, no
# shell from a distro, no utilities that the runtime build does not need.
# Because Caddy is compiled at runtime, the Go toolchain, xcaddy, git and a few
# small tools still have to be present. They are copied from a Debian 13
# builder together with their shared libraries, and Debian's static BusyBox
# supplies the POSIX shell, core utilities and crond used by the entrypoint and
# the update job.
FROM golang:trixie AS builder

# Versions of the tools installed in the image (usually "latest").
ARG XCADDY_VERSION=latest

# xcaddy itself is linked statically; Caddy is also built with CGO disabled,
# so the final image needs no C compiler.
ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=auto \
    GOBIN=/usr/local/bin

RUN go install "github.com/caddyserver/xcaddy/cmd/xcaddy@${XCADDY_VERSION}"

# Debian 13 packages, matching the distroless base. git resolves branches and
# commits; libcap provides setcap (xcaddy uses it so the binary can bind
# 80/443); mailcap is used by Caddy for MIME type detection; msmtp sends
# update mail; curl reads the Go module proxy and posts Discord notifications;
# util-linux provides flock for the update lock; busybox-static supplies sh,
# the core utilities and crond.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        busybox-static \
        ca-certificates \
        curl \
        git \
        libcap2-bin \
        mailcap \
        msmtp \
        tzdata \
        util-linux \
    && rm -rf /var/lib/apt/lists/*

# Assemble a root filesystem for the distroless stage. The final image has no
# shell, so directories, symlinks and permissions are created here. Shared
# libraries are collected from ldd output so the copied binaries keep working
# on the distroless base.
RUN set -eux; \
    rootfs=/rootfs; \
    mkdir -p \
        "$rootfs/usr/local/bin" \
        "$rootfs/usr/bin" \
        "$rootfs/usr/sbin" \
        "$rootfs/usr/lib/git-core" \
        "$rootfs/usr/share/git-core" \
        "$rootfs/usr/share/zoneinfo" \
        "$rootfs/etc" \
        "$rootfs/tmp" \
        "$rootfs/root" \
        "$rootfs/config/caddy" \
        "$rootfs/data/caddy" \
        "$rootfs/etc/caddy" \
        "$rootfs/usr/share/caddy" \
        "$rootfs/srv" \
        "$rootfs/go" \
        "$rootfs/var/spool/cron/crontabs"; \
    chmod 1777 "$rootfs/tmp"; \
    chmod 1777 "$rootfs/config/caddy" "$rootfs/data/caddy"; \
    cp -a /usr/local/go "$rootfs/usr/local/go"; \
    cp -a /usr/local/bin/xcaddy "$rootfs/usr/local/bin/xcaddy"; \
    cp -a /usr/bin/busybox "$rootfs/usr/bin/busybox"; \
    cp -a /usr/bin/flock "$rootfs/usr/bin/flock"; \
    cp -a /usr/bin/git "$rootfs/usr/bin/git"; \
    cp -a /usr/lib/git-core/. "$rootfs/usr/lib/git-core/"; \
    cp -a /usr/share/git-core/. "$rootfs/usr/share/git-core/"; \
    cp -a /usr/bin/curl "$rootfs/usr/bin/curl"; \
    cp -a /usr/bin/msmtp "$rootfs/usr/bin/msmtp"; \
    cp -a /usr/sbin/setcap /usr/sbin/getcap "$rootfs/usr/sbin/"; \
    cp -a /etc/mailcap "$rootfs/etc/mailcap"; \
    cp -a /usr/share/zoneinfo/. "$rootfs/usr/share/zoneinfo/"; \
    for binary in \
        "$rootfs/usr/bin/flock" \
        "$rootfs/usr/bin/git" \
        "$rootfs/usr/bin/curl" \
        "$rootfs/usr/bin/msmtp" \
        "$rootfs/usr/sbin/setcap" \
        "$rootfs/usr/sbin/getcap" \
        "$rootfs"/usr/lib/git-core/*; do \
      [ -f "$binary" ] || continue; \
      head -c 4 "$binary" | grep -q ELF || continue; \
      ldd "$binary" 2>/dev/null \
        | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^\//) print $i }' \
        | sort -u \
        | while IFS= read -r lib; do \
            case "$lib" in \
              /bin/*)  dest="$rootfs/usr/bin/${lib#/bin/}" ;; \
              /sbin/*) dest="$rootfs/usr/sbin/${lib#/sbin/}" ;; \
              /lib/*)  dest="$rootfs/usr/lib/${lib#/lib/}" ;; \
              /lib64/*) dest="$rootfs/usr/lib64/${lib#/lib64/}" ;; \
              *)       dest="$rootfs$lib" ;; \
            esac; \
            mkdir -p "$(dirname "$dest")"; \
            cp -aL "$lib" "$dest"; \
          done; \
    done; \
    for applet in \
        '[' ash awk cat chmod cmp cp crond cut date dirname env grep head \
        hostname id ls mkdir mv pidof printf rm sed sh sleep sort tail test \
        tr; do \
      /usr/bin/busybox --list | grep -qxF -- "$applet" \
        || { echo "BusyBox applet missing: $applet" >&2; exit 1; }; \
      ln -sf /usr/bin/busybox "$rootfs/usr/bin/$applet"; \
    done

FROM gcr.io/distroless/base-debian13

# Same runtime settings as before. HOME and the Go caches live under /go and
# /root, which the container user (root) owns. SSL_CERT_FILE comes from the
# distroless base.
ENV CGO_ENABLED=0 \
    GOTOOLCHAIN=auto \
    GOBIN=/usr/local/bin \
    XCADDY_SETCAP=1 \
    XDG_CONFIG_HOME=/config \
    XDG_DATA_HOME=/data \
    GOPATH=/go \
    GOCACHE=/go/cache \
    GOMODCACHE=/go/pkg/mod \
    HOME=/root \
    PATH=/usr/local/go/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

# Toolchain, tools and the prepared directory layout from the builder.
COPY --from=builder /rootfs/ /

COPY --chmod=755 scripts/docker-entrypoint.sh scripts/caddy-lib.sh scripts/caddy-update.sh /usr/local/bin/
COPY examples/Caddyfile /etc/caddy/Caddyfile

EXPOSE 80 443 443/udp 2019

WORKDIR /srv

# The entrypoint compiles Caddy to /usr/bin/caddy, then execs the given
# command. With no command it runs Caddy against CADDY_CONFIG (default
# /etc/caddy/Caddyfile) using CADDY_ADAPTER (default caddyfile; empty = native
# JSON config). There is deliberately no CMD so those env vars can apply.
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
