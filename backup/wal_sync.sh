#!/usr/bin/env bash
# =============================================================================
# wal_sync.sh  –  Sync local WAL archive to RustFS
#
# Runs every 5 minutes via cron.
# Uploads any WAL files in WAL_ARCHIVE_DIR that are not yet in RustFS.
# =============================================================================
set -euo pipefail

: "${WAL_ARCHIVE_DIR:=/wal_archive}"
: "${RUSTFS_ENDPOINT:=http://rustfs:9000}"
: "${RUSTFS_ACCESS_KEY:?}"
: "${RUSTFS_SECRET_KEY:?}"
: "${RUSTFS_BUCKET_WAL:=pg-wal-archive}"
: "${RUSTFS_REGION:=us-east-1}"

LOG_PREFIX="[wal_sync]"
log()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") $*"; }
die()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") ERROR: $*" >&2; exit 1; }

export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY}"
export AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY}"
AWS="aws --endpoint-url ${RUSTFS_ENDPOINT} --region ${RUSTFS_REGION}"

[ -d "${WAL_ARCHIVE_DIR}" ] || { log "WAL archive dir not found – skipping."; exit 0; }

SYNCED=0
FAILED=0

for wal_file in "${WAL_ARCHIVE_DIR}"/*; do
    [ -f "${wal_file}" ] || continue
    fname=$(basename "${wal_file}")
    s3_key="s3://${RUSTFS_BUCKET_WAL}/wal/${fname}"

    # Skip if already uploaded (check existence)
    if ${AWS} s3 ls "${s3_key}" &>/dev/null; then
        continue
    fi

    if ${AWS} s3 cp "${wal_file}" "${s3_key}" --no-progress &>/dev/null; then
        SYNCED=$(( SYNCED + 1 ))
    else
        FAILED=$(( FAILED + 1 ))
        log "  WARN: Failed to upload ${fname}"
    fi
done

log "WAL sync complete – uploaded=${SYNCED}, failed=${FAILED}"
