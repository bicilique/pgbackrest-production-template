#!/usr/bin/env bash
# =============================================================================
# restore.sh  –  Restore PostgreSQL from a base backup + WAL archive
#
# Usage:
#   ./restore.sh [OPTIONS]
#
# Options:
#   --mode latest|pitr          Restore to latest state or a specific time
#   --target-time "TIMESTAMP"   ISO-8601 timestamp for PITR (e.g. "2024-01-15 14:30:00")
#   --backup-label LABEL        Use a specific base backup set (default: latest)
#   --source local|rustfs       Where to fetch the base backup from
#   --data-dir PATH             Target PGDATA directory (default: /var/lib/postgresql/data)
#   --dry-run                   Print plan without executing
#   --help
#
# Environment variables:
#   PGHOST, PGPORT, POSTGRES_USER, POSTGRES_PASSWORD
#   BASE_BACKUP_DIR, WAL_ARCHIVE_DIR
#   RUSTFS_ENDPOINT, RUSTFS_ACCESS_KEY, RUSTFS_SECRET_KEY
#   RUSTFS_BUCKET_WAL, RUSTFS_BUCKET_BASE
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
: "${PGHOST:=postgres}"
: "${PGPORT:=5432}"
: "${POSTGRES_USER:?}"
: "${POSTGRES_PASSWORD:?}"
: "${BASE_BACKUP_DIR:=/base_backups}"
: "${WAL_ARCHIVE_DIR:=/wal_archive}"
: "${RUSTFS_ENDPOINT:=http://rustfs:9000}"
: "${RUSTFS_ACCESS_KEY:?}"
: "${RUSTFS_SECRET_KEY:?}"
: "${RUSTFS_BUCKET_WAL:=pg-wal-archive}"
: "${RUSTFS_BUCKET_BASE:=pg-base-backups}"
: "${RUSTFS_REGION:=us-east-1}"

MODE="latest"
TARGET_TIME=""
BACKUP_LABEL=""
SOURCE="local"
DATA_DIR="/var/lib/postgresql/data"
DRY_RUN=false
STAGING_DIR="/tmp/pg_restore_staging_$(date +%s)"
LOG_PREFIX="[restore.sh]"

log()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") $*"; }
warn() { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") WARN: $*" >&2; }
die()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)         MODE="$2";          shift 2 ;;
        --target-time)  TARGET_TIME="$2";   shift 2 ;;
        --backup-label) BACKUP_LABEL="$2";  shift 2 ;;
        --source)       SOURCE="$2";        shift 2 ;;
        --data-dir)     DATA_DIR="$2";      shift 2 ;;
        --dry-run)      DRY_RUN=true;       shift ;;
        --help|-h)
            sed -n '2,30p' "$0"
            exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

[[ "${MODE}" =~ ^(latest|pitr)$ ]] || die "--mode must be 'latest' or 'pitr'"
[[ "${SOURCE}" =~ ^(local|rustfs)$ ]] || die "--source must be 'local' or 'rustfs'"
[ "${MODE}" = "pitr" ] && [ -z "${TARGET_TIME}" ] && die "--target-time is required for PITR mode"

export AWS_ACCESS_KEY_ID="${RUSTFS_ACCESS_KEY}"
export AWS_SECRET_ACCESS_KEY="${RUSTFS_SECRET_KEY}"
AWS="aws --endpoint-url ${RUSTFS_ENDPOINT} --region ${RUSTFS_REGION}"

# ---------------------------------------------------------------------------
# Dry-run helper
# ---------------------------------------------------------------------------
run() {
    if [ "${DRY_RUN}" = "true" ]; then
        log "[DRY-RUN] Would run: $*"
    else
        "$@"
    fi
}

