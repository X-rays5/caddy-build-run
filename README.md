# Caddy runtime-builder image

One image that compiles Caddy **when the container starts**, using
[xcaddy](https://github.com/caddyserver/xcaddy). The image contains the Go
toolchain and xcaddy; the entrypoint reads `CADDY_VERSION` and `CADDY_MODULES`
from the environment, builds `/usr/bin/caddy`, then runs the container command.
The final image is [distroless](https://github.com/GoogleContainerTools/distroless)
(Debian 13, trixie): no package manager and no distro shell, only the toolchain
and utilities the runtime build and Caddy itself need.

Because the build happens at run time, the same image can produce any
version/module combination without being rebuilt. For auto versions
(`latest`/unpinned), an optional cron-driven background job rebuilds Caddy
and gracefully restarts it when a newer build appears.

## Repository layout

- `Dockerfile`, `build.sh` — the image definition and its build helper.
- `scripts/` — `docker-entrypoint.sh`, the shared `caddy-lib.sh`, and
  `caddy-update.sh` (the cron job). These are installed into the image; they
  run there, not from the repository.
- `examples/` — a sample `Caddyfile` (also baked into the image as the default
  config) and a sample JSON config.
- `docker-compose.yml`, `.env.example` — local Compose setup.
- `.github/workflows/` — image publishing and the xcaddy release watcher.

## Environment variables

| Variable         | When read       | Default  | Meaning |
|------------------|-----------------|----------|---------|
| `CADDY_VERSION`  | container start | `latest` | Caddy version: `2.11.9`, `v2.11.9`, a branch, a commit SHA, or `latest`. |
| `CADDY_MODULES`  | container start | (empty)  | Extra modules, whitespace- or comma-separated. Pin with `@version`: `github.com/caddy-dns/cloudflare@v0.2.1`. Version is optional (`github.com/mholt/caddy-l4` = latest). |
| `CADDY_CONFIG`   | container start | `/etc/caddy/Caddyfile` | Config file passed to the default `caddy run` command. |
| `CADDY_ADAPTER`  | container start | `caddyfile` | Config adapter for that file. Set to an empty string to use Caddy's native JSON config (no `--adapter` flag is passed). |
| `CADDY_AUTO_UPDATE` | container start | `auto` | Background updater: `auto` rebuilds only when an auto version is in use, `1` always, `0` never. Pinned versions are still checked for newer releases when notifications are configured (see below). |
| `CADDY_AUTO_UPDATE_CRON` | container start | `17 3 * * *` | Standard 5-field cron expression for the update check (container time, UTC by default). |
| `SMTP_HOST`, `SMTP_TO` | container start | (empty) | Mail notifications for completed rebuilds and available updates. Both must be set to enable (see below). |
| `SMTP_PORT`, `SMTP_TLS` | container start | derived | SMTP port and security: `starttls` (default, port 587), `smtps` (implicit TLS, 465), or `none` (plaintext, 25). |
| `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_FROM` | container start | (empty) | SMTP auth and sender. `SMTP_FROM` defaults to `SMTP_USER`, then `caddy@<hostname>`. |
| `DISCORD_WEBHOOK_URL` | container start | (empty) | Discord channel webhook for completed rebuilds and available updates (see below). Treated as a secret and never logged. |
| `XCADDY_VERSION` | image build     | `latest` | xcaddy version baked into the image (via `docker build --build-arg`). |
| `IMAGE`          | `build.sh`      | `caddy-custom:local` | Tag applied to the image. |

## Build the image

```bash
./build.sh
# or
docker build -t caddy-custom:local .
```

The image build installs the Go toolchain, xcaddy, git, libcap, msmtp, curl and
util-linux in a Debian 13 (trixie) builder, then copies them with their shared
libraries onto the distroless base along with Debian's static BusyBox (shell,
core utilities and crond). No Caddy source is compiled at this point.

## Run a custom build

```bash
docker run --rm -p 80:80 \
  -e CADDY_VERSION=2.11.9 \
  -e CADDY_MODULES="github.com/caddy-dns/cloudflare@v0.2.1 github.com/mholt/caddy-l4" \
  -v "$PWD/examples/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -v caddy_go_cache:/go \
  caddy-custom:local
```

On start you will see the requested version/modules in the log followed by the
xcaddy compile output; then Caddy runs with the mounted Caddyfile.

Inspect what was compiled without serving:

```bash
docker run --rm \
  -e CADDY_VERSION=v2.11.9 \
  -e CADDY_MODULES="github.com/mholt/caddy-l4" \
  caddy-custom:local caddy list-modules
```

The entrypoint execs the command you pass, so `caddy version`,
`caddy list-modules`, `sh`, etc. all work as the container command. With no
command it runs:

```
caddy run --config "$CADDY_CONFIG" --adapter "$CADDY_ADAPTER"
```

## JSON config or a custom adapter

`CADDY_CONFIG` defaults to `/etc/caddy/Caddyfile` and `CADDY_ADAPTER` to
`caddyfile`. To use Caddy's native JSON config, point `CADDY_CONFIG` at the
JSON file and set `CADDY_ADAPTER` to an empty string — no `--adapter` flag is
passed in that case:

```bash
docker run --rm -p 80:80 \
  -e CADDY_VERSION=2.11.9 \
  -e CADDY_CONFIG=/etc/caddy/caddy.json \
  -e CADDY_ADAPTER= \
  -v "$PWD/examples/caddy.json:/etc/caddy/caddy.json:ro" \
  caddy-custom:local
```

A sample `caddy.json` is included in `examples/`.

For an adapter installed as a module (for example the nginx adapter), build
the adapter in with `CADDY_MODULES` and set `CADDY_ADAPTER` to its name:

```bash
-e CADDY_MODULES="github.com/caddyserver/nginx-adapter" \
-e CADDY_ADAPTER=nginx
```

### Extract just the binary

```bash
mkdir -p out
docker run --rm -v "$PWD/out:/out" \
  -e CADDY_VERSION=2.11.9 \
  -e CADDY_MODULES="github.com/caddy-dns/cloudflare@v0.2.1" \
  caddy-custom:local \
  sh -c 'cp /usr/bin/caddy /out/caddy'
```

## Auto-update

When an **auto version** is in use — `CADDY_VERSION` is `latest`/empty, or at
least one module has no `@version` — the container installs a crontab and
starts BusyBox `crond` alongside the default `caddy run` command. On the
`CADDY_AUTO_UPDATE_CRON` schedule (default `17 3 * * *`) the job rebuilds
Caddy with the same settings, compares the new binary with the running one,
and, if they differ, atomically swaps it in and gracefully restarts Caddy
(`SIGTERM`). The container itself does not restart, so updates work without a
restart policy.

- `CADDY_AUTO_UPDATE=auto` (default) — update only when auto versions are used.
- `CADDY_AUTO_UPDATE=1` — always rebuild-check (a fully pinned build will
  report "no changes").
- `CADDY_AUTO_UPDATE=0` — disable automatic rebuilds.

With pinned versions (`CADDY_VERSION=v2.11.9` and every module at `@version`)
and mail or Discord notifications configured, the cron job runs in check-only
mode instead: it asks the Go module proxy for the latest Caddy and module
releases and sends an "update available" notification when a pinned version is
older, without rebuilding anything. Since the pins do not change on their own,
the same set of available updates is not reported twice — a new notification
goes out only when a newer release appears. This also applies when
`CADDY_AUTO_UPDATE=0`; without notifications configured nothing is scheduled.

`CADDY_AUTO_UPDATE_CRON` is a standard five-field cron expression with
minute granularity, evaluated in the container's timezone (UTC unless `TZ` is
set), e.g. `*/30 * * * *` for every 30 minutes or `17 3 * * *` for nightly.
The check output is written to the container log.

