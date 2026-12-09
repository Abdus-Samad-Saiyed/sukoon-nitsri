#!/usr/bin/env bash
set -euo pipefail

# Daily PostgreSQL backup for Sukoon @ NITSRI (7-day retention)
# Example crontab entry (02:30 IST / 21:00 UTC):
#   0 21 * * * /opt/sukoon/deploy/scripts/backup-db.sh >> /var/log/sukoon-backup.log 2>&1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
BACKUP_DIR="${BACKUP_DIR:-${REPO_DIR}/data/backups}"
RETENTION_DAYS="${RETENTION_DAYS:-7}"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"

mkdir -p "${BACKUP_DIR}"
cd "${REPO_DIR}"

if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

DB_USER="${DATABASE_USER:-hcw}"
DB_NAME="${DATABASE_NAME:-hcw}"
OUT_FILE="${BACKUP_DIR}/sukoon_${TIMESTAMP}.sql.gz"

docker compose exec -T db pg_dump -U "${DB_USER}" -d "${DB_NAME}" | gzip -9 > "${OUT_FILE}"
find "${BACKUP_DIR}" -type f -name 'sukoon_*.sql.gz' -mtime +"${RETENTION_DAYS}" -delete

echo "[${TIMESTAMP}] Backup written to ${OUT_FILE}"