# ---------------------------------------------------------------------------
# Step 1: Resolve backup label
# ---------------------------------------------------------------------------
resolve_backup_label() {
    if [ -n "${BACKUP_LABEL}" ]; then
        log "Using specified backup label: ${BACKUP_LABEL}"
        return
    fi

    if [ "${SOURCE}" = "local" ]; then
        # Find most recent backup set directory
        BACKUP_LABEL=$(find "${BASE_BACKUP_DIR}" -maxdepth 1 -mindepth 1 \
            -type d -name "base_backup_*" \
            | sort | tail -n1 | xargs basename 2>/dev/null) \
            || die "No local base backup sets found in ${BASE_BACKUP_DIR}"
    else
        # List from RustFS and pick latest
        BACKUP_LABEL=$( ${AWS} s3 ls "s3://${RUSTFS_BUCKET_BASE}/base_backups/" \
            | awk '{print $NF}' \
            | grep '\.tar\.gz$' \
            | sort | tail -n1 \
            | sed 's/\.tar\.gz$//' ) \
            || die "No base backups found in RustFS bucket ${RUSTFS_BUCKET_BASE}"
    fi

    [ -n "${BACKUP_LABEL}" ] || die "Could not resolve a backup label."
    log "Resolved backup label: ${BACKUP_LABEL}"
}

# ---------------------------------------------------------------------------
# Step 2: Fetch base backup
# ---------------------------------------------------------------------------
fetch_base_backup() {
    log "Fetching base backup: ${BACKUP_LABEL} from ${SOURCE} …"
    mkdir -p "${STAGING_DIR}"

    if [ "${SOURCE}" = "local" ]; then
        ARCHIVE="${BASE_BACKUP_DIR}/${BACKUP_LABEL}.tar.gz"
        [ -f "${ARCHIVE}" ] || die "Archive not found: ${ARCHIVE}"
        run tar -xzf "${ARCHIVE}" -C "${STAGING_DIR}"
    else
        S3_ARCHIVE="s3://${RUSTFS_BUCKET_BASE}/base_backups/${BACKUP_LABEL}.tar.gz"
        log "Downloading from RustFS: ${S3_ARCHIVE} …"
        run ${AWS} s3 cp "${S3_ARCHIVE}" "${STAGING_DIR}/${BACKUP_LABEL}.tar.gz"
        run tar -xzf "${STAGING_DIR}/${BACKUP_LABEL}.tar.gz" -C "${STAGING_DIR}"
    fi

    EXTRACTED_DIR="${STAGING_DIR}/${BACKUP_LABEL}"
    if [ "${DRY_RUN}" = "false" ]; then
        [ -d "${EXTRACTED_DIR}" ] || die "Extraction failed: ${EXTRACTED_DIR} not found"
        log "Base backup extracted to: ${EXTRACTED_DIR}"
    else
        log "[DRY-RUN] Would extract to: ${EXTRACTED_DIR}"
        EXTRACTED_DIR="${BASE_BACKUP_DIR}/${BACKUP_LABEL}"  # point to existing dir for dry-run planning
    fi
}

# ---------------------------------------------------------------------------
# Step 3: Ensure WAL archive is available
# ---------------------------------------------------------------------------
ensure_wal_archive() {
    if [ "${SOURCE}" = "rustfs" ]; then
        log "Syncing WAL archive from RustFS …"
        run mkdir -p "${WAL_ARCHIVE_DIR}"
        run ${AWS} s3 sync \
            "s3://${RUSTFS_BUCKET_WAL}/wal/" \
            "${WAL_ARCHIVE_DIR}/" \
            --no-progress 2>&1 | sed "s/^/${LOG_PREFIX} [wal-sync] /"
        log "WAL archive synced."
    else
        log "Using local WAL archive: ${WAL_ARCHIVE_DIR}"
        [ -d "${WAL_ARCHIVE_DIR}" ] || die "WAL archive directory not found: ${WAL_ARCHIVE_DIR}"
    fi
}

# ---------------------------------------------------------------------------
# Step 4: Stop PostgreSQL if running
# ---------------------------------------------------------------------------
stop_postgres() {
    if pg_ctl -D "${DATA_DIR}" status &>/dev/null 2>&1; then
        log "Stopping PostgreSQL …"
        run pg_ctl -D "${DATA_DIR}" -m fast stop
        sleep 2
    else
        log "PostgreSQL is not running (or pg_ctl not applicable here)."
    fi
}