The updater only runs for the default `caddy run` command; containers started
with an explicit command (e.g. `caddy list-modules`) just run that command.
Each check needs network access and compiles in the container; with `/go`
persisted, unchanged builds reuse the Go cache but still take some seconds.

## Update notifications

Notifications cover two cases: a rebuild that actually happened, and — for
pinned versions — a newer release that is available but was not installed
(see "Update availability" below).

When auto-update is enabled, every completed rebuild — after the new binary
has been swapped in and Caddy restarted — sends a notification over each
configured channel. Checks that find no changes send nothing. If the rebuild
fails, a failure notification goes out on the same channels instead (mail
subject "Caddy update FAILED on <host>"), with the requested version, the
current running version, and the tail of the build log; the running binary
is not touched. Success notifications list the previous and new
`caddy version`, the module set, and whether the restart was confirmed.

A persistently failing build is reported once per failing version/module
combination: later cron runs with the same configuration log the failure but
do not resend it. The next successful build resets that, so a new failure —
including the same one after a fix — is reported again. This is what keeps a
broken "latest" from mailing on every check; like the availability notices,
the dedupe state lives in the container, so recreating the container can
report the current failure once more.

```bash
docker run --rm -p 80:80 \
  -e CADDY_VERSION=latest \
  -e CADDY_AUTO_UPDATE=1 \
  -e SMTP_HOST=smtp.example.com \
  -e SMTP_USER=caddy@example.com \
  -e SMTP_PASSWORD=secret \
  -e SMTP_TO=ops@example.com \
  -e DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/... \
  -v "$PWD/examples/Caddyfile:/etc/caddy/Caddyfile:ro" \
  caddy-custom:local
```

