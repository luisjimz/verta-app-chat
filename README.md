# Mattermost Self-Hosted Stack

Personal Mattermost server on a single DigitalOcean droplet. Caddy (auto-TLS) + Mattermost Team Edition + Postgres 15. Designed for ≤5 users + incoming webhooks from a Next.js ERP.

**Cost:** ~$17/mo (droplet $12 + Spaces $5) plus a domain.

## Architecture

```
            Internet
                │
        443 (TLS)│
                ▼
        ┌───────────────┐
        │     Caddy     │  auto Let's Encrypt
        └──────┬────────┘
               │ proxy_pass
               ▼
        ┌───────────────┐        ┌──────────────┐
        │  Mattermost   │ ─────▶ │  Postgres 15 │
        │  Team Edition │        │  (internal)  │
        └───────────────┘        └──────────────┘
```

All three services run on a single Docker bridge network. Only Caddy publishes ports 80/443 to the host. Postgres and Mattermost are reachable only inside the network.

## Try it locally first (5 minutes, no domain, no droplet)

A separate `docker-compose.local.yml` runs Mattermost on `http://localhost:8065` without TLS or Caddy — perfect for testing before committing to a server.

**Prereq:** Docker Desktop (Windows / macOS) or Docker Engine (Linux).

```bash
cd mattermost-infra
docker compose -f docker-compose.local.yml up -d
# Wait ~30s for Mattermost to boot, then:
open http://localhost:8065   # or just visit it in your browser
```

1. Create the first user — **becomes System Admin**.
2. Pick a team name (e.g., `vetapp`).
3. **Integrations → Incoming Webhooks → Add Incoming Webhook** → pick a channel → copy the URL (looks like `http://localhost:8065/hooks/abc123…`).
4. Smoke-test with curl:
   ```bash
   curl -X POST -H 'Content-Type: application/json' \
     -d '{"text":"hello from curl"}' \
     'http://localhost:8065/hooks/<your-webhook-id>'
   ```
   Message should appear in the channel within a second.
5. **Wire it into the ERP** — add to `.env.local` in the Next.js app:
   ```
   MATTERMOST_WEBHOOK_URL=http://localhost:8065/hooks/<your-webhook-id>
   ```
   Restart the dev server. Create an order / apply a payment / trigger any of the configured events → message appears in the channel.

**Stop Mattermost (keep data):** `docker compose -f docker-compose.local.yml down`
**Wipe everything (channels, users, files):** `docker compose -f docker-compose.local.yml down -v`

### Local dev limitations