# ---------------------------------------------------------------------------
# Step 5: Swap PGDATA
# ---------------------------------------------------------------------------
swap_pgdata() {
    log "Preparing PGDATA directory …"

    if [ -d "${DATA_DIR}" ] && [ "$(ls -A "${DATA_DIR}")" ]; then
        BACKUP_OLD="${DATA_DIR}_old_$(date +%s)"
        log "Backing up existing PGDATA to: ${BACKUP_OLD}"
        run mv "${DATA_DIR}" "${BACKUP_OLD}"
    fi

    run mkdir -p "${DATA_DIR}"

    log "Restoring base backup into ${DATA_DIR} …"
    # pg_basebackup with tar format creates base.tar.gz [+ pg_wal.tar.gz]
    run tar -xzf "${EXTRACTED_DIR}/base.tar.gz" -C "${DATA_DIR}"

    # Restore tablespaces if any (additional .tar.gz files in backup dir)
    for tblspc in "${EXTRACTED_DIR}"/*.tar.gz; do
        fname=$(basename "${tblspc}")
        [ "${fname}" = "base.tar.gz" ] && continue
        [ "${fname}" = "pg_wal.tar.gz" ] && continue
        log "  Restoring tablespace: ${fname}"
        run tar -xzf "${tblspc}" -C "$(dirname "${DATA_DIR}")/ts_$(basename "${tblspc}" .tar.gz)"
    done

    run chmod 700 "${DATA_DIR}"
}

# ---------------------------------------------------------------------------
# Step 6: Write recovery configuration
# ---------------------------------------------------------------------------
write_recovery_config() {
    log "Writing recovery configuration …"

    RECOVERY_CONF="${DATA_DIR}/postgresql.auto.conf"

    if [ "${DRY_RUN}" = "true" ]; then
        log "[DRY-RUN] Would write restore_command + recovery_target_action to ${RECOVERY_CONF}"
        if [ "${MODE}" = "pitr" ]; then
            log "[DRY-RUN] Would write recovery_target_time = '${TARGET_TIME}' to ${RECOVERY_CONF}"
        fi
        log "[DRY-RUN] Would create ${DATA_DIR}/recovery.signal"
        return
    fi

    # postgresql.auto.conf carries recovery settings in PG12+
    {
        echo ""
        echo "# --- Recovery configuration (generated by restore.sh) ---"
        echo "restore_command = 'cp ${WAL_ARCHIVE_DIR}/%f %p'"
        echo "recovery_target_action = 'promote'"
    } >> "${RECOVERY_CONF}"

    if [ "${MODE}" = "pitr" ]; then
        echo "recovery_target_time = '${TARGET_TIME}'" >> "${RECOVERY_CONF}"
        echo "recovery_target_inclusive = 'true'"      >> "${RECOVERY_CONF}"
        log "PITR target: ${TARGET_TIME}"
    fi

    # Create recovery.signal (PG12+ mechanism)
    touch "${DATA_DIR}/recovery.signal"
    log "Recovery signal file created."
}

# ---------------------------------------------------------------------------
# Step 7: Print summary
# ---------------------------------------------------------------------------
print_summary() {
    echo ""
    echo "========================================"
    echo "  Restore Plan Summary"
    echo "========================================"
    echo "  Mode         : ${MODE}"
    [ "${MODE}" = "pitr" ] && echo "  Target time  : ${TARGET_TIME}"
    echo "  Backup label : ${BACKUP_LABEL}"
    echo "  Source       : ${SOURCE}"
    echo "  Data dir     : ${DATA_DIR}"
    echo "  WAL archive  : ${WAL_ARCHIVE_DIR}"
    echo "  Dry run      : ${DRY_RUN}"
    echo "========================================"
    echo ""
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    print_summary

    resolve_backup_label
    fetch_base_backup
    ensure_wal_archive
    stop_postgres
    swap_pgdata
    write_recovery_config

    if [ "${DRY_RUN}" = "false" ]; then
        log "Starting PostgreSQL in recovery mode …"
        log "Run: pg_ctl -D ${DATA_DIR} -l /tmp/pg_recovery.log start"
        log ""
        log "Monitor recovery progress with:"
        log "  tail -f /tmp/pg_recovery.log"
        log "  SELECT pg_is_in_recovery();"
        log ""
        log "Restore preparation complete ✓"
        log "Start PostgreSQL to begin WAL replay."
    else
        log "[DRY-RUN] Restore plan complete. No changes were made."
    fi

    # Cleanup staging
    if [ "${DRY_RUN}" = "false" ]; then
        rm -rf "${STAGING_DIR}"
    fi
}

main
