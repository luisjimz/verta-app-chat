#!/usr/bin/env bash
# One-shot bootstrap for a fresh DigitalOcean Ubuntu 24.04 droplet.
# Pipe over SSH from your workstation:
#
#   Get-Content bootstrap-droplet.sh | ssh root@<IP> "MM_DOMAIN=chat.example.com bash -s"
#
# Idempotent — safe to re-run.

set -euo pipefail
exec > >(tee -a /var/log/mm-bootstrap.log) 2>&1

# Required input from the caller's environment
: "${MM_DOMAIN:?MM_DOMAIN must be set, e.g. chat.example.com}"

echo "===== Mattermost bootstrap starting at $(date -u) for ${MM_DOMAIN} ====="

# ─── 1. Install Docker + tools ──────────────────────────────────────────────
# Wait up to 10 min for the apt lock — `unattended-upgrades` often holds it on
# fresh DO droplets during first-boot security patching.
export DEBIAN_FRONTEND=noninteractive
APT_OPTS="-o DPkg::Lock::Timeout=600"

echo "Waiting for any in-flight apt processes to finish..."
while pgrep -x apt >/dev/null || pgrep -x apt-get >/dev/null || pgrep -x unattended-upgrade >/dev/null; do
  sleep 5
done

apt-get $APT_OPTS update -y
apt-get $APT_OPTS install -y docker.io docker-compose-v2 curl

# ─── 2. Add 512 MB swap (OOM insurance on 2 GB) ─────────────────────────────
if [[ ! -f /swapfile ]]; then
  fallocate -l 512M /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ─── 3. Create deploy user with sudo + docker access ────────────────────────
if ! id deploy &>/dev/null; then
  adduser --disabled-password --gecos "" deploy
  usermod -aG docker deploy
  usermod -aG sudo deploy
  mkdir -p /home/deploy/.ssh
  cp /root/.ssh/authorized_keys /home/deploy/.ssh/authorized_keys
  chown -R deploy:deploy /home/deploy/.ssh
  chmod 700 /home/deploy/.ssh
  chmod 600 /home/deploy/.ssh/authorized_keys
  echo "deploy ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/deploy
  chmod 440 /etc/sudoers.d/deploy
fi

# ─── 4. SSH hardening (after deploy user verified) ──────────────────────────
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#*KbdInteractiveAuthentication.*/KbdInteractiveAuthentication no/' /etc/ssh/sshd_config
# Also clear any /etc/ssh/sshd_config.d overrides
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<'SSH_EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
SSH_EOF
systemctl reload ssh

# ─── 5. Stack files ──────────────────────────────────────────────────────────
mkdir -p /opt/mattermost
cd /opt/mattermost

# Generate a fresh strong DB password if .env doesn't already exist
if [[ ! -f .env ]]; then
  POSTGRES_PASSWORD=$(openssl rand -base64 32 | tr -d '\n=' | tr '/+' '_-')
  cat > .env <<ENV_EOF
MM_DOMAIN=${MM_DOMAIN}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
TZ=America/Mexico_City
ENV_EOF
  chmod 600 .env
  echo "Generated new .env with strong POSTGRES_PASSWORD"
fi

cat > docker-compose.yml <<'COMPOSE_EOF'
name: mattermost

services:
  postgres:
    image: postgres:15-alpine
    restart: unless-stopped
    environment:
      POSTGRES_USER: mmuser
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}
      POSTGRES_DB: mattermost
    volumes:
      - ./volumes/postgres:/var/lib/postgresql/data
    networks:
      - mm-net
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U mmuser -d mattermost"]
      interval: 10s
      timeout: 5s
      retries: 5

  mattermost:
    image: mattermost/mattermost-team-edition:10.11
    restart: unless-stopped
    depends_on:
      postgres:
        condition: service_healthy
    environment:
      MM_SQLSETTINGS_DRIVERNAME: postgres
      MM_SQLSETTINGS_DATASOURCE: postgres://mmuser:${POSTGRES_PASSWORD}@postgres:5432/mattermost?sslmode=disable&connect_timeout=10
      MM_SERVICESETTINGS_SITEURL: https://${MM_DOMAIN:?MM_DOMAIN is required}
      MM_FILESETTINGS_DRIVERNAME: local
      MM_FILESETTINGS_DIRECTORY: /mattermost/data/
      MM_EMAILSETTINGS_PUSHNOTIFICATIONCONTENTS: generic
      MM_SERVICESETTINGS_ENABLEINCOMINGWEBHOOKS: "true"
      TZ: ${TZ:-America/Mexico_City}
    volumes:
      - ./volumes/mattermost/config:/mattermost/config:rw
      - ./volumes/mattermost/data:/mattermost/data:rw
      - ./volumes/mattermost/logs:/mattermost/logs:rw
      - ./volumes/mattermost/plugins:/mattermost/plugins:rw
      - ./volumes/mattermost/client-plugins:/mattermost/client/plugins:rw
      - ./volumes/mattermost/bleve-indexes:/mattermost/bleve-indexes:rw
    networks:
      - mm-net

  caddy:
    image: caddy:2.8-alpine
    restart: unless-stopped
    depends_on:
      - mattermost
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    environment:
      MM_DOMAIN: ${MM_DOMAIN}
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./volumes/caddy/data:/data
      - ./volumes/caddy/config:/config
    networks:
      - mm-net

networks:
  mm-net:
    driver: bridge
COMPOSE_EOF

cat > Caddyfile <<'CADDY_EOF'
{$MM_DOMAIN} {
	reverse_proxy mattermost:8065 {
		header_up X-Real-IP {remote_host}
		header_up X-Forwarded-For {remote_host}
		header_up X-Forwarded-Proto {scheme}
	}

	header {
		Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		Referrer-Policy "strict-origin-when-cross-origin"
		-Server
	}

	request_body {
		max_size 100MB
	}

	log {
		output stdout
		format console
	}
}
CADDY_EOF

# ─── 6. Volume directories with correct uid:gid ─────────────────────────────
mkdir -p volumes/postgres
mkdir -p volumes/mattermost/{config,data,logs,plugins,client-plugins,bleve-indexes}
mkdir -p volumes/caddy/{data,config}

# Mattermost containers run as uid:gid 2000:2000
chown -R 2000:2000 volumes/mattermost
# Postgres alpine uses uid 70
chown -R 70:70 volumes/postgres
# Caddy runs as root inside container; default ownership is fine

# Final ownership transfer for the deploy user
chown -R deploy:deploy /opt/mattermost
# Re-fix the data-owned subdirs (since chown -R above touched them)
chown -R 2000:2000 /opt/mattermost/volumes/mattermost
chown -R 70:70 /opt/mattermost/volumes/postgres
chmod 600 /opt/mattermost/.env

# ─── 7. Bring up the stack ──────────────────────────────────────────────────
docker compose -f /opt/mattermost/docker-compose.yml up -d

echo "===== Bootstrap complete at $(date -u) ====="
echo ""
echo "Stack is starting. Watch progress with:"
echo "  docker compose -f /opt/mattermost/docker-compose.yml logs -f"
echo ""
echo "Caddy will request a Let's Encrypt cert as soon as DNS resolves."
echo "Mattermost first boot takes ~60s after the image finishes pulling."
