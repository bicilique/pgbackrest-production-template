#!/usr/bin/env bash
# =============================================================================
# archive.sh  –  PostgreSQL WAL archive_command wrapper
#
# Called by PostgreSQL for every completed WAL segment:
#   archive_command = '/scripts/archive.sh %p %f'
#
# What it does:
#   1. Copy the WAL file to the local archive directory
#   2. Upload it to RustFS (S3-compatible) using aws-cli
#
# Environment variables (injected via docker-compose):
#   WAL_ARCHIVE_DIR      – local archive directory   (default: /wal_archive)
#   RUSTFS_ENDPOINT      – S3 endpoint URL
#   RUSTFS_ACCESS_KEY    – S3 access key
#   RUSTFS_SECRET_KEY    – S3 secret key
#   RUSTFS_BUCKET_WAL    – destination bucket
#   RUSTFS_REGION        – S3 region (default: us-east-1)
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Arguments provided by PostgreSQL
# ---------------------------------------------------------------------------
WAL_PATH="${1}"   # %p – full path to the WAL file
WAL_FILE="${2}"   # %f – WAL file name only

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
: "${WAL_ARCHIVE_DIR:=/wal_archive}"
: "${RUSTFS_ENDPOINT:=http://rustfs:9000}"
: "${RUSTFS_ACCESS_KEY:?RUSTFS_ACCESS_KEY must be set}"
: "${RUSTFS_SECRET_KEY:?RUSTFS_SECRET_KEY must be set}"
: "${RUSTFS_BUCKET_WAL:=pg-wal-archive}"
: "${RUSTFS_REGION:=us-east-1}"

LOG_PREFIX="[archive.sh]"
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

log()  { echo "${LOG_PREFIX} ${TIMESTAMP} $*"; }
warn() { echo "${LOG_PREFIX} ${TIMESTAMP} WARN: $*" >&2; }
die()  { echo "${LOG_PREFIX} ${TIMESTAMP} ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Validate input
# ---------------------------------------------------------------------------
[ -f "${WAL_PATH}" ] || die "WAL file not found: ${WAL_PATH}"
[ -n "${WAL_FILE}" ] || die "WAL file name is empty"

log "Archiving WAL segment: ${WAL_FILE}"

# ---------------------------------------------------------------------------
# 1. Copy to local archive directory
# ---------------------------------------------------------------------------
mkdir -p "${WAL_ARCHIVE_DIR}"
DEST_LOCAL="${WAL_ARCHIVE_DIR}/${WAL_FILE}"

if [ -f "${DEST_LOCAL}" ]; then
    log "Already archived locally: ${DEST_LOCAL} – skipping copy."
else
    cp "${WAL_PATH}" "${DEST_LOCAL}"
    log "Copied to local archive: ${DEST_LOCAL}"
fi

# ---------------------------------------------------------------------------
# 2. Upload to RustFS (S3-compatible)
# ---------------------------------------------------------------------------
S3_DEST="s3://${RUSTFS_BUCKET_WAL}/wal/${WAL_FILE}"

AWS_CMD="aws --endpoint-url ${RUSTFS_ENDPOINT} \
             --region ${RUSTFS_REGION} \
             s3 cp"

export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY}"
export AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY}"

log "Uploading to RustFS: ${S3_DEST} …"

RETRY=0
MAX_RETRIES=5
BACKOFF=2

while [ $RETRY -lt $MAX_RETRIES ]; do
    if ${AWS_CMD} "${WAL_PATH}" "${S3_DEST}" \
            --no-progress \
            --storage-class STANDARD 2>&1 | sed "s/^/${LOG_PREFIX} /"; then
        log "Upload successful: ${S3_DEST}"
        exit 0
    fi

    RETRY=$(( RETRY + 1 ))
    SLEEP=$(( BACKOFF ** RETRY ))
    warn "Upload attempt ${RETRY}/${MAX_RETRIES} failed. Retrying in ${SLEEP}s …"
    sleep "${SLEEP}"
done

die "Failed to upload WAL segment ${WAL_FILE} after ${MAX_RETRIES} attempts."
