#!/usr/bin/env bash
# =============================================================================
# scheduler.sh  –  pgBackRest Backup Monitor / Sidecar
#
# Runs inside the backup-service container.
# Generates pgBackRest config and provides a monitoring & management endpoint.
#
# Architecture:
#   - The postgres container handles ALL pgBackRest operations
#     (archive-push, stanza-create, backup, restore) because pgBackRest
#     requires direct filesystem access to PGDATA.
#   - This backup-service provides:
#     1. pgBackRest info/repo-ls (repository monitoring)
#     2. Stanza create/upgrade attempt (idempotent, will fail gracefully if
#        pgBackRest can't reach pg — that's OK, postgres handles it)
#     3. A health check endpoint (cron process keeps running)
#
# Environment variables:
#   PGB_STANZA         – stanza name (default: appdb)
#   All PGB_* vars for S3/encryption/compression
# =============================================================================
set -euo pipefail

: "${PGB_STANZA:=appdb}"
: "${PGHOST:=postgres}"
: "${PGPORT:=5432}"
: "${POSTGRES_USER:=pgadmin}"
: "${POSTGRES_PASSWORD:=}"

LOG_PREFIX="[backup-monitor]"
log()  { echo "${LOG_PREFIX} $(date -u +"%Y-%m-%dT%H:%M:%SZ") $*"; }

# ---------------------------------------------------------------------------
# 1. Generate pgBackRest configuration
# ---------------------------------------------------------------------------
generate_config() {
    log "Generating pgBackRest configuration …"
    bash /scripts/generate-pgbackrest-conf.sh
}

# ---------------------------------------------------------------------------
# 2. Wait for PostgreSQL
# ---------------------------------------------------------------------------
wait_for_postgres() {
    log "Waiting for PostgreSQL to be ready …"
    export PGPASSWORD="${POSTGRES_PASSWORD}"
    for i in $(seq 1 60); do
        if pg_isready -h "${PGHOST}" -p "${PGPORT}" -U "${POSTGRES_USER}" &>/dev/null; then
            log "PostgreSQL is ready ✓"
            return 0
        fi
        log "  Attempt ${i}/60 – waiting 3s …"
        sleep 3
    done
    log "WARNING: PostgreSQL not reachable after 180s."
    return 1
}

# ---------------------------------------------------------------------------
# 3. Install monitoring crontab
# ---------------------------------------------------------------------------
install_crontab() {
    log "Installing monitoring crontab …"

    local cron_file="/var/spool/cron/crontabs/root"
    mkdir -p /var/spool/cron/crontabs

    cat > "${cron_file}" << EOF
# pgBackRest Repository Info (every 30 minutes)
*/30 * * * *  pgbackrest --stanza=${PGB_STANZA} info >> /var/log/pgbackrest-cron.log 2>&1
EOF

    chmod 600 "${cron_file}"
    log "Monitoring crontab installed."
}

# ---------------------------------------------------------------------------
# 4. Print initial repo status
# ---------------------------------------------------------------------------
show_status() {
    log "Checking pgBackRest repository status …"
    pgbackrest --stanza="${PGB_STANZA}" info 2>&1 || {
        log "Repository info not available yet (stanza may not be created)."
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    log "pgBackRest backup monitor starting …"

    generate_config
    install_crontab

    if wait_for_postgres; then
        show_status
    fi

    # Create log files
    touch /var/log/pgbackrest-cron.log
    chmod 644 /var/log/pgbackrest-cron.log

    log "Starting cron daemon for monitoring …"
    tail -F /var/log/pgbackrest-cron.log &

    # Use Debian cron or busybox crond
    if command -v cron &>/dev/null; then
        exec cron -f -L 4
    elif command -v busybox &>/dev/null && busybox crond --help 2>&1 | grep -q 'crond'; then
        exec busybox crond -f -l 8 -L /proc/1/fd/1
    else
        log "ERROR: No cron daemon found!"
        # Keep container running for monitoring
        exec tail -f /var/log/pgbackrest-cron.log
    fi
}

main