Delivery is best-effort: a failed send is logged, but does not affect the
update.

### Mail (SMTP)

Set `SMTP_HOST` and `SMTP_TO` to enable email.

- `SMTP_TLS` (default `starttls`) picks the port automatically when
  `SMTP_PORT` is unset: `starttls` → 587, `smtps` (implicit TLS) → 465,
  `none` → 25. Use `none` for a local relay or a test sink such as Mailpit.
- `SMTP_USER`/`SMTP_PASSWORD` enable authentication; omit both for relays
  that do not require it.
- `SMTP_FROM` sets the envelope/From sender (default: `SMTP_USER`, else
  `caddy@<hostname>`). `SMTP_TO` accepts a comma-separated recipient list.
- Settings are written to `/run` for the cron job; the password never appears
  in the process list.

### Discord webhook

Set `DISCORD_WEBHOOK_URL` to a Discord channel webhook URL and each completed
rebuild posts a message with the same details. The URL is treated as a
secret: it is not logged, and the copy in `/run` is readable only by root.
The post uses `curl`; on failure the log points at `/tmp/discord-error`
(which is root-readable only) instead of echoing the URL.

### Update availability (pinned versions)

A fully pinned setup does not rebuild, but it can still tell you when your pins
are stale. When `CADDY_VERSION` and every module have an explicit version and a
notification channel is configured (mail or Discord), the cron job resolves
`https://proxy.golang.org/<module>/@latest` for Caddy and each pinned module and
compares the result with the pin. If a newer release exists, it sends a
"Caddy update available on <host>" notification listing each pinned/latest pair
(mail subject `Caddy update available on <host>`, Discord with the same
details); nothing is downloaded, built, or restarted.

- Branch names, commit SHAs, and `module=replacement` entries are not
  comparable and are skipped.
- The reported set is remembered for the life of the container, so repeated
  checks do not resend the same availability message. A recreated container
  reports once again.
- Once you bump the pins in the environment, the next check reports nothing
  (or only whatever is still new), and no rebuild happens unless you restart
  the container, which always rebuilds from the current environment.

## Docker Compose

```bash
cp .env.example .env    # edit CADDY_VERSION / CADDY_MODULES
docker compose up -d
```

