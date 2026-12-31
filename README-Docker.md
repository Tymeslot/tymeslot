# Tymeslot - Docker Deployment Guide

**Enterprise-grade meeting scheduling platform built with Elixir/Phoenix LiveView**

> For a comprehensive overview of Tymeslot's features and capabilities, see the [Core README](README.md).

## Overview

Deploy Tymeslot using Docker with an embedded PostgreSQL database. This provides:

- **Single container** with embedded PostgreSQL
- **Volume persistence** for data and uploads
- **Easy deployment** on any Docker-compatible platform

---

## System Requirements

- **Docker** (version 20.10+ recommended)
- **500MB RAM** minimum (1GB recommended)
- **Domain name** (optional, for production use)

---

## Quick start

There are two ways to run Tymeslot, and both start a single self-contained container with PostgreSQL embedded:

- **Option A — prebuilt image:** the fastest way to get going.
- **Option B — build from source:** use Docker Compose to build and pin your own image.

> 📖 For the complete, always-current configuration reference — every environment variable, plus SMTP, Postmark, OAuth/OIDC, reverse proxy, and backups — see the online docs at **<https://tymeslot.app/docs>**. This README is the self-contained quick path; the sections below link to the matching online articles.

### Option A — Run the prebuilt image (fastest)

Pull and run the published image directly:

```bash
docker run -d \
  --name tymeslot \
  --restart unless-stopped \
  -p 4000:4000 \
  -e PHX_HOST=localhost \
  -e EMAIL_ADAPTER=smtp \
  -e EMAIL_FROM_NAME="Tymeslot" \
  -e EMAIL_FROM_ADDRESS="noreply@yourdomain.com" \
  -e SMTP_HOST="smtp.example.com" \
  -e SMTP_PORT=587 \
  -e SMTP_USERNAME="your-smtp-username" \
  -e SMTP_PASSWORD="your-smtp-password" \
  -v tymeslot_data:/app/data \
  -v tymeslot_pg:/var/lib/postgresql/data \
  luka1thb/tymeslot:latest
```

