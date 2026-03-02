#!/usr/bin/env bash
# =============================================================================
# docker-entrypoint-custom.sh
# Generates pgBackRest config, injects WAL archiving via pgBackRest,
# installs backup cron, then delegates to the official postgres
# docker-entrypoint.sh.
# =============================================================================
set -euo pipefail

LOG_PREFIX="[pg-entrypoint]"
log() { echo "${LOG_PREFIX} $*"; }

PGDATA="${PGDATA:-/var/lib/postgresql/data}"
SCRIPTS_DIR="/scripts"

: "${PGB_STANZA:=appdb}"
: "${BACKUP_CRON_SCHEDULE:=0 2 * * 1-6}"
: "${BACKUP_FULL_CRON_SCHEDULE:=0 2 * * 0}"

# ---------------------------------------------------------------------------
# 1. Generate pgBackRest configuration
# ---------------------------------------------------------------------------
log "Generating pgBackRest configuration …"
bash /scripts/generate-pgbackrest-conf.sh

# ---------------------------------------------------------------------------
# 1b. Fix ownership of ALL pgBackRest directories (entrypoint runs as root)
# ---------------------------------------------------------------------------
mkdir -p /tmp/pgbackrest /var/log/pgbackrest /var/lib/postgresql/pgbackrest-spool /etc/pgbackrest
chown -R postgres:postgres /tmp/pgbackrest /var/log/pgbackrest /var/lib/postgresql/pgbackrest-spool /etc/pgbackrest
chmod -R 770 /var/lib/postgresql/pgbackrest-spool

# ---------------------------------------------------------------------------
# 2. Hook 01: copy custom pg_hba.conf into PGDATA after initdb
# ---------------------------------------------------------------------------
INITDB_HOOKS_DIR="/docker-entrypoint-initdb.d"

cat > "${INITDB_HOOKS_DIR}/01-pg_hba.sh" << 'HOOK'
#!/usr/bin/env bash
set -euo pipefail
PGDATA="${PGDATA:-/var/lib/postgresql/data}"
echo "[pg_hba] Installing custom pg_hba.conf ..."
cp /etc/postgresql/pg_hba.conf "${PGDATA}/pg_hba.conf"
chmod 600 "${PGDATA}/pg_hba.conf"
chown postgres:postgres "${PGDATA}/pg_hba.conf"
echo "[pg_hba] Done."
HOOK
chmod +x "${INITDB_HOOKS_DIR}/01-pg_hba.sh"
log "pg_hba.conf hook registered."

# ---------------------------------------------------------------------------
# 3. Hook 02: Create 'postgres' role for pgBackRest compatibility
#    pgBackRest connects via local socket as OS user 'postgres' which maps
#    to the DB role 'postgres'. Since POSTGRES_USER is 'pgadmin', we need
#    to create this role explicitly.
# ---------------------------------------------------------------------------
cat > "${INITDB_HOOKS_DIR}/02-create-pgbackrest-role.sh" << 'HOOK'
#!/usr/bin/env bash
set -euo pipefail
echo "[pgbackrest-role] Creating 'postgres' superuser role for pgBackRest ..."
# pgBackRest connects via local socket as OS user 'postgres', which requires
# a matching PostgreSQL role. Create it if POSTGRES_USER != postgres.
if [ "${POSTGRES_USER}" != "postgres" ]; then
    psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${POSTGRES_DB:-${POSTGRES_USER}}" -c \
        "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'postgres'" | grep -q 1 || \
    psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${POSTGRES_DB:-${POSTGRES_USER}}" -c \
        "CREATE ROLE postgres WITH LOGIN SUPERUSER;"
    echo "[pgbackrest-role] Role 'postgres' created ✓"
else
    echo "[pgbackrest-role] POSTGRES_USER is already 'postgres', no action needed."
fi
HOOK
chmod +x "${INITDB_HOOKS_DIR}/02-create-pgbackrest-role.sh"
log "pgBackRest role creation hook registered."

# ---------------------------------------------------------------------------
# 4. Hook 03: WAL config with pgBackRest archive_command
# ---------------------------------------------------------------------------
cat > "${INITDB_HOOKS_DIR}/03-wal-config.sh" << 'HOOK'
#!/usr/bin/env bash
set -euo pipefail
PGDATA="${PGDATA:-/var/lib/postgresql/data}"
PGB_STANZA="${PGB_STANZA:-appdb}"

echo "[wal-config] Appending WAL archiving settings (pgBackRest) to postgresql.conf ..."

# Remove any previous archive_command to avoid duplicates
sed -i '/^archive_command/d' "${PGDATA}/postgresql.conf" 2>/dev/null || true
sed -i '/^archive_mode/d' "${PGDATA}/postgresql.conf" 2>/dev/null || true
sed -i '/^wal_level/d' "${PGDATA}/postgresql.conf" 2>/dev/null || true

cat >> "${PGDATA}/postgresql.conf" << PGCONF

# ---- WAL Archiving via pgBackRest (injected by docker-entrypoint-custom.sh) ----
wal_level = replica
archive_mode = on
archive_command = 'pgbackrest --stanza=${PGB_STANZA} archive-push %p'
archive_timeout = 300
wal_compression = on
wal_buffers = 16MB
max_wal_size = 4GB
min_wal_size = 1GB
checkpoint_completion_target = 0.9
log_lock_waits = on
log_min_duration_statement = 1000
log_checkpoints = on
log_connections = on
log_disconnections = on
PGCONF