Environment variables are read at container start, so changing `.env` and
running `docker compose up -d` recreates the container and rebuilds Caddy with
the new combination. `--build` is only needed when changing the image itself
(e.g. `XCADDY_VERSION`). For JSON, set `CADDY_CONFIG=/etc/caddy/caddy.json` and
`CADDY_ADAPTER=` (empty) in `.env`; Compose's `${CADDY_ADAPTER-caddyfile}`
default preserves the explicit empty value.

The compose file persists `/go` in a named volume so Go module and build
caches survive restarts; repeat starts with the same combination are much
faster.

## Module syntax

Each entry becomes one `xcaddy build --with <entry>`:

- `github.com/caddy-dns/cloudflare` — latest version
- `github.com/caddy-dns/cloudflare@v0.2.1` — pinned tag, branch, or commit
- `github.com/example/module=../local/module` — local replacement

Commas or whitespace both separate entries:

```bash
CADDY_MODULES="github.com/caddy-dns/cloudflare@v0.2.1,github.com/mholt/caddy-l4@v0.2.0"
```

## Notes

- Every start compiles Caddy. The first build for a combination needs network
  access to download modules; later builds reuse the Go cache if `/go` is
  persisted. Expect the initial start to take a few minutes.
- `GOTOOLCHAIN=auto` is set, so a Caddy version needing a newer Go than the
  image provides downloads the right toolchain automatically. The reverse is
  not automatic: the image ships the current Go, and very old Caddy releases
  may not build or run with it (for example v2.9.1 panics at startup with
  Go 1.27). Pin a release that supports the image's toolchain.
- The final image is distroless (Debian 13, trixie): no package manager and no
  distro shell. Debian's static BusyBox supplies `/bin/sh`, the core utilities
  used by the entrypoint and update job, and `crond`; `flock` comes from
  util-linux, and the Go toolchain, xcaddy, git, curl, msmtp and setcap are
  copied from a Debian 13 builder with their shared libraries. Only the
  BusyBox applets the scripts need are linked; others, such as `ps` or `wc`,
  are not available as standalone commands (BusyBox's shell can still run
  them). `docker exec ... sh` still works.
- The container runs as root by default, which is required for `setcap`.
  xcaddy applies `cap_net_bind_service` so the binary can bind 80/443 even if
  you later run Caddy as a non-root user.
- The build writes to `/usr/bin` inside the container, so `--read-only`
  containers are not supported.

## Publishing (GitHub Actions)

`.github/workflows/publish.yml` publishes the image to GHCR with tags
`latest`, `nightly`, `nightly-<date>`, `sha-<sha>` and the git tag name. It
runs:

- nightly at 03:17 UTC (picks up new xcaddy/base image),
- on pushes to `main`/`master`,
- on `v*` tag pushes,
- manually via `workflow_dispatch` (optionally pinning `XCADDY_VERSION`).

Each architecture is built natively on its own runner (`ubuntu-latest` for
amd64, `ubuntu-24.04-arm` for arm64) and pushed by digest; a final job
assembles the multi-arch manifest with `docker buildx imagetools create`, so
no QEMU emulation is involved.

Since version/module selection is a runtime concern, the published image is
generic; use `-e CADDY_VERSION=... -e CADDY_MODULES=...` when running it.

`.github/workflows/xcaddy-update.yml` additionally checks the Go module proxy
daily for a new [xcaddy](https://github.com/caddyserver/xcaddy) release. When
one appears it builds the image with that exact xcaddy version, smoke-tests
the container natively on both architectures (Caddy serves, the updater's
crond runs, msmtp/curl are available), and only then publishes the
multi-arch manifest, tagging the result `latest`, `xcaddy-<version>` and
`sha-<sha>`, plus partial-version aliases: `v0.4.7` also publishes
`xcaddy-v0` and `xcaddy-v0.4`. The aliases move to each new release; if an
alias already exists it is simply replaced. A version that was already
published as an `xcaddy-<version>` tag is skipped, so it only acts when xcaddy
actually changes; in that case a cheap retag job still points the aliases at
the existing manifest, so they are created even when the alias scheme is newer
than the release. `workflow_dispatch` has a `force` option to rebuild anyway.
