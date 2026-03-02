#!/usr/bin/env bash
# =============================================================================
# init-buckets.sh  –  Create required S3 buckets in RustFS on first start
# =============================================================================
set -euo pipefail

: "${RUSTFS_ENDPOINT:=http://rustfs:9000}"
: "${RUSTFS_ACCESS_KEY:?}"
: "${RUSTFS_SECRET_KEY:?}"
: "${RUSTFS_REGION:=us-east-1}"
: "${PGB_REPO1_S3_BUCKET:=pgbackrest-repo}"

LOG_PREFIX="[init-buckets]"
log()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") $*"; }
die()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") ERROR: $*" >&2; exit 1; }

export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY}"
export AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY}"
AWS="aws --endpoint-url ${RUSTFS_ENDPOINT} --region ${RUSTFS_REGION}"

create_bucket_if_missing() {
    local bucket="$1"
    if ${AWS} s3 ls "s3://${bucket}" &>/dev/null; then
        log "Bucket already exists: ${bucket}"
    else
        log "Creating bucket: ${bucket} …"
        ${AWS} s3 mb "s3://${bucket}"
        log "Bucket created: ${bucket} ✓"
    fi
}

log "Initialising RustFS buckets …"
create_bucket_if_missing "${PGB_REPO1_S3_BUCKET}"
log "All buckets ready ✓"
