#!/usr/bin/env bash
# Nightly backup: pg_dump + tar of mattermost data dir → DigitalOcean Spaces.
# Install host cron entry: 0 3 * * * /opt/mattermost/scripts/backup.sh >> /var/log/mm-backup.log 2>&1

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Load .env into the environment.
if [[ ! -f .env ]]; then
  echo "ERROR: .env not found in $ROOT" >&2
  exit 1
fi
# shellcheck disable=SC1091
set -a; source .env; set +a

if [[ -z "${BACKUP_BUCKET:-}" || -z "${SPACES_KEY:-}" || -z "${SPACES_SECRET:-}" ]]; then
  echo "Backups disabled — missing BACKUP_BUCKET / SPACES_KEY / SPACES_SECRET in .env" >&2
  exit 0
fi

DATE="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

# 1. Postgres dump
echo "[$(date -u)] Dumping postgres..."
docker compose exec -T postgres pg_dump -U mmuser -d mattermost --format=custom \
  > "$TMPDIR/mattermost-$DATE.dump"

# 2. Mattermost data tar (uploads, plugins, config). Skip logs.
echo "[$(date -u)] Archiving mattermost data..."
tar -czf "$TMPDIR/mm-data-$DATE.tar.gz" \
  -C volumes/mattermost \
  --exclude='logs' \
  --exclude='bleve-indexes' \
  config data plugins client-plugins

# 3. Upload via s3cmd (configure once with: s3cmd --configure)
#    Or use aws cli with --endpoint-url=$SPACES_ENDPOINT.
ENDPOINT="${SPACES_ENDPOINT:-https://nyc3.digitaloceanspaces.com}"

echo "[$(date -u)] Uploading to s3://$BACKUP_BUCKET/..."
for f in "$TMPDIR"/*; do
  fname="$(basename "$f")"
  curl -fsS -X PUT \
    -T "$f" \
    -H "Host: $BACKUP_BUCKET.${ENDPOINT#https://}" \
    --aws-sigv4 "aws:amz:${SPACES_REGION:-nyc3}:s3" \
    --user "$SPACES_KEY:$SPACES_SECRET" \
    "$ENDPOINT/$BACKUP_BUCKET/$fname"
done

echo "[$(date -u)] Backup complete: $(ls -lh "$TMPDIR" | tail -n +2)"