- **Mobile app**: the official Mattermost mobile app needs HTTPS to connect. For mobile testing on local, expose `localhost:8065` via [ngrok](https://ngrok.com/) or [cloudflared](https://github.com/cloudflare/cloudflared) — or just deploy the production stack below.
- **Push notifications**: only work against a publicly reachable server, so they're disabled in local. The browser tab still notifies normally.
- **No TLS / no domain** — production uses Caddy + Let's Encrypt; local skips both.

---

## Prerequisites (production deploy)

- DigitalOcean droplet (`s-1vcpu-2gb`, Ubuntu 24.04, ~$12/mo)
- A domain or subdomain you control with DNS access
- DigitalOcean Spaces bucket (optional, for backups)

## First boot

### 1. Provision the droplet

- Size: `s-1vcpu-2gb` Regular Intel
- Image: Ubuntu 24.04 LTS
- Region: closest to your users
- Add: SSH key, monitoring agent
- Cloud firewall: allow ports 22, 80, 443 only

### 2. Server setup (one-time, as root via SSH)

```bash
# Create non-root sudo user
adduser deploy && usermod -aG sudo deploy
# Disable root SSH login
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
systemctl reload ssh

# Install Docker
apt update && apt install -y docker.io docker-compose-v2 git

# 512 MB swap (critical OOM insurance on 2 GB)
fallocate -l 512M /swapfile && chmod 600 /swapfile
mkswap /swapfile && swapon /swapfile
echo '/swapfile none swap sw 0 0' >> /etc/fstab

# Add deploy user to docker group
usermod -aG docker deploy
```

Re-login as `deploy`.

### 3. DNS

Create an `A` record:
```
mattermost.your-domain.com  →  <droplet IP>   TTL 300
```

Wait until it resolves (`dig +short mattermost.your-domain.com`).

### 4. Deploy

```bash
git clone <this repo> /opt/mattermost
cd /opt/mattermost

cp .env.example .env
# Edit .env:
#   - MM_DOMAIN=mattermost.your-domain.com
#   - POSTGRES_PASSWORD=$(openssl rand -base64 32)
$EDITOR .env

bash scripts/init-volumes.sh
docker compose up -d

# Watch Caddy provision the cert (takes ~30s)
docker compose logs -f caddy
```

Visit `https://mattermost.your-domain.com`. The first user you create becomes the System Admin.

### 5. System Console configuration

In the web UI, go to **System Console**:

| Setting | Value |
|---------|-------|
| **Site Configuration → Site URL** | `https://mattermost.your-domain.com` |
| **Email Notifications → SMTP Server** | Your SMTP host (Mailgun / SES / Resend free tier) |
| **Mobile Push Notifications → Push Notification Server** | `https://push.mattermost.com` (Mattermost's free HPNS) |
| **Mobile Push Notifications → Push Notification Contents** | `Send generic description with user and channel names` |

### 6. Create channels and webhooks

1. Create channels (e.g., `#erp-orders`, `#erp-payments`, `#erp-credit`, or a single `#erp-alerts`).
2. **Integrations → Incoming Webhooks → Add Incoming Webhook**.
3. Pick the channel, give it a name, copy the URL.
4. Set the URL in the ERP's `.env.local` as `MATTERMOST_WEBHOOK_URL=...`.

### 7. Mobile app

1. Install **Mattermost** from the App Store / Play Store.
2. Add server: `https://mattermost.your-domain.com`.
3. Sign in. Push notifications work via HPNS.

## Backups

Backups are off by default. To enable:

1. Create a DigitalOcean Spaces bucket (e.g., `mm-backups-yourname`, region `nyc3`).
2. Generate Spaces access keys: API → Spaces Keys → Generate New Key.
3. Fill in `.env`:
   ```
   SPACES_KEY=...
   SPACES_SECRET=...
   SPACES_REGION=nyc3
   SPACES_ENDPOINT=https://nyc3.digitaloceanspaces.com
   BACKUP_BUCKET=mm-backups-yourname
   ```
4. Add a host cron entry:
   ```
   0 3 * * * /opt/mattermost/scripts/backup.sh >> /var/log/mm-backup.log 2>&1
   ```
5. Configure a bucket lifecycle rule: keep 14 daily + 8 weekly.

### Restore drill (do this once before relying on backups)

```bash
# Pull latest dump
curl -fsSL ... > /tmp/restore.dump

# Restore into a throwaway container
docker run --rm -i \
  -e POSTGRES_PASSWORD=test -e POSTGRES_USER=mmuser -e POSTGRES_DB=mattermost \
  postgres:15-alpine \
  pg_restore -U mmuser -d mattermost < /tmp/restore.dump
```

## Operational notes

- **Updates**: bump the image tags in `docker-compose.yml`, `docker compose pull && docker compose up -d`. Mattermost upgrades schema on first boot of the new version. Always back up first.
- **Logs**: `docker compose logs -f mattermost`.
- **Mattermost runs as uid:gid 2000:2000**. If you ever recreate `volumes/mattermost`, re-run `bash scripts/init-volumes.sh`.
- **Postgres alpine runs as uid 70**.
- **Don't** publish port 8065 or 5432 to the host — Caddy is the only public entry.

## Out of scope (intentionally)

- HA / multi-server — not needed at this scale
- LDAP / SAML / Enterprise — Team Edition is enough
- Self-hosted push proxy — HPNS free tier is sufficient
