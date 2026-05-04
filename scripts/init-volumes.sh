#!/usr/bin/env bash
# Create volume directories with the right ownership for Mattermost (uid:gid 2000:2000).
# Run once after cloning, before `docker compose up`.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Mattermost subdirs
mkdir -p \
  volumes/postgres \
  volumes/mattermost/config \
  volumes/mattermost/data \
  volumes/mattermost/logs \
  volumes/mattermost/plugins \
  volumes/mattermost/client-plugins \
  volumes/mattermost/bleve-indexes \
  volumes/caddy/data \
  volumes/caddy/config

# Mattermost containers run as uid:gid 2000:2000.
# Postgres alpine runs as uid 70 (postgres user inside the container).
if command -v sudo >/dev/null 2>&1; then
  sudo chown -R 2000:2000 volumes/mattermost
  sudo chown -R 70:70 volumes/postgres
else
  chown -R 2000:2000 volumes/mattermost
  chown -R 70:70 volumes/postgres
fi

echo "Volume directories created under $ROOT/volumes"
echo "Next: cp .env.example .env && \$EDITOR .env && docker compose up -d"
