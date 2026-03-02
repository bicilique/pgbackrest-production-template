#!/usr/bin/env bash
# =============================================================================
# base_backup.sh  –  Full base backup using pg_basebackup
#
# Usage:
#   ./base_backup.sh [--upload] [--label LABEL]
#
# What it does:
#   1. Runs pg_basebackup against the running PostgreSQL instance
#   2. Compresses the output (tar.gz)
#   3. Stores locally in BASE_BACKUP_DIR
#   4. Optionally uploads to RustFS
#   5. Enforces retention (removes old sets)
#
# Environment variables:
#   PGHOST, PGPORT, POSTGRES_USER, POSTGRES_PASSWORD
#   BASE_BACKUP_DIR, RUSTFS_*, BACKUP_RETENTION_COUNT
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
: "${PGHOST:=postgres}"
: "${PGPORT:=5432}"
: "${POSTGRES_USER:?POSTGRES_USER must be set}"
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD must be set}"
: "${BASE_BACKUP_DIR:=/base_backups}"
: "${RUSTFS_ENDPOINT:=http://rustfs:9000}"
: "${RUSTFS_ACCESS_KEY:?RUSTFS_ACCESS_KEY must be set}"
: "${RUSTFS_SECRET_KEY:?RUSTFS_SECRET_KEY must be set}"
: "${RUSTFS_BUCKET_BASE:=pg-base-backups}"
: "${RUSTFS_REGION:=us-east-1}"
: "${BACKUP_RETENTION_COUNT:=7}"

TIMESTAMP=$(date -u +"%Y%m%d_%H%M%SZ")
LOG_PREFIX="[base_backup]"
UPLOAD=false
LABEL="base_backup_${TIMESTAMP}"

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --upload)   UPLOAD=true;   shift ;;
        --label)    LABEL="$2";    shift 2 ;;
        --help|-h)
            echo "Usage: $0 [--upload] [--label LABEL]"
            exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
done

log()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") $*"; }
warn() { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") WARN: $*" >&2; }
die()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Prepare target directory
# ---------------------------------------------------------------------------
BACKUP_SET_DIR="${BASE_BACKUP_DIR}/${LABEL}"
mkdir -p "${BACKUP_SET_DIR}"
log "Target directory: ${BACKUP_SET_DIR}"

export PGPASSWORD="${POSTGRES_PASSWORD}"

# ---------------------------------------------------------------------------
# 1. Run pg_basebackup
# ---------------------------------------------------------------------------
log "Starting pg_basebackup (label=${LABEL}) …"

pg_basebackup \
    --host="${PGHOST}" \
    --port="${PGPORT}" \
    --username="${POSTGRES_USER}" \
    --pgdata="${BACKUP_SET_DIR}" \
    --format=tar \
    --gzip \
    --compress=6 \
    --wal-method=stream \
    --checkpoint=fast \
    --label="${LABEL}" \
    --progress \
    --verbose 2>&1 | sed "s/^/${LOG_PREFIX} [pg_basebackup] /"

log "pg_basebackup finished."

# ---------------------------------------------------------------------------
# 2. Write metadata file
# ---------------------------------------------------------------------------
META_FILE="${BACKUP_SET_DIR}/backup.meta"
cat > "${META_FILE}" <<-EOF
label=${LABEL}
timestamp=${TIMESTAMP}
host=${PGHOST}
port=${PGPORT}
user=${POSTGRES_USER}
format=tar+gz
created_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
EOF
log "Metadata written: ${META_FILE}"

# ---------------------------------------------------------------------------
# 3. Create a tarball of the entire backup set for easier transport
# ---------------------------------------------------------------------------
ARCHIVE_NAME="${LABEL}.tar.gz"
ARCHIVE_PATH="${BASE_BACKUP_DIR}/${ARCHIVE_NAME}"
log "Creating archive: ${ARCHIVE_PATH} …"
tar -czf "${ARCHIVE_PATH}" -C "${BASE_BACKUP_DIR}" "${LABEL}"
log "Archive created: ${ARCHIVE_PATH} ($(du -sh "${ARCHIVE_PATH}" | cut -f1))"

# ---------------------------------------------------------------------------
# 4. Upload to RustFS (optional)
# ---------------------------------------------------------------------------
if [ "${UPLOAD}" = "true" ]; then
    S3_DEST="s3://${RUSTFS_BUCKET_BASE}/base_backups/${ARCHIVE_NAME}"
    export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY}"
    export AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY}"

    log "Uploading to RustFS: ${S3_DEST} …"
    aws --endpoint-url "${RUSTFS_ENDPOINT}" \
        --region "${RUSTFS_REGION}" \
        s3 cp "${ARCHIVE_PATH}" "${S3_DEST}" \
        --no-progress 2>&1 | sed "s/^/${LOG_PREFIX} [upload] /"
    log "Upload complete: ${S3_DEST}"

    # Also upload the metadata file
    aws --endpoint-url "${RUSTFS_ENDPOINT}" \
        --region "${RUSTFS_REGION}" \
        s3 cp "${META_FILE}" "s3://${RUSTFS_BUCKET_BASE}/base_backups/${LABEL}.meta" \
        --no-progress
fi

# ---------------------------------------------------------------------------
# 5. Retention – remove old backup sets
# ---------------------------------------------------------------------------
log "Enforcing retention (keep last ${BACKUP_RETENTION_COUNT} sets) …"

# List all backup set directories, sorted oldest first
BACKUP_SETS=()
while IFS= read -r -d '' dir; do
    BACKUP_SETS+=("$dir")
done < <(find "${BASE_BACKUP_DIR}" -maxdepth 1 -mindepth 1 -type d -name "base_backup_*" -print0 | sort -z)

TOTAL=${#BACKUP_SETS[@]}
TO_REMOVE=$(( TOTAL - BACKUP_RETENTION_COUNT ))

if [ ${TO_REMOVE} -gt 0 ]; then
    log "Removing ${TO_REMOVE} old backup set(s) …"
    for (( i=0; i<TO_REMOVE; i++ )); do
        OLD_SET="${BACKUP_SETS[$i]}"
        OLD_ARCHIVE="${BASE_BACKUP_DIR}/$(basename "${OLD_SET}").tar.gz"
        log "  Removing: ${OLD_SET}"
        rm -rf "${OLD_SET}"
        [ -f "${OLD_ARCHIVE}" ] && rm -f "${OLD_ARCHIVE}" && log "  Removed archive: ${OLD_ARCHIVE}"
    done
else
    log "No sets to remove (total=${TOTAL}, retention=${BACKUP_RETENTION_COUNT})."
fi

log "Base backup complete ✓  (${LABEL})"