`--restart unless-stopped` starts the container again after a crash or a reboot of the host, unless you stopped it yourself. A container you started without it stays down; see [Updating a `docker run` install](#updating-a-docker-run-install) to turn it on.

On a server reachable from the internet, put a reverse proxy in front and publish the port on the loopback address only, with `-p 127.0.0.1:4000:4000`: see [Publishing the port safely](#publishing-the-port-safely).

A long `-e` list gets unwieldy. Compose reads a `.env` next to it (see below), and `docker run` has two alternatives: `--env-file ./my-env` on the host, or a `.env` file inside the `/app/data` volume, which the app reads at boot and which survives image updates because the volume does. Values passed with `-e` or `--env-file` win over that file, so it works as the defaults layer under one-off overrides. Five keys are the exception and are ignored in that file with a warning at boot: `POSTGRES_USER`, `POSTGRES_DB`, `DATABASE_URL`, `DATABASE_HOST` and `DATABASE_PORT`. They decide which database the container uses and which role the embedded cluster is created with, so they are container settings (`-e`, `--env-file` or Compose), and earlier releases never read them from that file, so a stale copy left there would otherwise point an upgraded install at an empty database or an unreachable host. `POSTGRES_PASSWORD` is honoured, and the embedded cluster's role is brought in line with it on every start. Copy [`.env.example`](.env.example) as your starting point; it documents every variable.

You do not need to generate any secrets. On its first start the container creates a `SECRET_KEY_BASE` (signs sessions) and a `DATA_ENCRYPTION_KEY` (encrypts stored credentials) and keeps them on the `tymeslot_data` volume, in `/app/data/.secret_key_base` and `/app/data/.data_encryption_key`, so you can remove the container and run the same command again. Back that volume up together with the database: without the two files, stored calendar and video credentials cannot be decrypted. A value you set yourself always wins over the kept one and is not copied to the volume. To update, see [Updating a `docker run` install](#updating-a-docker-run-install).

This will pull the image automatically if it is not present locally. For a pinned version, replace `latest` with a release tag — `luka1thb/tymeslot:<VERSION>`, substituting the version number you want. The full list of published tags is on [Docker Hub](https://hub.docker.com/r/luka1thb/tymeslot/tags).

**Prefer Compose?** The repository's `docker-compose.yml` runs the same published image and needs no clone. Download it next to your `.env` and start:

```bash
curl -O https://raw.githubusercontent.com/Tymeslot/tymeslot/main/docker-compose.yml
curl -o .env https://raw.githubusercontent.com/Tymeslot/tymeslot/main/.env.example
# edit .env, then:
docker compose up -d
```

The embedded PostgreSQL listens only on `localhost` inside the container and is never exposed, so you can leave `POSTGRES_PASSWORD` unset: the container then generates a random password on first start and keeps it in `/app/data/.postgres_password`. The cluster requires that password for every TCP connection, and socket connections only for the matching OS user, so `docker exec tymeslot su - postgres -c "psql tymeslot"` is how you open a database shell. An install that predates this (it trusted every local connection and used the fixed default `tymeslot`) is moved over on its next start. Set `POSTGRES_PASSWORD` yourself when you point Tymeslot at an [external database](#using-an-external-database).

**Container hardening.** The Compose files run the container with a read-only root filesystem, every Linux capability dropped except the five the entrypoint needs to prepare the volumes before it switches to unprivileged users, and `no-new-privileges`. To get the same with `docker run`, add these flags to the command above:

```bash
  --read-only --tmpfs /tmp --tmpfs /run/postgresql \
  --security-opt no-new-privileges:true \
  --cap-drop ALL \
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETUID --cap-add SETGID \
```

With the slim image, which runs no database of its own, `--tmpfs /run/postgresql` can be left out.

> **Keep `tymeslot_pg:/var/lib/postgresql/data` as a named volume.** Swapping it for a host path (e.g. `./pgdata:/var/lib/postgresql/data`) can break first-run initialization on Docker Desktop, rootless Docker, userns-remap, or SELinux-enforcing hosts because the mount arrives with ownership the container can't change. If you need the database on a specific host path, use an [external PostgreSQL](#using-an-external-database) instead.

> ⚠️ **Email defaults to silent discard.** Without email configuration, `EMAIL_ADAPTER` defaults to `test`, which **drops every message** — password resets, booking confirmations and reminders all vanish with no error. Configure SMTP, Postmark, SendGrid, Mailgun or AhaSend (below) before going live. To try Tymeslot without email, leave the `EMAIL_*` and `SMTP_*` options out of the command above, sign up, and log in: while messages are discarded, the first account, which becomes admin, needs no verification when you sign up with an email address and a password. Accounts after it still have to follow a link from an email, so they cannot log in until email works. Whoever signs up first owns the instance, so configure email before you put the server on the public internet. See **<https://tymeslot.app/docs/email-smtp>** and **<https://tymeslot.app/docs/email-postmark>**.

### Option B — Build from source (Docker Compose)

Build the image yourself instead of pulling the published one. Docker builds
straight from the repository URL, so cloning is only necessary if you want to
modify the source.

#### 1. Get the source

**Without cloning (quickest).** Create an empty directory and put this
`compose.yaml` in it. Docker does the checkout itself as part of the build:

```yaml
services:
  tymeslot:
    build:
      # Docker clones the repository itself. The fragment after `#` selects
      # which branch or tag to build.
      context: https://github.com/Tymeslot/tymeslot.git#${TYMESLOT_VERSION:-main}
      dockerfile: Dockerfile.docker
    image: tymeslot:${TYMESLOT_VERSION:-main}
    container_name: tymeslot
    restart: unless-stopped
    ports:
      - "${PORT:-4000}:${PORT:-4000}"
    # Forward every variable from .env into the container, so SMTP, OAuth and
    # DATA_ENCRYPTION_KEY settings reach Tymeslot as well.
    env_file:
      - .env
    environment:
      DEPLOYMENT_TYPE: docker
    volumes:
      - tymeslot_data:/app/data
      - tymeslot_pg:/var/lib/postgresql/data

# Volume names are pinned with `name:` so they match the `docker run`
# quick-start above instead of being prefixed with the Compose project name.
volumes:
  tymeslot_data:
    name: tymeslot_data
  tymeslot_pg:
    name: tymeslot_pg

networks:
  default:
    name: tymeslot_network
```

`TYMESLOT_VERSION` decides what gets built. Leave it unset to track `main`, or
set it in `.env` to a release tag for a reproducible build:

```bash
TYMESLOT_VERSION=v1.4.4
```

The published tags are listed on the [releases page](https://github.com/Tymeslot/tymeslot/releases).
Building from a git URL needs BuildKit, which is the default from Docker 23.0
onwards.

**With a clone.** Take this path if you intend to modify the source, or to use
the build script and the repository's own `docker-compose.build.yml`:

```bash
git clone https://github.com/Tymeslot/tymeslot.git
cd tymeslot
```

#### 2. Configure Environment

Both paths read the same `.env` file, sitting next to your Compose file.

```bash
# Start from the environment template
cp .env.example .env                # in a clone
curl -o .env https://raw.githubusercontent.com/Tymeslot/tymeslot/main/.env.example   # without one

# Edit .env: set PHX_HOST, and generate a POSTGRES_PASSWORD only for an external
# database (openssl rand -base64 32 | tr -d '\n')
nano .env
```

**Required Configuration** (`.env` file):

```bash
# REQUIRED: Your domain (or "localhost" for testing)
PHX_HOST=localhost

# OPTIONAL: left empty, the container generates one on first start and keeps it
# on the tymeslot_data volume. At least 64 characters if you set it yourself.
SECRET_KEY_BASE=

# OPTIONAL with the embedded database, which generates a password on first
# start; REQUIRED for an external one
POSTGRES_DB=tymeslot
POSTGRES_USER=tymeslot
POSTGRES_PASSWORD=<paste_generated_password>

# OPTIONAL: Port (defaults to 4000)
PORT=4000
```

#### 3. Build and run

**Method 1 — Docker Compose (recommended, works for both paths):**

```bash
docker compose up -d --build                              # your own compose.yaml, no clone
docker compose -f docker-compose.build.yml up -d --build  # in a clone
```

In a clone, pass `-f docker-compose.build.yml` explicitly. The default
`docker-compose.yml` pulls the published image rather than building one, which
is Option A above.

Compose reads your `.env`, builds the image, and starts the container with the `tymeslot_data` and `tymeslot_pg` volumes. It reads `.env` twice over: once to fill in the `${...}` placeholders in the Compose file, and once through `env_file` to forward every variable into the container. The second part is what carries your SMTP, OAuth and `DATA_ENCRYPTION_KEY` settings through, so keep `env_file` in place if you adapt the file.

To move to a newer release later, set the new tag and rebuild:

```bash
TYMESLOT_VERSION=v1.5.0 docker compose up -d --build
```

(In a clone, `git pull` first and rebuild with
`docker compose -f docker-compose.build.yml up -d --build`; the build context is
your working tree, so `TYMESLOT_VERSION` has no effect there.)

**Method 2 — Build script (clone only):**

```bash
# Run from the repository root
./build-docker.sh
```

The script validates your `.env`, builds the image, and offers to start the container.

**Method 3 — Manual Docker commands (clone only):**

```bash
# Build image
docker build -f Dockerfile.docker -t tymeslot:local .

# Run container
source .env
docker run -d \
  --name tymeslot \
  --restart unless-stopped \
  -p ${PORT:-4000}:${PORT:-4000} \
  --env-file .env \
  -v tymeslot_data:/app/data \
  -v tymeslot_pg:/var/lib/postgresql/data \
  tymeslot:local
```

#### 4. Access Your Installation

Wait 30-60 seconds for initialization, then visit:

- **URL**: `http://localhost:4000`

For production deployment with SSL/HTTPS, configure your reverse proxy (Nginx, Caddy, Traefik, etc.) separately — see the [Reverse Proxy Setup](https://tymeslot.app/docs/reverse-proxy) guide for full Nginx and Caddy walkthroughs. With a proxy on the same host, change the port mapping to `"127.0.0.1:${PORT:-4000}:${PORT:-4000}"` so that nobody can reach the container around it: see [Publishing the port safely](#publishing-the-port-safely).

Tymeslot sends its own `Content-Security-Policy` header with its pages, so let the proxy pass it through. If your proxy adds a policy of its own to every file it serves, scripts included, its `script-src` needs `'self' 'wasm-unsafe-eval'`, or no visitor passes the ALTCHA check: the check runs WebAssembly in a web worker, which follows the policy sent with its own script file. A policy added to the pages alone does not need `'wasm-unsafe-eval'`. See [Bot Protection](https://tymeslot.app/docs/bot-protection).

### 5. Becoming an admin

The first user to register on a fresh install is automatically promoted to admin. To promote additional users (or recover if no admin exists), use the release helper from inside the container:

```bash
docker exec -it tymeslot bin/tymeslot rpc 'Tymeslot.Release.promote_admin("you@example.com")'
```

`rpc` reaches the running server over Erlang distribution, which listens on the container's loopback interface only and is protected by a cookie generated on first boot and kept in `/app/data/.erlang.cookie`. Run it from inside the container as root or the `app` user, as `docker exec` does by default. To choose the cookie yourself, set `RELEASE_COOKIE` on the container.

See [`docs/ADMIN.md`](docs/ADMIN.md) for the full guide (demote, list, recovery paths).

---

## Understanding the Deployment Scripts

Tymeslot uses two scripts for Docker deployment:

### build-docker.sh (Host Machine)

Runs on your host machine to prepare and build the Docker image.

**Responsibilities**:
- Validates `.env` file exists
- Validates required environment variables
- Checks that SECRET_KEY_BASE, if set, meets security requirements (64+ characters)
- Builds Docker image
- Optionally starts the container

**Usage**:
```bash
./build-docker.sh
```

### start-docker.sh (Container Entrypoint)

Runs automatically inside the container when it starts.

**Responsibilities**:
- Generates SECRET_KEY_BASE when it is not set, with a DATA_ENCRYPTION_KEY if there is none (first run only)
- Initializes PostgreSQL database (first run only)
- Starts PostgreSQL service
- Creates database and user
- Runs database migrations
- Starts Phoenix web server

**Note**: This script runs automatically - you never call it directly.

---

## Configuration

### Required Environment Variables

```bash
PHX_HOST=<your-domain-or-localhost>
POSTGRES_DB=tymeslot
POSTGRES_USER=tymeslot
POSTGRES_PASSWORD=<secure-password> # Generate with: openssl rand -base64 32 | tr -d '\n'
```

`SECRET_KEY_BASE` and `DATA_ENCRYPTION_KEY` are generated on first start when unset, and kept on the `tymeslot_data` volume. Set both yourself if you would rather keep them in your own configuration or secrets manager: with only `SECRET_KEY_BASE` set, no data key is generated, and credentials are encrypted with a key derived from it. Do it before the first start, because a `DATA_ENCRYPTION_KEY` must not change once it has been used ([rotating the data key](#rotating-the-data-key)).

The embedded database needs none of the three `POSTGRES_*` values: it uses `tymeslot` for the database and role, and without `POSTGRES_PASSWORD` it generates a password on first start and keeps it in `/app/data/.postgres_password`. Set them for an [external database](#using-an-external-database).

### Essential for Production

Email configuration is **required for production deployments** to enable:
- Password reset emails
- Booking confirmations and reminders
- Calendar event notifications
- User invitations

`EMAIL_ADAPTER` picks how mail leaves the container. Every option below is equally supported; the API adapters differ from SMTP mainly in reporting failures usefully and in not needing an outbound SMTP port.

Users can send booking, poll and calendar emails from their own email server once an admin turns on **Let users send booking emails from their own email server** under Admin > Email. It is off by default, and the instance must be able to reach ports 465 and 587 outbound. The optional `CUSTOM_SENDER_ENABLED` variable (`true`, `1`, `yes` or `false`, `0`, `no`, in any case) fixes the setting instead, and the admin page then shows it greyed out. Two more settings, also off by default, let them connect an account instead: **Let users send through their Google account** (`CUSTOM_SENDER_GOOGLE_ENABLED`) for Gmail and Google Workspace, once the [Google app](#google-oauth-setup) allows sending, and **Let users send through their Microsoft account** (`CUSTOM_SENDER_MICROSOFT_ENABLED`) for Outlook.com and Microsoft 365, once the [Microsoft app](#microsoft-oauth-setup-outlook-calendar--teams) does. Both need the first setting switched on, but send over HTTPS only, not through ports 465 and 587. Users manage, test and enable their identity under dashboard Profile > Email sending. Account/security messages retain the platform sender. See [Custom email senders](docs/CUSTOM_SENDER.md) for the network requirement, provider notes, credential handling and the incident runbook.

| `EMAIL_ADAPTER` | Additional variables |
|---|---|
| `smtp` | `SMTP_HOST`, `SMTP_PORT` (default 587), `SMTP_USERNAME` and `SMTP_PASSWORD` (leave both unset for a relay that needs no login), optional `SMTP_SSL`, and for a self-hosted relay `SMTP_CACERTFILE` or `SMTP_TLS_VERIFY` (see below) |
| `postmark` | `POSTMARK_API_KEY` |
| `sendgrid` | `SENDGRID_API_KEY` |
| `mailgun` | `MAILGUN_API_KEY`, `MAILGUN_DOMAIN`, optional `MAILGUN_BASE_URL` for EU accounts |
| `ahasend` | `AHASEND_API_KEY`, `AHASEND_ACCOUNT_ID` |
| `test` | none — every message is discarded |

Any provider not listed works over `smtp`; point `SMTP_HOST` at the relay it gives you. An `EMAIL_ADAPTER` value Tymeslot does not recognise stops the container at boot instead of silently discarding mail.

**Option 1: SMTP (works with every provider)**
```bash
EMAIL_ADAPTER=smtp
EMAIL_FROM_NAME="Your Company"
EMAIL_FROM_ADDRESS=noreply@yourdomain.com
SMTP_HOST=smtp.example.com
SMTP_PORT=587
SMTP_USERNAME=your-smtp-username
SMTP_PASSWORD=your-smtp-password
```

Port 587 (STARTTLS) and port 465 (implicit TLS) are both supported; any other port negotiates TLS opportunistically. A provider that serves implicit TLS on another port (2465, 8465) needs `SMTP_SSL=true`; without it the connection hangs waiting for a greeting. A relay that authorises by network rather than by login (a local Postfix, a company relay) needs no `SMTP_USERNAME` or `SMTP_PASSWORD`; set both or neither. The certificate is verified against the system trust store, which is what you want for a commercial relay but usually fails against your own mail server: Stalwart, Mailcow and Mailu all serve a self-signed certificate until you point them at Let's Encrypt.

Two variables cover that case. Prefer the first, which keeps the connection authenticated:

```bash
# Trust the CA that issued your relay's certificate (a PEM bundle you mount
# into the container).
SMTP_CACERTFILE=/app/data/smtp-ca.pem

# Last resort: accept any certificate. Mail is still encrypted, but the
# relay's identity is no longer checked, so an intercepted connection cannot
# be detected.
SMTP_TLS_VERIFY=none
```

Rarely, a firewall or proxy between the container and the relay drops a TLS 1.3 handshake because it does not look like TLS 1.2. The symptom is a connection that times out or closes during the handshake while the same relay works from other mail clients; `SMTP_TLS_MIDDLEBOX_COMPAT=true` restores the TLS 1.2 shape. Leave it off otherwise: relays that do not expect it abort every handshake, and the health check at boot says so explicitly when they do.

**Option 2: a provider API (clearer delivery errors, no SMTP port needed)**
```bash
EMAIL_ADAPTER=postmark
EMAIL_FROM_NAME="Your Company"
EMAIL_FROM_ADDRESS=noreply@yourdomain.com
POSTMARK_API_KEY=your-postmark-api-key
```

Swap in `sendgrid`, `mailgun` or `ahasend` with the variables from the table above. Whichever you choose, Tymeslot validates the credentials once at startup (without sending anything) and logs the result, so a bad key shows up in the container logs immediately rather than on the first booking.

**Development/Testing Only**: You can use `EMAIL_ADAPTER=test` to skip email configuration during development. Every email is discarded instead of being sent.

### Behind a CDN or load balancer

Tymeslot keys its per-IP rate limits (bookings, login, password reset, poll votes, live page connections) and its site-wide ban on the visitor's address. A source that sends five scanner probes (requests for `/.env`, `/wp-admin` and the like) in ten minutes, or trips three different rate limits, is refused on every page with `429 Too Many Requests` for ten minutes, twice as long with each repeat, up to an hour.

Tymeslot reads the visitor's address from `X-Forwarded-For` and `X-Real-IP` only on a connection from a loopback or private address (a reverse proxy on the same host or Docker network) or from a range in `TRUSTED_PROXIES`. A connection from a public address outside those ranges counts as coming from that address, whatever the headers say. A port published straight to the internet needs more care, because Docker can make a visitor look like a private address: see [Publishing the port safely](#publishing-the-port-safely).

Private proxy addresses in the headers are skipped automatically, but a public proxy in front of your reverse proxy, such as a CDN edge, looks like a visitor. Without `TRUSTED_PROXIES`, every visitor routed through one edge resolves to that edge's address, and they share more than its rate limits: one scanner probing your site through that edge gets the edge banned, and every real visitor behind it is refused along with the scanner. Once they open more than 600 live page connections a minute between them, further pages also load but do not respond to clicks until a retry gets through. Behind a CDN, listing its ranges is therefore required, not an optimisation.

Set `TRUSTED_PROXIES` to the proxy's published ranges so they are skipped too:

```bash
# Comma-separated IPv4/IPv6 addresses or CIDR ranges. Behind Cloudflare, list
# every range from https://www.cloudflare.com/ips/ (IPv4 and IPv6).
TRUSTED_PROXIES=173.245.48.0/20,103.21.244.0/22,2400:cb00::/32
```

- Unset or empty (the default) trusts no public range. On Railway, whose edge connects from `100.64.0.0/10`, that range is trusted automatically.
- Tymeslot refuses to start if an entry is not a valid address or range.
- List only ranges that belong to your proxy provider: anything that can connect from a listed range can name an arbitrary visitor address.

Details are in `.env.example`, next to `TRUST_PRIVATE_CLIENT_IPS`.

### Publishing the port safely

Docker does not always show the container who connected. It relays some connections to a published port through its own proxy process, and those arrive from the Docker network's gateway (`172.17.0.1` on the default bridge), a private address. This happens to IPv6 visitors when the port is published with `-p 4000:4000` and the container network has no IPv6, which is Docker's default, and to every visitor under rootless Docker's default port driver. Tymeslot cannot tell that gateway from your own reverse proxy, so it believes the `X-Forwarded-For` such a visitor sends: they can evade the rate limits by changing it, or get somebody else's address banned.

Which setting closes this depends on what visitors connect to:

- **A reverse proxy on the same host (recommended).** Publish the port on the loopback address, `-p 127.0.0.1:4000:4000` or `"127.0.0.1:${PORT:-4000}:${PORT:-4000}"` in Compose, so that only the proxy can reach it. Leave `TRUST_PRIVATE_PEERS` alone: the proxy's own connections also arrive from the gateway address.
- **A reverse proxy in a container on the same Docker network.** Remove the `ports:` entry from Tymeslot. The proxy reaches it by container name, and nobody else can.
- **The published port itself, with no proxy.** Set `TRUST_PRIVATE_PEERS=false`. Forwarded headers then count only on a connection from loopback or from a range in `TRUSTED_PROXIES`. Visitors Docker relays share the gateway's address, and so one rate-limit allowance; enabling IPv6 on the container network gives IPv6 visitors their own address back.

With `TRUST_PRIVATE_PEERS=false`, a reverse proxy on a private address has to be listed in `TRUSTED_PROXIES`, or every visitor resolves to the proxy. Never list the Docker gateway there while the port is published beyond loopback: that trusts the relayed visitors again.

### HTTP Proxy Configuration

> Full details, including whitelist domains and troubleshooting: [HTTP Proxy](https://tymeslot.app/docs/http-proxy).

If your environment requires outbound HTTP requests to go through a proxy (common in corporate/secured environments), Tymeslot supports standard proxy environment variables:

**Standard Configuration (Recommended)**
```bash
# For HTTPS requests (most external APIs)
HTTPS_PROXY=http://username:password@proxy.example.com:3128

# For HTTP requests (if different from HTTPS)
HTTP_PROXY=http://username:password@proxy.example.com:3128

# Bypass proxy for specific hosts (comma-separated)
NO_PROXY=localhost,127.0.0.1,*.internal.company.com,10.0.0.0/8
```

**Environment Variable Details:**
- `HTTPS_PROXY` / `https_proxy` - Proxy for HTTPS requests (recommended)
- `HTTP_PROXY` / `http_proxy` - Proxy for HTTP requests
- `NO_PROXY` / `no_proxy` - Comma-separated list of hosts/patterns to bypass proxy

**NO_PROXY Patterns** (matched as curl and most other tools match them, ignoring case):
- Domain: `example.com` (matches the host and every subdomain, such as `api.example.com`)
- Leading dot or wildcard: `.example.com` or `*.example.com` (the same as a bare domain)
- Port: `example.com:8443` (the port is ignored; the host is what is matched)
- IP address: `10.1.2.3`, `[::1]` (an address matches only itself; use CIDR notation for a range)
- CIDR notation: `10.0.0.0/8`, `192.168.0.0/16`
- Special: `*` (bypass proxy for all hosts)

**Example Configurations:**

Same proxy for HTTP and HTTPS:
```bash
HTTPS_PROXY=http://user:pass@proxy.company.com:3128
NO_PROXY=localhost,*.internal.company.com
```

Different proxies for HTTP and HTTPS:
```bash
HTTP_PROXY=http://user:pass@http-proxy.company.com:3128
HTTPS_PROXY=http://user:pass@https-proxy.company.com:3129
NO_PROXY=localhost,127.0.0.1,10.0.0.0/8
```

No authentication:
```bash
HTTPS_PROXY=http://proxy.company.com:8080
NO_PROXY=localhost,*.internal.company.com
```

**Checking the proxy:** once the container is running, this sends a test request through the proxy and once around it, and reports whether the proxy carried it (add `quick: true` for a faster reachability check, or `test_url: "https://…"` to test against your own endpoint):

```bash
docker exec tymeslot bin/tymeslot eval 'Tymeslot.Release.verify_proxy()'
```

The last line it prints starts with `PASSED:` or `FAILED:`, and that line is the result: the command itself exits with status 0 either way. In a script, check the line:

```bash
docker exec tymeslot bin/tymeslot eval 'Tymeslot.Release.verify_proxy()' | tail -n 1 | grep -q '^PASSED:'
```

**What Uses the Proxy:**

All outbound HTTP/HTTPS requests including:
- CalDAV calendar integrations (Nextcloud, Radicale, etc.)
- Google Calendar API
- Microsoft Outlook/Office 365 API
- Video provider APIs (Google Meet, Microsoft Teams, Zoom, Nextcloud Talk)
- Reachability tests for self-hosted meeting servers (MiroTalk, Jitsi Meet, kMeet, custom links)
- OAuth token exchanges
- All other external API calls

**Important**: If your proxy uses a whitelist-based access control, ensure the following domains are allowed:
- `www.googleapis.com` (Google Calendar, Google Meet)
- `gmail.googleapis.com` (sending email through Google accounts)
- `graph.microsoft.com` (Outlook Calendar, Microsoft Teams, sending email through Microsoft accounts)
- `login.microsoftonline.com` (OAuth)
- `oauth2.googleapis.com` (OAuth)
- Your CalDAV server domains
- `kmeet.infomaniak.com` (kMeet)
- Your own meeting server domains (MiroTalk, Jitsi Meet, Nextcloud Talk)
- Any custom video provider endpoints

### Using an External Database

Tymeslot's default image bundles PostgreSQL for a one-command start, but nothing requires you to use it. Point it at any PostgreSQL 17 or newer: another container, another host, or a managed service.

**With a connection string** (what managed providers hand you):

```bash
DATABASE_URL=postgres://user:password@db.example.com:5432/tymeslot
DATABASE_SSL=true
```

**With discrete variables:**

```bash
DATABASE_HOST=db.example.com
DATABASE_PORT=5432
POSTGRES_DB=tymeslot
POSTGRES_USER=tymeslot
POSTGRES_PASSWORD=your_db_password
DATABASE_SSL=true
```

`DATABASE_URL` wins where the two overlap, so there is no need to set both.

**Important**: When using an external database:
- The database and user must already exist; Tymeslot creates neither.
- The database must accept connections from your container's network, and firewall rules must allow it.
- Migrations run automatically on every start, so the user needs schema privileges on that database.

**TLS.** Set `DATABASE_SSL=true` for managed databases. It verifies the server certificate and hostname against the system trust store. If your provider uses a private CA, download its bundle onto the `/app/data` volume and set `DATABASE_SSL_CACERT_FILE=/app/data/your-ca.pem`. For a self-signed certificate on a network you already trust, `DATABASE_SSL=verify-none` encrypts the connection without verifying it. Omit the variable entirely for a database on the same host or a private Docker network.

An `sslmode` query parameter in `DATABASE_URL` (as issued by most managed providers) is honoured when `DATABASE_SSL` is unset: `require` encrypts without verification, matching its libpq meaning, while `verify-ca` and `verify-full` verify the certificate like `DATABASE_SSL=true`. An explicit `DATABASE_SSL` always wins over the URL parameter.

**Detection.** The container switches to external mode when `DATABASE_URL` names a remote host, or when `DATABASE_HOST` is anything other than `localhost`/`127.0.0.1`. In external mode it never initialises or starts the bundled PostgreSQL.

A `DATABASE_URL` pointing at `localhost`, `127.0.0.1` or `::1` is treated as the bundled database on images that ship one: the container logs a warning, ignores the variable, and connects with the discrete `POSTGRES_*` credentials the bundled cluster is created with. The slim image bundles no server, so there a local URL is honoured as given and expected to reach a PostgreSQL you run yourself.

**Upgrading from 1.4.4 or earlier.** Those releases ignored `DATABASE_URL` on this image and always used the bundled PostgreSQL. If you have a `DATABASE_URL` left over from another deployment and want to keep using the bundled database, remove it before upgrading, or confirm it points at `localhost` so the guard above applies. A `DATABASE_URL` naming a remote host now takes effect and the bundled PostgreSQL is left unused.

### Running PostgreSQL as its own container

If you would rather keep the database separate, for independent backups, an existing backup routine, or plain separation of concerns, use the dedicated Compose file:

```bash
cp .env.example .env
# fill in PHX_HOST and POSTGRES_PASSWORD
docker compose -f docker-compose.with-postgres.yml up -d
```

This runs two containers: `tymeslot` (using the slim image described below) and `tymeslot-postgres` (`postgres:17-alpine`), with the app waiting on the database's health check before it starts. The database lives in its own `tymeslot_pgdata` volume, so `docker exec tymeslot-postgres pg_dump …` is all a backup takes.

To use a database you already run elsewhere, delete the `postgres` service and the `depends_on` block from that file and set `DATABASE_URL` in your `.env`.

That file pulls the published slim image. To run one you built yourself, build the slim target from a clone and point `TYMESLOT_IMAGE` at it:

```bash
docker build -f Dockerfile.docker --target release-slim -t tymeslot:local-slim .
echo 'TYMESLOT_IMAGE=tymeslot:local-slim' >> .env
docker compose -f docker-compose.with-postgres.yml up -d
```

### The slim image

`luka1thb/tymeslot:slim` (and `luka1thb/tymeslot:X.Y.Z-slim`) is the same application without the bundled PostgreSQL server: 1.05 GB against 1.22 GB, so roughly 170 MB smaller. It requires an external database and exits immediately with instructions if none is configured. Keep the `/app/data` volume all the same: it holds uploads, and the secrets the container generates unless you set your own.

```bash
docker run -d --name tymeslot \
  --restart unless-stopped \
  -p 4000:4000 \
  -e PHX_HOST=tymeslot.example.com \
  -e DATABASE_URL=postgres://user:password@db.example.com:5432/tymeslot \
  -e DATABASE_SSL=true \
  -v tymeslot_data:/app/data \
  luka1thb/tymeslot:slim
```

**Migrating from the bundled database to an external one:**

```bash
# 1. Dump from the running container's embedded database
docker exec tymeslot su - postgres -c "pg_dump -Fc tymeslot" > tymeslot.dump

# 2. Restore into the new database
pg_restore -d "postgres://user:password@db.example.com:5432/tymeslot" tymeslot.dump

# 3. Add DATABASE_URL to your .env, switch the image tag to :slim, and recreate
docker compose down && docker compose up -d
```

Keep `DATA_ENCRYPTION_KEY` (and `SECRET_KEY_BASE`, if you never set a separate encryption key) identical across the move, or stored credentials become undecryptable. If the container generated them, they are on the `tymeslot_data` volume: keep using it, or copy `/app/data/.secret_key_base` and `/app/data/.data_encryption_key` along.

### Podman

Everything above works with Podman; `podman` is a drop-in for `docker`, and `podman compose` for `docker compose`. Two things to know:

- **Rootless Podman and the bundled database.** The default image initialises its PostgreSQL cluster inside a named volume as root *within the container's user namespace*, so rootless Podman handles it. Bind-mounting a host path over `/var/lib/postgresql/data` will not work, exactly as with rootless Docker. Use a named volume, or prefer the slim image with a separate database container, which side-steps the question entirely.
- **SELinux.** On Fedora, RHEL, and derivatives, add `:Z` to bind mounts so they are relabelled: `-v ./data:/app/data:Z`. Named volumes need no such flag.

```bash
podman compose -f docker-compose.with-postgres.yml up -d
```

To run it as a system service, generate a systemd unit from the running containers:

```bash
podman generate systemd --new --name tymeslot > ~/.config/systemd/user/tymeslot.service
systemctl --user enable --now tymeslot
```

### Optional Environment Variables

> The complete, annotated list of every supported variable lives in [`.env.example`](.env.example) and online at [Environment Variable Reference](https://tymeslot.app/docs/env-reference). The most common knobs are shown below.

```bash
# Application
PORT=4000                    # HTTP port (default: 4000)
DATABASE_URL=                # Full connection string (default: unset; wins over the variables below)
DATABASE_HOST=localhost      # Database host (default: localhost)
DATABASE_PORT=5432          # Database port (default: 5432)
DATABASE_SSL=                # TLS: true / verify-full / verify-none / false (default: unset, no TLS)
DATABASE_SSL_CACERT_FILE=    # CA bundle for certificate verification (default: system trust store)
DATABASE_POOL_SIZE=10        # DB pool size (default: 10)

# Booking page legal links (aimed at single-organiser instances; an organiser's own links under Dashboard → Profile override these, per link)
BOOKING_LEGAL_NOTICE_URL=    # Legal notice (imprint) URL, http(s) only (default: none)
BOOKING_PRIVACY_POLICY_URL=  # Privacy policy URL, http(s) only (default: none)

# HTTP Proxy (for environments with restricted outbound access)
HTTP_PROXY=                  # Proxy for HTTP requests (e.g., http://user:pass@proxy.example.com:3128)
HTTPS_PROXY=                 # Proxy for HTTPS requests (e.g., http://user:pass@proxy.example.com:3128)
NO_PROXY=                    # Bypass proxy for these hosts (e.g., localhost,*.internal.com,10.0.0.0/8)

# OAuth Providers (optional - configure through dashboard after setup)
GITHUB_CLIENT_ID=
GITHUB_CLIENT_SECRET=
GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=
# GOOGLE_STATE_SECRET=       # Self-generated random string (required with Google OAuth; unset to disable)
OUTLOOK_CLIENT_ID=           # From Azure AD App Registration (used for Outlook, Teams & sending email)
OUTLOOK_CLIENT_SECRET=       # From Azure AD App Registration (used for Outlook, Teams & sending email)
# OUTLOOK_STATE_SECRET=      # Self-generated random string (required with Microsoft OAuth; unset to disable)
# Sign-in settings you can also change on the /admin settings page: a variable
# set here takes precedence, and the admin page shows that setting greyed out.
# Leave it unset to manage the setting from the admin page instead. Only true
# or false takes precedence: another value logs a warning at boot and leaves
# the admin page in charge.
# ENABLE_GOOGLE_AUTH=true    # Enable Google login/signup
# ENABLE_GITHUB_AUTH=true    # Enable GitHub login/signup
```

### Error tracking

Tymeslot records every unexpected error, process crash and failed background job in its own database, with the user id and the request, LiveView or job it happened in (request path, parameters and headers included; credentials, tokens, cookies, email addresses and the client's IP address are redacted first). Nothing leaves your server unless you enable admin alert emails. Records of an error not seen for 30 days are resolved, and deleted 30 days later. Admins can look through them, resolve them and mute them at `/admin/errors` ([admin guide](docs/ADMIN.md#errors-dashboard)).

To store nothing, set:

```bash
ERROR_TRACKING_ENABLED=false
```

Errors are then only logged. See the `ERROR TRACKING` section of [`.env.example`](.env.example) for exactly what is kept and for how long.

### Log retention

Tymeslot writes structured JSON logs to stdout. Personal data is kept out of them: email addresses and the names, recipients and subjects of the emails it sends are redacted, and a visitor's IP address is cut down to its network (the first three parts of an IPv4 address, the first three groups of an IPv6 one) before it is written. Security events (sign-ins, rate-limit hits, lockouts) still record that network and the browser's user agent, so an operator can tell one source of traffic from another. Every page request logs one line with its path, status, duration and user agent, and the user's id when they are signed in; links that carry a private token, such as a cancel or password reset link, are not logged. Rate limiting and account lockout use the full address, in memory only, for the few minutes they need it.

How long the logs are kept is up to your container runtime: `docker logs` keeps whatever its logging driver retains, which with the default `json-file` driver is everything until the container is removed, unless you set `max-size` and `max-file` for it. Tymeslot can also write the stream to rotating, gzipped files: set `LOG_FILE_PATH` (and optionally `LOG_FILE_MAX_BYTES` and `LOG_FILE_MAX_FILES`, 10 MB and 30 files by default) as described in the `LOG FILE` section of [`.env.example`](.env.example). Those files rotate by size, not by age.

### Booking Analytics (optional)

Booking analytics — page-view tracking, cookie-less visitor counting, and the
attribution dashboard — is **disabled by default**. Most self-hosters do not
enable it and can ignore this section entirely.

To opt in, set `config :tymeslot, :booking_analytics_enabled, true`. No
secret is needed: visitors are counted with a hash salted by a random value
per UTC day, which is kept in the database and deleted once the day is over.
Earlier versions required `ANALYTICS_SALT_SECRET`; it is no longer read, and
you can remove it from your environment.

### Generate Secrets

The container generates the first two itself when they are unset; these commands are for setting your own.

```bash
# Generate SECRET_KEY_BASE (64+ characters)
openssl rand -base64 64 | tr -d '\n'

# Generate DATA_ENCRYPTION_KEY
openssl rand -base64 48 | tr -d '\n'

# Generate database password
openssl rand -base64 32 | tr -d '\n'

# Generate OAuth state secrets (for GOOGLE_STATE_SECRET, OUTLOOK_STATE_SECRET, etc.)
# Note: These are self-generated for security, NOT provided by Google/Microsoft
openssl rand -base64 32 | tr -d '\n'
```

---

## Data-at-rest encryption

Integration credentials (calendar tokens, CalDAV passwords, video API keys, Slack/Telegram
tokens, webhook secrets) are encrypted at rest with AES-256-GCM.

A new Docker install gets a dedicated key on its first start, kept in
`/app/data/.data_encryption_key` on the data volume, unless you set one or set your own
`SECRET_KEY_BASE`. There is nothing to enable: the next section is for installs without one.

On those, the encryption key is derived from `SECRET_KEY_BASE`. That works, but it welds
your data-at-rest protection to the cookie-signing secret: **rotating `SECRET_KEY_BASE` would
make every stored credential undecryptable**, forcing every user to reconnect every
integration.

Setting a dedicated **`DATA_ENCRYPTION_KEY`** decouples the two, so the session secret can be
rotated freely without touching stored data.

### Enabling it on an existing install

1. Generate a key and add it to your `.env` (keep it stable forever — losing it makes stored
   credentials unrecoverable):

   ```bash
   echo "DATA_ENCRYPTION_KEY=$(openssl rand -base64 48 | tr -d '\n')" >> .env
   ```

2. Restart so the app starts writing new values under the new key. Existing values keep
   decrypting under the old (`SECRET_KEY_BASE`-derived) key automatically — nothing breaks.

3. Migrate existing rows onto the new key:

   ```bash
   docker exec tymeslot /app/bin/tymeslot eval "Tymeslot.Release.Encryption.reencrypt_credentials()"
   ```

   Re-run until it reports `migrated values: 0`. The sweep is idempotent and safe to run while
   the app serves traffic.

4. Confirm nothing is left on the legacy key, then retire it:

   ```bash
   docker exec tymeslot /app/bin/tymeslot eval "Tymeslot.Release.Encryption.key_report()"
   ```

   The report lists, per table and column, how many values each key version holds (`v0` is the
   legacy key) and how many no configured key opens (`unreadable`). Values under a key id that is
   no longer configured are counted under that id, and the id is named on a line of its own. It
   never prints a value.
   Once no `v0` appears, set `LEGACY_KEY_RETIRED=true` and restart. From then on
   `SECRET_KEY_BASE` plays no part in data-at-rest encryption and can be rotated freely.

If `LEGACY_KEY_RETIRED` is set while values under the legacy key remain, those values stop
opening (the integrations they belong to ask to be reconnected) but are never altered, and the
app logs an error at boot naming each affected table and column. Unset the flag, restart, run the
sweep and retire the key again; nothing is lost as long as `SECRET_KEY_BASE` has not changed in
the meantime. The one exception is the calendar push-channel secrets (Google and Outlook): the
daily channel renewal replaces a secret it cannot read with a fresh one, as it replaces them
with every new channel anyway, so push notifications keep working and nothing an operator could
recover is lost.

The app refuses to start, with a message naming the variable, when:

- `DATA_ENCRYPTION_KEY` (or an entry of `DATA_ENCRYPTION_KEYS`) is not valid Base64 or decodes to
  fewer than 32 bytes. Replace it with a value from `openssl rand -base64 48 | tr -d '\n'`; an install with
  such a key could not store any credential under it.
- `SECRET_KEY_BASE` is shorter than 64 bytes while `LEGACY_KEY_RETIRED` is not set. Replace it
  with a value from `openssl rand -base64 64 | tr -d '\n'`; this signs every user out once.

Earlier versions started in both cases and failed on the first credential they touched.

### Rotating the data key

Rotate when a key may have leaked, or on a schedule. Every stored value carries the id of the key
that wrote it, so several keys can be configured at once: new values are written with the
primary, every other configured key stays readable, and the sweep moves existing values onto the
primary. Nothing is wiped.

**Never rotate by changing `DATA_ENCRYPTION_KEY` to a new value.** That leaves every value written
under the old key with no key to open it. Add keys with `DATA_ENCRYPTION_KEYS` instead:

```bash
DATA_ENCRYPTION_KEYS="2:<new key>,1:<current key>"
```

Each entry is `<id>:<base64 key>`, with an id from 1 to 255. The **first entry is the primary**.
If the container generated your key, the current key is the content of
`/app/data/.data_encryption_key` (`docker exec tymeslot cat /app/data/.data_encryption_key`).
That file is ignored as soon as `DATA_ENCRYPTION_KEYS` is set, so the list must include it.
`DATA_ENCRYPTION_KEY` is always key 1 and is merged into the list, so it may stay set as it is;
giving id 1 a different key in the list is refused at boot. Never reuse an id for a different key:
the next rotation after this one adds key 3.

1. **Back up.** Take a database dump and keep, with it, the key values in use when it was taken
   (`DATA_ENCRYPTION_KEY`, and `SECRET_KEY_BASE` if `LEGACY_KEY_RETIRED` is not set). A dump is
   only readable with the keys it was written under, so keep the old key for as long as you keep
   backups made before the rotation.

2. **Record a baseline.** Run the key report (above) and note the `unreadable` counts, so you can
   tell afterwards that the rotation added none.

3. **Generate the new key** with `openssl rand -base64 48 | tr -d '\n'`.

4. **Phase 1: make the new key readable everywhere.** Set
   `DATA_ENCRYPTION_KEYS="1:<current key>,2:<new key>"` (the current key first, so it stays the
   primary) and restart. Every instance can now read values written under key 2, but none writes
   with it yet.

5. **Phase 2: promote the new key.** Set `DATA_ENCRYPTION_KEYS="2:<new key>,1:<current key>"` and
   restart. New values are written under key 2. Run this phase only once you no longer need to
   roll back to an image older than the one that added `DATA_ENCRYPTION_KEYS`: such an image
   reads `DATA_ENCRYPTION_KEY` alone and cannot open anything written under key 2. Keep
   `DATA_ENCRYPTION_KEY` set until then, too.

6. **Sweep.** Run `reencrypt_credentials()` (above) until it reports `migrated values: 0`. A value
   an older instance writes under key 1 after the promotion is still readable, and the next
   sweep moves it. Run the sweep only from an instance on the promoted configuration: one still
   on phase 1 writes with key 1, so its sweep moves key 2 values back to key 1. Nothing is lost,
   but the run is wasted and has to be repeated.

7. **Verify.** Run the key report again: no `v1` may remain, and `unreadable` must not have grown.
   The report also lists `oban_jobs.email_links`: the encrypted links (password reset, email
   verification, email change) in emails not yet sent or still retrying. The sweep does not move
   those; they clear as the emails go out. Wait until no `v1` remains there either, or accept
   that a user whose email was still queued has to request the link again.

8. **Retire the old key.** Remove the `1:` entry from `DATA_ENCRYPTION_KEYS` and unset
   `DATA_ENCRYPTION_KEY`, then restart. Removing a key while the report still shows values under
   its id makes those values unreadable until the key is added back; nothing is altered in the
   meantime. The app logs an error at every boot naming the missing key id and how many values
   each table and column still holds under it, and the integrations those values belong to stop
   syncing without asking their owners to reconnect, since adding the key back recovers them.
   If the old key leaked, also treat the backups taken before the rotation as exposed.

**Single container (Docker Compose).** `docker compose up -d` stops the old container before the
new one starts, so no two instances ever run with different keys, and phases 1 and 2 may be done
in one restart, straight to `"2:<new key>,1:<current key>"`. Back up first all the same; the
rollback limit of phase 2 applies.

**Railway.** A redeploy keeps the old deployment serving until the new one is healthy, and stops
it only after any overlap (`RAILWAY_DEPLOYMENT_OVERLAP_SECONDS`) and draining
(`RAILWAY_DEPLOYMENT_DRAINING_SECONDS`) time configured, so for a while both serve. Run phase 1
and phase 2 as two separate redeploys, letting the first finish (the old deployment gone) before
changing the variable again: with key 2 promoted in one step, the old deployment could not read
what the new one writes in that window. Run the helpers over SSH, for example
`railway ssh -- /app/bin/tymeslot eval "Tymeslot.Release.Encryption.key_report()"` with the
Dockerfile build (the Railpack build keeps the release at
`/app/_build/prod/rel/tymeslot/bin/tymeslot`).

---

## Common Commands

```bash
# View logs
docker logs -f tymeslot

# Stop container
docker stop tymeslot

# Start container
docker start tymeslot

# Restart container
docker restart tymeslot

# Remove container
docker stop tymeslot && docker rm tymeslot

# Shell access
docker exec -it tymeslot /bin/bash

# Access Elixir console
docker exec -it tymeslot bin/tymeslot remote
```

---

## Updates

### Updating a `docker run` install

Pull the new image, remove the container and start it again with the command you installed it with. The volumes keep your data and the secrets the container generated:

```bash
docker pull luka1thb/tymeslot:latest
docker rm -f tymeslot
# then run your docker run command again
```

**Does your command have `--restart unless-stopped`?** Without a restart policy the container stays down after a crash or a reboot of the host. Add the option to your command, or set it on the running container, without recreating it:

```bash
docker update --restart unless-stopped tymeslot
```

**Did your original command pass `SECRET_KEY_BASE` with `-e`?** Earlier versions of the quick start generated it inside the command. That value, and any `DATA_ENCRYPTION_KEY` you passed the same way, exists only in the container's own configuration: removing the container loses it, and with it every stored calendar and video credential. Copy what the container was given to the data volume **before** you remove it, once:

```bash
docker exec tymeslot sh -c 'umask 077; for key in SECRET_KEY_BASE DATA_ENCRYPTION_KEY DATA_ENCRYPTION_KEYS; do value=$(printenv $key); if [ -n "$value" ]; then printf "\n%s=%s\n" $key "$value"; fi; done >> /app/data/.env'
```

From then on, leave those `-e` options out of the command. If you start the new image on such volumes without the old secrets, it stops and says so rather than generate new ones.

### Updating a build from source

```bash
# Pull latest code
git pull origin main

# Rebuild and restart
./build-docker.sh
```

Or with Docker Compose:

```bash
git pull origin main
docker compose down
docker compose up -d --build
```

> **Upgrading an older install — database volume renamed to `tymeslot_pg`.** Earlier versions named the PostgreSQL volume `postgres_data` (build script / manual `docker run`) or `<project>_postgres_data` (Docker Compose). Both now use `tymeslot_pg`. If you started Tymeslot before this change, your existing data is in the old volume — re-point the new mount at it, e.g. `-v postgres_data:/var/lib/postgresql/data`, or migrate the data into `tymeslot_pg` once, so the upgrade doesn't start against an empty database.

> **Upgrading from 1.49 or earlier with meeting payments on.** Those releases queued refunds as jobs that releases after 1.59 cannot run. Run a release from 1.50 to 1.59 first and leave it running for a day, so that any refund still waiting is made, then update to the latest. Without meeting payments there is nothing to do.

> **Upgrading to a release that strips upload metadata.** Avatars and theme backgrounds no longer keep the location, capture time and camera or phone details that photos and videos often carry, nor the GPS, subtitle and other data tracks that action cameras and drones record beside the picture and sound. Files uploaded before the update are cleaned automatically, once, in the background on the first start after updating; the log reports `Upload metadata sweep finished` when it is done. To run the clean-up again by hand, for instance after restoring an old copy of the uploads, run it as the app's user so the files keep their owner: `docker exec -u app tymeslot bin/tymeslot eval 'Tymeslot.Release.strip_upload_metadata()'`. It is safe to repeat. QuickTime (`.mov`) videos are no longer accepted as theme backgrounds; a `.mov` background you already have keeps working.

> **Upgrading to a release where environment variables take precedence.** A variable that is set now outranks the /admin settings page, which shows that setting greyed out. Older copies of `.env.example` had `ENABLE_GOOGLE_AUTH=false`, `ENABLE_GITHUB_AUTH=false` and `ENABLE_OAUTH_AUTH=false` uncommented. If your `.env` still has them, Google, GitHub and SSO sign-in stay off whatever you saved in /admin. Delete or comment out those lines, then `docker compose up -d`.

> **Upgrading to a release that locks down the embedded database and the Erlang node.** The bundled PostgreSQL no longer trusts every local connection: each start switches the cluster to `peer` authentication for socket connections and `scram-sha-256` for TCP, so an install created by an earlier release is moved over automatically on its next start. Without `POSTGRES_PASSWORD` set, the container generates a random password on first start and keeps it in `/app/data/.postgres_password`; a `POSTGRES_PASSWORD` you set always wins, and the role is brought in line with it on every start. Open a database shell with `docker exec -it tymeslot su - postgres -c "psql -d tymeslot"`; drop any `-U tymeslot` from scripts that ran `psql` inside the container. Erlang distribution now listens on loopback only, the node is `tymeslot@127.0.0.1`, and the cookie is generated per install and kept in `/app/data/.erlang.cookie` (set `RELEASE_COOKIE` to choose it). `bin/tymeslot rpc` and `bin/tymeslot remote` through `docker exec` work as before. Multi-node clustering is not supported, and `DNS_CLUSTER_QUERY` is no longer read. The Compose files now run the container hardened (read-only root filesystem, a tmpfs `/tmp`, dropped capabilities, `no-new-privileges`): download them again to pick that up, or add the flags under [Container hardening](#option-a--run-the-prebuilt-image-fastest) to your `docker run` command.

---

## Troubleshooting

### Container Won't Start

```bash
# Check logs for errors
docker logs tymeslot

# Common causes:
# - Missing or invalid environment variables
# - SECRET_KEY_BASE too short (must be 64+ characters if you set it)
# - SECRET_KEY_BASE missing on volumes that were first used with your own value
# - Port 4000 already in use
# - Insufficient disk space
```

**Verify configuration**:
```bash
source .env
echo "SECRET_KEY_BASE length: ${#SECRET_KEY_BASE}"  # 0 (generated) or >= 64
echo "PHX_HOST: $PHX_HOST"
echo "POSTGRES_PASSWORD set: $([ -n "$POSTGRES_PASSWORD" ] && echo 'Yes' || echo 'No')"
```

### Container Starts But Can't Access Application

Wait 30-60 seconds for:
- PostgreSQL initialization
- Database migrations
- Phoenix server startup

Check startup progress:
```bash
docker logs -f tymeslot
```

Look for: `Running TymeslotWeb.Endpoint` message.

### Database Issues

```bash
# Check PostgreSQL is running
docker exec -it tymeslot ps aux | grep postgres

# Verify database connection
docker exec -it tymeslot su - postgres -c "psql -d tymeslot -c 'SELECT version();'"

# Reset database (WARNING: Destroys all data)
# Stop and remove the container first — the volume can't be removed while in use.
docker rm -f tymeslot
docker volume rm tymeslot_pg
```

### `initdb: could not change permissions of directory … Operation not permitted`

This appears on first start when the PostgreSQL volume lands in the container with ownership we can't reassign — typically on Docker Desktop or rootless Docker when a host path is bind-mounted at `/var/lib/postgresql/data`, or on SELinux-enforcing hosts without a `:z`/`:Z` label.

Fixes, in order of preference:

1. **Use the named volume from the quick-start** (`-v tymeslot_pg:/var/lib/postgresql/data`). Named volumes live inside Docker's own storage and are immune to host filesystem quirks.
2. **If you need the data on a specific host path**, run PostgreSQL in its own container (or managed externally) and point Tymeslot at it — see [Running PostgreSQL as its own container](#running-postgresql-as-its-own-container), which does exactly that with a ready-made Compose file.
3. **If you previously attempted a first run that crashed**, remove the partially-initialised volume before retrying: `docker volume rm tymeslot_pg`.

### Port Already in Use

```bash
# Check what's using port 4000
sudo lsof -i :4000

# Either stop the conflicting service or change PORT in .env
PORT=8080  # Use a different port
```

With `docker run`, change both sides of the port mapping along with it: `-p 8080:8080 -e PORT=8080`. Mapping only the host side (`-p 8080:4000`) leaves the container unaware of the port in your browser's address bar, so the pages load but nothing on them responds, and links point to port 4000. If you need such a mapping, set `URL_PORT=8080` as well: links then carry that port, and pages opened on it work.

### Reaching Tymeslot by LAN address without a proxy

A home-server install opened as `http://192.168.1.10:4000`, with `-p 4000:4000` and no reverse proxy in front, needs three variables:

```bash
PHX_HOST=192.168.1.10   # the address in your browser's address bar
URL_SCHEME=http         # no proxy terminates TLS
URL_PORT=4000           # the port in the address bar, so links carry it
```

All three are needed. Without `URL_SCHEME=http`, Tymeslot marks its session cookie `Secure`, which a browser refuses to store from a plain-http address other than `localhost`: pages load, but signing in and every form fail, and live pages keep reloading. Without `URL_PORT`, links in emails point to `http://192.168.1.10` with no port. Plain http also rules out ALTCHA bot protection, which only runs on pages served over HTTPS.

### OAuth Not Working

- Verify redirect URLs exactly match the ones specified in the OAuth Setup section below
- Check PHX_HOST matches your domain
- Ensure credentials are correctly set in `.env`
- For Microsoft OAuth, ensure both redirect URIs are configured in Azure AD

---

## OAuth Provider Setup

Tymeslot supports multiple OAuth providers for authentication and calendar/video integrations. Configure the providers you need by following the setup guides below. Each provider also has a dedicated online walkthrough with screenshots:

- [Google OAuth](https://tymeslot.app/docs/google-oauth) · [Google Calendar](https://tymeslot.app/docs/google-calendar) · [Google Meet](https://tymeslot.app/docs/google-meet)
- [Microsoft OAuth](https://tymeslot.app/docs/microsoft-oauth) · [Outlook Calendar](https://tymeslot.app/docs/outlook-calendar) · [Teams](https://tymeslot.app/docs/teams)
- [GitHub login](https://tymeslot.app/docs/github-login) · [Generic OIDC / SSO](https://tymeslot.app/docs/oidc-sso)
- [CalDAV](https://tymeslot.app/docs/caldav) (Nextcloud, Radicale, Zimbra, mailbox.org)
- [MiroTalk](https://tymeslot.app/docs/mirotalk) · [Jitsi Meet](https://tymeslot.app/docs/jitsi) · [Nextcloud Talk](https://tymeslot.app/docs/nextcloud-talk) · [kMeet](https://tymeslot.app/docs/kmeet) · [Custom video link](https://tymeslot.app/docs/custom-video-link) (no OAuth app needed)

### Google OAuth Setup

**Used for**: Google Calendar integration, Google Meet video integration, Google login/signup, sending email through users' Google accounts

1. **Create Google Cloud Project**
   - Go to [Google Cloud Console](https://console.cloud.google.com/)
   - Create a new project or select existing one

2. **Enable Required APIs**
   - Go to **APIs & Services** → **Library**
   - Enable the following APIs:
     - Google Calendar API (required for calendar sync)
     - Google Meet API (required for Meet integration)
     - Gmail API (only to let users send booking emails through their Google account)

3. **Create OAuth Credentials**
   - Go to **APIs & Services** → **Credentials**
   - Click **Create Credentials** → **OAuth 2.0 Client IDs**
   - Configure OAuth consent screen if prompted
   - Application type: **Web application**
   - Add an authorized redirect URI for each feature you use:
     ```
     https://your-domain.com/auth/google/callback
     https://your-domain.com/auth/google/calendar/callback
     https://your-domain.com/auth/google/video/callback
     https://your-domain.com/auth/google/sending/callback
     ```
   - Click **Create** and copy the **Client ID** and **Client Secret**
   - To let users send booking emails through their Google account, also add the scope `https://www.googleapis.com/auth/gmail.send` to the consent screen. It is only requested when a user connects an account for sending. Then switch the setting on under Admin > Email, or with `CUSTOM_SENDER_GOOGLE_ENABLED=true`; see [Custom email senders](docs/CUSTOM_SENDER.md#google-accounts) for Google's verification of the app.

4. **Configure Environment Variables**
   ```bash
   GOOGLE_CLIENT_ID=<your_google_client_id>
   GOOGLE_CLIENT_SECRET=<your_google_client_secret>
   GOOGLE_STATE_SECRET=$(openssl rand -base64 32 | tr -d '\n')  # Self-generated
   ENABLE_GOOGLE_AUTH=true  # Optional: fixes Google sign-in on; omit to manage it from /admin
   ```

### GitHub OAuth Setup

**Used for**: GitHub login/signup

1. **Create GitHub OAuth App**
   - Go to **Settings** → **Developer settings** → **OAuth Apps**
   - Click **New OAuth App**

2. **Configure Application**
   ```
   Application name: Tymeslot
   Homepage URL: https://your-domain.com
   Authorization callback URL: https://your-domain.com/auth/github/callback
   ```

3. **Configure Environment Variables**
   ```bash
   GITHUB_CLIENT_ID=<your_github_client_id>
   GITHUB_CLIENT_SECRET=<your_github_client_secret>
   ENABLE_GITHUB_AUTH=true  # Optional: fixes GitHub sign-in on; omit to manage it from /admin
   ```

### Microsoft OAuth Setup (Outlook Calendar & Teams)

**Important**: Outlook Calendar, Microsoft Teams and sending booking emails through a Microsoft account all use the **same** OAuth app. Configure this once to enable them.

**Used for**: Outlook Calendar integration, Microsoft Teams video integration, sending booking emails from users' Microsoft accounts (optional)

1. **Create Azure AD App Registration**
   - Go to [Azure Portal](https://portal.azure.com/)
   - Navigate to **Microsoft Entra ID** (formerly Azure Active Directory)
   - Go to **App registrations** → **New registration**

2. **Configure Application**
   ```
   Name: Tymeslot
   Supported account types: Accounts in any organizational directory and personal Microsoft accounts
   Redirect URI: Leave blank for now (we'll add both URIs in the next step)
   ```
   - Click **Register**

3. **Configure Redirect URIs**
   - In your app registration, go to **Authentication**
   - Click **Add a platform** → **Web**
   - Add **BOTH** redirect URIs (both are required for full functionality):
     ```
     https://your-domain.com/auth/outlook/calendar/callback
     https://your-domain.com/auth/teams/video/callback
     ```
   - To let users send booking emails through their Microsoft account, add this one too:
     ```
     https://your-domain.com/auth/outlook/sending/callback
     ```
   - Under **Implicit grant and hybrid flows**, ensure **ID tokens** is checked
   - Click **Save**

4. **Configure API Permissions**
   - Go to **API permissions** → **Add a permission** → **Microsoft Graph**
   - Select **Delegated permissions** and add the following:
     ```
     Calendars.ReadWrite - Read and write to user calendars
     Calendars.ReadWrite.Shared - Read and write user and shared calendars
     User.Read - Sign in and read user profile
     offline_access - Maintain access to data you have given it access to
     openid - Sign users in
     profile - View users' basic profile
     ```
   - `Calendars.ReadWrite.Shared` is only requested when a user clicks **Upgrade** on an Outlook calendar connection, to reach calendars other people share with them. Microsoft grants it to work or school accounts only, and an organisation may require an administrator to grant consent for it before its users can upgrade.
   - To let users send booking emails through their Microsoft account, also add `Mail.Send` (Send mail as a user). It is only requested when a user connects an account for sending. Then switch the setting on under Admin > Email, or with `CUSTOM_SENDER_MICROSOFT_ENABLED=true`; see [Custom email senders](docs/CUSTOM_SENDER.md#microsoft-accounts).
   - Click **Add permissions**
   - (Optional) Click **Grant admin consent** if deploying for an organization

5. **Create Client Secret**
   - Go to **Certificates & secrets** → **Client secrets**
   - Click **New client secret**
   - Add a description (e.g., "Tymeslot Production")
   - Choose an expiration period (recommendation: 24 months, set a reminder to rotate before expiry)
   - Click **Add**
   - **Important**: Copy the **Value** immediately (this is your `OUTLOOK_CLIENT_SECRET`) - you won't be able to see it again!

6. **Get Application (client) ID**
   - Go to **Overview**
   - Copy the **Application (client) ID** (this is your `OUTLOOK_CLIENT_ID`)

7. **Configure Environment Variables**
   ```bash
   OUTLOOK_CLIENT_ID=<your_application_client_id>
   OUTLOOK_CLIENT_SECRET=<your_client_secret_value>
   OUTLOOK_STATE_SECRET=$(openssl rand -base64 32 | tr -d '\n')  # Self-generated
   ```

**Note**: The `STATE_SECRET` variables (GOOGLE_STATE_SECRET, OUTLOOK_STATE_SECRET) are self-generated random strings for security (CSRF protection). They are NOT provided by Google or Microsoft. Generate them using the openssl command shown above.

---

## Production Checklist

- [ ] **SSL/TLS certificate** configured (via reverse proxy)
- [ ] **Domain name** pointing to your server
- [ ] **Strong secrets** generated for all passwords and keys
- [ ] **Environment variables** validated and set correctly
- [ ] **Email service** configured (REQUIRED - Postmark or SMTP)
  - [ ] Test password reset functionality
  - [ ] Verify booking confirmation emails work
- [ ] **OAuth providers** configured (if needed)
- [ ] **Firewall** configured appropriately
- [ ] **Backups** scheduled for Docker volumes

---

## Further documentation

The online docs at **<https://tymeslot.app/docs>** stay in lock-step with each release. The articles most relevant to self-hosting:

- [Docker deployment](https://tymeslot.app/docs/docker) — this guide, online
- [Environment Variable Reference](https://tymeslot.app/docs/env-reference) — every supported variable
- [Reverse Proxy Setup](https://tymeslot.app/docs/reverse-proxy) — Nginx & Caddy with SSL
- [Backup & Restore](https://tymeslot.app/docs/backup-restore) — protecting your data volumes
- [Upgrading](https://tymeslot.app/docs/upgrading) — moving between versions safely
- [SMTP](https://tymeslot.app/docs/email-smtp) / [Postmark](https://tymeslot.app/docs/email-postmark) — email delivery
- [MiroTalk](https://tymeslot.app/docs/mirotalk) · [Jitsi Meet](https://tymeslot.app/docs/jitsi) · [Nextcloud Talk](https://tymeslot.app/docs/nextcloud-talk) · [kMeet](https://tymeslot.app/docs/kmeet) · [Custom video link](https://tymeslot.app/docs/custom-video-link)
- [Generic OIDC / SSO](https://tymeslot.app/docs/oidc-sso) · [Bot protection](https://tymeslot.app/docs/bot-protection) · [reCAPTCHA](https://tymeslot.app/docs/recaptcha) · [Telegram](https://tymeslot.app/docs/telegram)

---

## Support

### Getting Help

- **Check logs first**: `docker logs tymeslot`
- **GitHub Issues**: Report bugs and feature requests
- **Documentation**: Review error messages and this guide

### Useful Commands

```bash
# Container information
docker inspect tymeslot

# Container resource usage
docker stats tymeslot --no-stream

# Copy files to/from container
docker cp file.txt tymeslot:/app/
docker cp tymeslot:/app/logs/ ./logs/

# Check health
curl http://localhost:4000/healthcheck
```

---

## Next Steps

1. **Create your first user account**
2. **Test email functionality** (use "Forgot Password" to verify emails are working)
3. Configure your profile and availability
4. Connect calendar integrations (Google Calendar, Outlook)
5. Share your booking link: `http://your-domain.com/your-username`
6. Configure OAuth providers (optional)

---

**Congratulations!** 🎉 Tymeslot is now running in Docker.
