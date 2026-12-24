# Production deployment with docker-compose

[← Back to README](../README.md)

This is the full version of the [Self-host in 5 minutes](../README.md#-self-host-in-5-minutes) path in the README: the same docker-compose stack, plus the reverse proxy, updates, source builds, email deliverability and backups.

## Quick start

The stack is defined in the provided `docker-compose.prod.yaml`.

A prebuilt multi-arch image (`linux/amd64` and `linux/arm64`) is published to `ghcr.io/giovantenne/lastsignal`. The `latest` tag always points at the most recent release (also available as `X.Y.Z` and `X.Y`), while `edge` tracks every push to `master`. `docker-compose.prod.yaml` references `latest`, so the command below pulls the prebuilt image; add `--build` to build locally from source instead (see [Building from source](#building-from-source--other-architectures)).

```bash
# Copy and configure environment
cp .env.production.example .env.production
# Edit .env.production with your values (you can ignore KAMAL_* variables)
# Generate the two secrets without a Rails install:
#   openssl rand -hex 32   # RAILS_MASTER_KEY
#   openssl rand -hex 64   # SECRET_KEY_BASE

# Start the stack
docker compose -f docker-compose.prod.yaml --env-file .env.production up -d

# Wait until it is up (the container prepares the databases on first start)
curl -fsS --retry 30 --retry-delay 2 --retry-all-errors http://YOUR_SERVER/up

# View logs
docker compose -f docker-compose.prod.yaml logs -f
```

Health check: `http://YOUR_SERVER/up` (or `https://YOUR_DOMAIN/up` once the reverse proxy is in place).

## Reverse Proxy (SSL/TLS)

For production, place a reverse proxy (nginx, Caddy, Traefik) in front of the app to handle HTTPS. Example with Caddy:

```
yourdomain.com {
    reverse_proxy localhost:80
}
```

Caddy automatically provisions Let's Encrypt certificates.

## Logs and access links

Every link LastSignal sends by email (login, check-in, invite, key update, delivery, trusted contact) carries a secret token in its URL path. The app keeps those tokens out of its own logs: request lines show `[FILTERED]` in their place, also when the link is opened with repeated slashes; a request for such a link that the app refuses (another HTTP method, extra path segments, characters that do not decode) is logged as an error without its message, which would quote the path; mail jobs are logged without their arguments; and the built-in proxy's request log is off.

Two things remain yours to watch:

- **Your reverse proxy.** nginx, Caddy, Traefik and kamal-proxy can all log full request paths, so their access logs hold the token of every link that is opened. If you ship or share those logs, redact the path or turn access logging off for the app. The `Referer` field of the same logs does not need it: the app answers every request under these links with `Referrer-Policy: strict-origin`, so what such a page goes on to request (stylesheets, scripts, the form it submits) names only your site's address there, not the link.
- **`RAILS_LOG_LEVEL=debug`.** At debug level Rails logs every email it sends, links included. Use it only while troubleshooting, and don't paste those logs in a public issue.

Set `LOG_REQUESTS=true` in the container environment if you want the built-in proxy's request log back.

## Updating

With the prebuilt image, pull the new tag and recreate the container:

```bash
docker compose -f docker-compose.prod.yaml --env-file .env.production pull
docker compose -f docker-compose.prod.yaml --env-file .env.production up -d
```

Keep `--env-file .env.production` on every `up`: without it the container is recreated with empty settings.

If you build from source instead:

```bash
git pull
docker compose -f docker-compose.prod.yaml --env-file .env.production up -d --build
```

The container entrypoint (`bin/docker-entrypoint`) runs `bin/rails db:prepare` every time the app server starts. It creates or migrates all three SQLite databases (primary, `cache` and `queue`), so a release's migrations are applied automatically on restart and no manual command is needed after an update. Do not run `db:prepare` by hand right after the first `up -d`: it races the entrypoint on a fresh volume.

### Updating to 1.2

Version 1.2 seals message keys with a hybrid key (X25519 + ML-KEM-768) instead of X25519 alone. Nothing needs to be run by hand, but:

- **Back up the storage volume first** ([Storage Backups](#storage-backups)). Once a recipient has registered a new key (a new recipient accepting an invite is enough), an older release cannot open or edit their messages, so going back means restoring that backup or returning to 1.2. If your image tag is `latest` and something pulls it for you, pin `1.2` instead, so that an upgrade never happens without a backup.
- **Existing recipients keep their old key until they update it.** After the update, the dashboard lists them. Warn each one before you use "Ask to update key" on the recipients page: tell them the address of your LastSignal site, that the email leads to a page there which asks for their passphrase, and that it happens once. Earlier emails told them LastSignal never asks for the passphrase by email, and a phishing email can imitate this one. They need the passphrase they already have; it does not change.
- **Backups taken before a recipient updated still contain their old envelopes.** Delete the ones you no longer need once your recipients have updated.

Details are in [Encryption format](encryption.md).

## Building from source / other architectures

The published image is built for `linux/amd64` and `linux/arm64`, so x86-64 servers, Raspberry Pi 4/5 with a 64-bit OS and Apple Silicon hosts all pull a native image with plain `up -d`. On other architectures, or if you want to run a patched checkout, build the image locally from the repo's `Dockerfile` by adding `--build`:

```bash
docker compose -f docker-compose.prod.yaml --env-file .env.production up -d --build
```

`docker-compose.prod.yaml` declares both `image:` and `build: .`, so plain `up -d` pulls the prebuilt image (building from source only if the pull fails), while `up -d --build` always builds from the current checkout. Everything else in this guide is the same for both.

To run a tag other than `latest`, set `LASTSIGNAL_IMAGE_TAG` in `.env.production` or in the shell; for example `LASTSIGNAL_IMAGE_TAG=edge` runs the current `master` build:

```bash
LASTSIGNAL_IMAGE_TAG=edge docker compose -f docker-compose.prod.yaml --env-file .env.production up -d
```

## Email Deliverability Checklist

Email delivery is mission-critical for LastSignal. If your SMTP setup is misconfigured, messages may never arrive.

Most transactional email providers (such as Postmark, SendGrid, or similar services) guide you through this process and provide the required DNS records and configuration details.

- **SPF**: authorize your SMTP provider to send on your domain
- **DKIM**: enable DKIM signing and add the DNS record
- **DMARC**: start with `p=none`, then tighten to `quarantine` or `reject`
- **From address**: use a domain you control (matches `SMTP_FROM_EMAIL`)

## Storage Backups

The default deployment stores the SQLite database and Active Storage files in the Docker volume `lastsignal_storage`. Back it up regularly.

Backup:

```bash
docker run --rm -v lastsignal_storage:/data -v "$PWD":/backup alpine \
  sh -c "cd /data && tar -czf /backup/lastsignal_storage.tgz ."
```

Restore:

```bash
docker run --rm -v lastsignal_storage:/data -v "$PWD":/backup alpine \
  sh -c "cd /data && tar -xzf /backup/lastsignal_storage.tgz"
```