echo "[wal-config] postgresql.conf updated with pgBackRest archive_command."
HOOK
chmod +x "${INITDB_HOOKS_DIR}/03-wal-config.sh"
log "WAL config hook registered."

# ---------------------------------------------------------------------------
# 6. Hook 04: Placeholder for pgBackRest stanza (deferred to background)
# ---------------------------------------------------------------------------
cat > "${INITDB_HOOKS_DIR}/04-pgbackrest-stanza.sh" << 'HOOK'
#!/usr/bin/env bash
set -euo pipefail
PGBACKREST_STANZA="${PGB_STANZA:-appdb}"

echo "[pgbackrest-stanza] Will attempt stanza creation after full DB startup (background)."
# During initdb, postgres is available via socket but pgBackRest stanza-create
# can be temperamental. We'll defer to the background process.
HOOK
chmod +x "${INITDB_HOOKS_DIR}/04-pgbackrest-stanza.sh"
log "pgBackRest stanza hook registered."

# ---------------------------------------------------------------------------
# 5. Install backup cron (runs as postgres user)
# ---------------------------------------------------------------------------
install_backup_cron() {
    log "Installing pgBackRest backup cron …"

    local cron_file="/var/spool/cron/crontabs/postgres"
    mkdir -p /var/spool/cron/crontabs

    cat > "${cron_file}" << EOF
# pgBackRest Full Backup (Sunday)
${BACKUP_FULL_CRON_SCHEDULE}  pgbackrest --stanza=${PGB_STANZA} --type=full backup >> /var/log/pgbackrest-cron.log 2>&1

# pgBackRest Differential Backup (Mon-Sat)
${BACKUP_CRON_SCHEDULE}  pgbackrest --stanza=${PGB_STANZA} --type=diff backup >> /var/log/pgbackrest-cron.log 2>&1
EOF

    chmod 600 "${cron_file}"
    chown postgres:crontab "${cron_file}" 2>/dev/null || chown postgres:postgres "${cron_file}" 2>/dev/null || true
    touch /var/log/pgbackrest-cron.log
    chown postgres:postgres /var/log/pgbackrest-cron.log

    log "  Full backup : ${BACKUP_FULL_CRON_SCHEDULE}"
    log "  Diff backup : ${BACKUP_CRON_SCHEDULE}"
}

install_backup_cron

# Start cron daemon in background
if command -v cron &>/dev/null; then
    cron
    log "Cron daemon started."
elif command -v crond &>/dev/null; then
    crond
    log "Crond daemon started."
fi

# ---------------------------------------------------------------------------
# 6. Background stanza creation (waits for postgres to be fully up)
# ---------------------------------------------------------------------------
(
    sleep 10  # Wait for postgres to fully start
    for attempt in $(seq 1 30); do
        if su -s /bin/bash postgres -c "pg_isready -q" 2>/dev/null; then
            echo "[pgbackrest-init] PostgreSQL is ready, creating stanza (attempt ${attempt})..."
            if su -s /bin/bash postgres -c "pgbackrest --stanza=${PGB_STANZA} --log-level-console=info stanza-create" 2>&1; then
                echo "[pgbackrest-init] Stanza '${PGB_STANZA}' created ✓"
                # Fix spool directory ownership after stanza-create populates it
                chown -R postgres:postgres /var/lib/postgresql/pgbackrest-spool /var/log/pgbackrest /tmp/pgbackrest 2>/dev/null || true
                chmod -R 770 /var/lib/postgresql/pgbackrest-spool 2>/dev/null || true
                # Run an initial check
                su -s /bin/bash postgres -c "pgbackrest --stanza=${PGB_STANZA} check" 2>&1 && \
                    echo "[pgbackrest-init] pgBackRest check passed ✓" || \
                    echo "[pgbackrest-init] pgBackRest check had warnings (may be normal on first start)"
                break
            else
                echo "[pgbackrest-init] stanza-create attempt ${attempt} failed, retrying in 5s..."
            fi
        else
            echo "[pgbackrest-init] Waiting for PostgreSQL (attempt ${attempt})..."
        fi
        sleep 5
    done
) &

log "Delegating to official postgres entrypoint ..."

# Delegate to the official entrypoint
exec /usr/local/bin/docker-entrypoint.sh postgres \
    -c max_connections="${PG_MAX_CONNECTIONS:-300}" \
    -c shared_buffers="${PG_SHARED_BUFFERS:-2GB}" \
    -c effective_cache_size="${PG_EFFECTIVE_CACHE_SIZE:-6GB}" \
    -c maintenance_work_mem="${PG_MAINTENANCE_WORK_MEM:-512MB}" \
    -c work_mem="${PG_WORK_MEM:-32MB}" \
    -c max_worker_processes="${PG_MAX_WORKER_PROCESSES:-8}" \
    -c max_parallel_workers_per_gather="${PG_MAX_PARALLEL_WORKERS_PER_GATHER:-4}" \
    -c max_parallel_workers="${PG_MAX_PARALLEL_WORKERS:-8}" \
    -c random_page_cost="${PG_RANDOM_PAGE_COST:-1.1}" \
    -c effective_io_concurrency="${PG_EFFECTIVE_IO_CONCURRENCY:-200}" \
    -c default_statistics_target=100 \
    -c deadlock_timeout=1s \
    "$@"
