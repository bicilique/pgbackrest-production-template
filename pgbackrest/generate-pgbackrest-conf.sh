#!/usr/bin/env bash
# =============================================================================
# generate-pgbackrest-conf.sh
# Generates /etc/pgbackrest/pgbackrest.conf from environment variables.
#
# Called by both postgres and backup-service entrypoints.
#
# IMPORTANT: Environment variables use the PGB_ prefix (not PGBACKREST_) to
#            prevent pgBackRest from auto-reading them as CLI options.
#
# Architecture:
#   postgres container  – runs ALL pgBackRest database commands:
#                         archive-push, archive-get, stanza-create, backup, restore
#   backup-service      – runs ONLY repo-level commands (no pg1-host needed):
#                         info, repo-ls (monitoring sidecar)
# =============================================================================
set -euo pipefail

LOG_PREFIX="[pgbackrest-conf]"
log() { echo "${LOG_PREFIX} $*"; }

# ---------------------------------------------------------------------------
# Environment variables with defaults  (PGB_ prefix)
# ---------------------------------------------------------------------------
: "${PGDATA:=/var/lib/postgresql/data}"
: "${PGPORT:=5432}"

# S3 / RustFS (via TLS proxy)
: "${PGB_REPO1_S3_ENDPOINT:=s3-proxy}"
: "${PGB_REPO1_S3_BUCKET:=pgbackrest-repo}"
: "${PGB_REPO1_S3_REGION:=us-east-1}"
: "${PGB_REPO1_S3_KEY:?PGB_REPO1_S3_KEY must be set}"
: "${PGB_REPO1_S3_KEY_SECRET:?PGB_REPO1_S3_KEY_SECRET must be set}"
: "${PGB_REPO1_PATH:=/repo1}"
: "${PGB_REPO1_STORAGE_PORT:=443}"

# Encryption
: "${PGB_REPO1_CIPHER_TYPE:=aes-256-cbc}"
: "${PGB_REPO1_CIPHER_PASS:?PGB_REPO1_CIPHER_PASS must be set}"

# Compression
: "${PGB_COMPRESS_TYPE:=zst}"
: "${PGB_COMPRESS_LEVEL:=3}"

# Retention
: "${PGB_REPO1_RETENTION_FULL:=4}"
: "${PGB_REPO1_RETENTION_DIFF:=7}"

# Performance
: "${PGB_PROCESS_MAX:=2}"

# Stanza name
: "${PGB_STANZA:=appdb}"

# ---------------------------------------------------------------------------
# Generate config
# ---------------------------------------------------------------------------
CONF_DIR="/etc/pgbackrest"
CONF_FILE="${CONF_DIR}/pgbackrest.conf"

mkdir -p "${CONF_DIR}" "${CONF_DIR}/conf.d"
mkdir -p /var/log/pgbackrest /var/lib/postgresql/pgbackrest-spool

cat > "${CONF_FILE}" << EOF
# =============================================================================
# pgBackRest Configuration (auto-generated)
# =============================================================================

[${PGB_STANZA}]
pg1-path=${PGDATA}
pg1-port=${PGPORT}
pg1-database=postgres

[global]
# ---- Repository: RustFS (S3-compatible via TLS proxy) ----
repo1-type=s3
repo1-s3-endpoint=${PGB_REPO1_S3_ENDPOINT}
repo1-s3-bucket=${PGB_REPO1_S3_BUCKET}
repo1-s3-region=${PGB_REPO1_S3_REGION}
repo1-s3-key=${PGB_REPO1_S3_KEY}
repo1-s3-key-secret=${PGB_REPO1_S3_KEY_SECRET}
repo1-s3-uri-style=path
repo1-storage-port=${PGB_REPO1_STORAGE_PORT}
repo1-storage-verify-tls=n
repo1-path=${PGB_REPO1_PATH}

# ---- Encryption (AES-256-CBC) ----
repo1-cipher-type=${PGB_REPO1_CIPHER_TYPE}
repo1-cipher-pass=${PGB_REPO1_CIPHER_PASS}

# ---- Compression (Zstandard) ----
compress-type=${PGB_COMPRESS_TYPE}
compress-level=${PGB_COMPRESS_LEVEL}

# ---- File Bundling + Block Incremental ----
repo1-bundle=y
repo1-block=y

# ---- Retention ----
repo1-retention-full=${PGB_REPO1_RETENTION_FULL}
repo1-retention-diff=${PGB_REPO1_RETENTION_DIFF}

# ---- Performance ----
process-max=${PGB_PROCESS_MAX}
start-fast=y

# ---- Logging ----
log-level-console=info
log-level-file=detail
log-path=/var/log/pgbackrest

# ---- Async Archiving ----
archive-async=y
spool-path=/var/lib/postgresql/pgbackrest-spool

[global:archive-push]
compress-level=3
process-max=2

[global:archive-get]
process-max=2
EOF

# Fix ownership for postgres user if running as root
if [ "$(id -u)" = "0" ]; then
    chown -R postgres:postgres "${CONF_DIR}" /var/log/pgbackrest /var/lib/postgresql/pgbackrest-spool 2>/dev/null || true
fi

log "Configuration written to ${CONF_FILE}"
log "  Stanza     : ${PGB_STANZA}"
log "  Repository : s3://${PGB_REPO1_S3_BUCKET}${PGB_REPO1_PATH}"
log "  Endpoint   : ${PGB_REPO1_S3_ENDPOINT}:${PGB_REPO1_STORAGE_PORT}"
log "  Encryption : ${PGB_REPO1_CIPHER_TYPE}"
log "  Compression: ${PGB_COMPRESS_TYPE} (level ${PGB_COMPRESS_LEVEL})"
log "  Bundling   : yes"
log "  Block Incr : yes"
log "  Retention  : ${PGB_REPO1_RETENTION_FULL} full / ${PGB_REPO1_RETENTION_DIFF} diff"
