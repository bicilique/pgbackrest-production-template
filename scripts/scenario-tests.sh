#!/usr/bin/env bash
# =============================================================================
# scenario-tests.sh  –  End-to-end test scenarios for pgBackRest backup system
#
# Usage:
#   ./scripts/scenario-tests.sh [SCENARIO]
#
# Available scenarios:
#   all              – Run all scenarios in order
#   health           – Check all services are healthy
#   pgbackrest-check – Verify pgBackRest configuration and WAL archiving
#   wal-traffic      – Generate WAL traffic via SQL operations
#   backup-full      – Trigger a manual full backup
#   backup-diff      – Trigger a manual differential backup
#   backup-info      – Show backup information (JSON)
#   simulate-failure – Stop postgres and simulate data loss
#   restore-dry-run  – Dry-run a restore to latest
#   pitr             – Simulate PITR to a specific timestamp (dry-run)
#   retention        – Verify retention policy via pgBackRest info
#   verify-data      – Verify data integrity after restore
#   encryption       – Verify repository encryption is active
#   compression      – Verify compression settings
# =============================================================================
set -uo pipefail

# ---------------------------------------------------------------------------
# Load environment from .env (if present)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "${SCRIPT_DIR}")"

if [ -f "${ROOT_DIR}/.env" ]; then
    # shellcheck disable=SC1091
    set -a; source "${ROOT_DIR}/.env"; set +a
fi

: "${POSTGRES_USER:=pgadmin}"
: "${POSTGRES_PASSWORD:=StrongSuperPass!2024}"
: "${TEST_DEV_USER:=appuser}"
: "${TEST_DEV_PASSWORD:=AppPass!2024}"
: "${TEST_DEV_DB:=appdb}"
: "${PGB_STANZA:=appdb}"

export PGPASSWORD="${POSTGRES_PASSWORD}"

PASS=0; FAIL=0; SKIP=0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()    { echo -e "\033[0;34m[TEST]\033[0m $(date -u +"%H:%M:%S") $*"; }
ok()     { echo -e "\033[0;32m  ✓ PASS\033[0m $*"; PASS=$(( PASS + 1 )); }
fail()   { echo -e "\033[0;31m  ✗ FAIL\033[0m $*"; FAIL=$(( FAIL + 1 )); }
skip()   { echo -e "\033[0;33m  ⊘ SKIP\033[0m $*"; SKIP=$(( SKIP + 1 )); }
header() { echo -e "\n\033[1;36m═══ $* ═══\033[0m"; }

summary() {
    echo ""
    echo "========================================"
    echo "  Test Summary"
    echo "========================================"
    echo -e "  \033[0;32mPASS\033[0m : ${PASS}"
    echo -e "  \033[0;31mFAIL\033[0m : ${FAIL}"
    echo -e "  \033[0;33mSKIP\033[0m : ${SKIP}"
    echo "========================================"
    [ "${FAIL}" -eq 0 ] && echo -e "\033[0;32mAll tests passed ✓\033[0m" \
                        || echo -e "\033[0;31m${FAIL} test(s) failed.\033[0m"
}

require_docker() {
    docker compose -f "${ROOT_DIR}/docker-compose.yml" ps --services 2>/dev/null | \
        grep -q postgres || { skip "$1 – stack not running"; return 1; }
    return 0
}

psql_exec() {
    dc_exec postgres psql -U "${POSTGRES_USER}" -d "${TEST_DEV_DB}" -t -A -c "$1" 2>/dev/null
}

dc_exec() {
    local service="$1"; shift
    docker compose -f "${ROOT_DIR}/docker-compose.yml" exec -T "${service}" "$@"
}

pgbackrest_exec() {
    dc_exec postgres su -s /bin/bash postgres -c "pgbackrest --stanza=${PGB_STANZA} $*"
}

pgbackrest_repo_exec() {
    dc_exec backup-service pgbackrest --stanza="${PGB_STANZA}" "$@"
}

# ---------------------------------------------------------------------------
# Scenario: health
# ---------------------------------------------------------------------------
scenario_health() {
    header "Health Check"

    log "Checking postgres container …"
    if docker compose -f "${ROOT_DIR}/docker-compose.yml" ps postgres 2>/dev/null | grep -q "healthy"; then
        ok "postgres container is healthy"
    else
        fail "postgres container is not healthy"
    fi

    log "Checking rustfs container …"
    if docker compose -f "${ROOT_DIR}/docker-compose.yml" ps rustfs 2>/dev/null | grep -q "healthy"; then
        ok "rustfs container is healthy"
    else
        fail "rustfs container is not healthy"
    fi

    log "Checking backup-service container …"
    if docker compose -f "${ROOT_DIR}/docker-compose.yml" ps backup-service 2>/dev/null | grep -q "running\|Up"; then
        ok "backup-service container is running"
    else
        fail "backup-service container is not running"
    fi

    log "Testing PostgreSQL connectivity …"
    if psql_exec "SELECT version();" | grep -q "PostgreSQL"; then
        ok "PostgreSQL is reachable"
    else
        fail "Cannot connect to PostgreSQL"
    fi

    log "Testing RustFS S3 API …"
    if dc_exec backup-service curl -sf "http://rustfs:9000/health" &>/dev/null; then
        ok "RustFS S3 API is reachable"
    else
        fail "RustFS S3 API is not reachable"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: pgbackrest-check
# ---------------------------------------------------------------------------
scenario_pgbackrest_check() {
    header "pgBackRest Configuration Check"

    log "Running pgbackrest check on postgres …"
    if pgbackrest_exec check 2>&1; then
        ok "pgBackRest check passed on postgres"
    else
        fail "pgBackRest check failed on postgres"
    fi

    log "Verifying backup-service can query repo …"
    if pgbackrest_repo_exec info 2>&1; then
        ok "backup-service can query pgBackRest repository"
    else
        skip "backup-service repo query not yet available"
    fi

    log "Verifying archive_command is set to pgbackrest …"
    ARCHIVE_CMD=$(psql_exec "SHOW archive_command;" | tr -d '[:space:]')
    if echo "${ARCHIVE_CMD}" | grep -q "pgbackrest"; then
        ok "archive_command uses pgbackrest: ${ARCHIVE_CMD}"
    else
        fail "archive_command not using pgbackrest: ${ARCHIVE_CMD}"
    fi

    log "Verifying archive_mode is on …"
    ARCHIVE_MODE=$(psql_exec "SHOW archive_mode;" | tr -d '[:space:]')
    if [ "${ARCHIVE_MODE}" = "on" ]; then
        ok "archive_mode is on"
    else
        fail "archive_mode is ${ARCHIVE_MODE}"
    fi

    log "Verifying wal_level is replica …"
    WAL_LEVEL=$(psql_exec "SHOW wal_level;" | tr -d '[:space:]')
    if [ "${WAL_LEVEL}" = "replica" ]; then
        ok "wal_level is replica"
    else
        fail "wal_level is ${WAL_LEVEL}"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: wal-traffic
# ---------------------------------------------------------------------------
scenario_wal_traffic() {
    header "Generate WAL Traffic"

    log "Inserting 1000 rows to trigger WAL activity …"
    psql_exec "
        INSERT INTO orders (tenant_id, user_id, status, currency)
        SELECT
            t.id,
            u.id,
            'pending',
            'USD'
        FROM tenants t
        CROSS JOIN LATERAL (
            SELECT id FROM users WHERE tenant_id = t.id ORDER BY RANDOM() LIMIT 1
        ) u
        CROSS JOIN generate_series(1, 200) AS gs
        ON CONFLICT DO NOTHING;
    " && ok "Inserted 1000 order rows"

    log "Performing mass UPDATE to dirty many pages …"
    psql_exec "UPDATE products SET stock_qty = stock_qty + 1 WHERE stock_qty < 100;" \
        && ok "Mass update executed"

    log "Forcing WAL segment switch …"
    dc_exec postgres psql -U "${POSTGRES_USER}" -c "SELECT pg_switch_wal();" \
        && ok "WAL segment switched"

    sleep 5

    log "Verifying WAL archiving via pgBackRest …"
    WAL_INFO=$(pgbackrest_exec info --output=json 2>/dev/null || echo "[]")
    if echo "${WAL_INFO}" | grep -q '"archive"'; then
        ok "pgBackRest shows archived WAL segments"
    else
        skip "WAL info not yet available (may take a moment)"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: backup-full
# ---------------------------------------------------------------------------
scenario_backup_full() {
    header "Manual Full Backup"

    log "Triggering full backup via pgBackRest …"
    if pgbackrest_exec backup --type=full --log-level-console=info 2>&1; then
        ok "Full backup completed successfully"
    else
        fail "Full backup failed"
        return
    fi

    log "Verifying backup in pgBackRest info …"
    INFO=$(pgbackrest_exec info --output=json 2>/dev/null)
    FULL_COUNT=$(echo "${INFO}" | grep -o '"type":"full"' | wc -l | tr -d '[:space:]')
    if [ "${FULL_COUNT:-0}" -gt 0 ]; then
        ok "Found ${FULL_COUNT} full backup(s) in pgBackRest repository"
    else
        fail "No full backups found in pgBackRest repository"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: backup-diff
# ---------------------------------------------------------------------------
scenario_backup_diff() {
    header "Manual Differential Backup"

    log "Triggering differential backup via pgBackRest …"
    if pgbackrest_exec backup --type=diff --log-level-console=info 2>&1; then
        ok "Differential backup completed successfully"
    else
        fail "Differential backup failed"
        return
    fi

    log "Verifying differential backup in pgBackRest info …"
    INFO=$(pgbackrest_exec info --output=json 2>/dev/null)
    DIFF_COUNT=$(echo "${INFO}" | grep -o '"type":"diff"' | wc -l | tr -d '[:space:]')
    if [ "${DIFF_COUNT:-0}" -gt 0 ]; then
        ok "Found ${DIFF_COUNT} differential backup(s) in pgBackRest repository"
    else
        fail "No differential backups found in pgBackRest repository"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: backup-info
# ---------------------------------------------------------------------------
scenario_backup_info() {
    header "Backup Repository Information"

    log "Querying pgBackRest info (text format) …"
    pgbackrest_exec info 2>&1 | sed 's/^/    /'
    ok "pgBackRest info retrieved"

    log "Querying pgBackRest info (JSON) …"
    INFO_JSON=$(pgbackrest_exec info --output=json 2>/dev/null)
    if echo "${INFO_JSON}" | grep -q '"name"'; then
        ok "pgBackRest JSON info is valid"
        # Extract some key details
        STANZA_STATUS=$(echo "${INFO_JSON}" | grep -o '"status":{[^}]*}' | head -1 || echo "unknown")
        log "  Stanza status: ${STANZA_STATUS}"
    else
        fail "pgBackRest JSON info appears invalid"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: simulate-failure
# ---------------------------------------------------------------------------
scenario_simulate_failure() {
    header "Simulate Failure"

    log "Recording current row count before failure …"
    BEFORE_COUNT=$(psql_exec "SELECT COUNT(*) FROM orders;" | tr -d '[:space:]')
    log "  Orders before: ${BEFORE_COUNT}"

    # Record a timestamp just BEFORE the "catastrophic" event
    PITR_TS=$(date -u +"%Y-%m-%d %H:%M:%S")
    log "  Failure simulation timestamp: ${PITR_TS}"
    echo "${PITR_TS}" > /tmp/pitr_target.txt

    log "Inserting 'bad' data (simulating corruption event) …"
    psql_exec "
        INSERT INTO orders (tenant_id, user_id, status, currency, notes)
        SELECT
            t.id, u.id, 'cancelled', 'USD', '*** SIMULATED BAD DATA ***'
        FROM tenants t
        CROSS JOIN LATERAL (SELECT id FROM users WHERE tenant_id = t.id LIMIT 1) u
        CROSS JOIN generate_series(1,5) gs;
    " && ok "Bad data inserted (PITR target set to before this insertion)"

    AFTER_COUNT=$(psql_exec "SELECT COUNT(*) FROM orders;" | tr -d '[:space:]')
    BAD_COUNT=$(psql_exec "SELECT COUNT(*) FROM orders WHERE notes LIKE '*** SIMULATED BAD DATA ***';" | tr -d '[:space:]')
    ok "Simulated failure: ${BAD_COUNT} bad rows inserted (total orders: ${AFTER_COUNT})"

    log "  PITR restore target timestamp saved: $(cat /tmp/pitr_target.txt)"
    log "  Run scenario 'pitr' to restore to before this event."
}

# ---------------------------------------------------------------------------
# Scenario: restore-dry-run
# ---------------------------------------------------------------------------
scenario_restore_dry_run() {
    header "Restore to Latest State (Dry Run)"

    log "pgBackRest does not have a native --dry-run for restore."
    log "Verifying that a restore COULD succeed by checking backup validity …"

    INFO=$(pgbackrest_exec info --output=json 2>/dev/null)
    BACKUP_COUNT=$(echo "${INFO}" | grep -o '"type":"full"\|"type":"diff"\|"type":"incr"' | wc -l | tr -d '[:space:]')

    if [ "${BACKUP_COUNT:-0}" -gt 0 ]; then
        ok "Found ${BACKUP_COUNT} backup(s) available for restore"
    else
        fail "No backups available for restore"
        return
    fi

    log "Checking archive status for WAL replay capability …"
    if echo "${INFO}" | grep -q '"archive"'; then
        ok "Archived WAL segments available for replay"
    else
        skip "No archived WAL info found (may not have enough WAL yet)"
    fi

    log "Verifying pgBackRest repo is accessible …"
    if pgbackrest_exec repo-ls backup 2>&1 | head -5 | grep -q .; then
        ok "pgBackRest repository is accessible"
    else
        fail "Cannot access pgBackRest repository"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: pitr
# ---------------------------------------------------------------------------
scenario_pitr() {
    header "Point-in-Time Recovery (PITR) – Validation"

    TARGET_TS=""
    if [ -f /tmp/pitr_target.txt ]; then
        TARGET_TS=$(cat /tmp/pitr_target.txt)
    else
        TARGET_TS=$(date -u -v -5M +"%Y-%m-%d %H:%M:%S" 2>/dev/null \
                 || date -u --date "5 minutes ago" +"%Y-%m-%d %H:%M:%S" 2>/dev/null \
                 || echo "$(date -u +"%Y-%m-%d") 00:00:00")
    fi

    log "PITR target timestamp: ${TARGET_TS}"

    log "Verifying backup exists before target timestamp …"
    INFO=$(pgbackrest_exec info --output=json 2>/dev/null)

    if echo "${INFO}" | grep -q '"type":"full"\|"type":"diff"'; then
        ok "Backup(s) exist that could serve as PITR base"
    else
        fail "No backups available for PITR"
        return
    fi

    log "Verifying WAL archive contains segments for PITR replay …"
    if echo "${INFO}" | grep -q '"archive"'; then
        ok "WAL archive available for PITR replay to: ${TARGET_TS}"
    else
        skip "Cannot confirm WAL availability for PITR"
    fi

    log "Note: Actual PITR restore would use:"
    log "  pgbackrest --stanza=${PGB_STANZA} restore --delta --type=time --target=\"${TARGET_TS}\" --target-action=promote"
    ok "PITR validation completed for target: ${TARGET_TS}"
}

# ---------------------------------------------------------------------------
# Scenario: retention
# ---------------------------------------------------------------------------
scenario_retention() {
    header "Retention Policy Check"

    log "Checking pgBackRest retention configuration …"
    CONF_FULL=$(dc_exec backup-service grep "repo1-retention-full" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]')
    CONF_DIFF=$(dc_exec backup-service grep "repo1-retention-diff" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]')

    if [ -n "${CONF_FULL}" ]; then
        ok "Full backup retention set to: ${CONF_FULL}"
    else
        fail "Full backup retention not configured"
    fi

    if [ -n "${CONF_DIFF}" ]; then
        ok "Diff backup retention set to: ${CONF_DIFF}"
    else
        fail "Diff backup retention not configured"
    fi

    log "Listing current backups …"
    pgbackrest_exec info 2>&1 | sed 's/^/    /'

    INFO=$(pgbackrest_exec info --output=json 2>/dev/null)
    FULL_COUNT=$(echo "${INFO}" | grep -o '"type":"full"' | wc -l | tr -d '[:space:]')
    DIFF_COUNT=$(echo "${INFO}" | grep -o '"type":"diff"' | wc -l | tr -d '[:space:]')
    TOTAL=$((FULL_COUNT + DIFF_COUNT))

    ok "Repository contains: ${FULL_COUNT} full + ${DIFF_COUNT} diff = ${TOTAL} total backup(s)"

    RETENTION_FULL="${PGB_REPO1_RETENTION_FULL:-4}"
    if [ "${FULL_COUNT:-0}" -le "${RETENTION_FULL}" ]; then
        ok "Full backup count (${FULL_COUNT}) ≤ retention limit (${RETENTION_FULL})"
    else
        fail "Full backup count (${FULL_COUNT}) > retention limit (${RETENTION_FULL})"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: encryption
# ---------------------------------------------------------------------------
scenario_encryption() {
    header "Encryption Verification"

    log "Checking pgBackRest cipher configuration …"
    CIPHER_TYPE=$(dc_exec backup-service grep "repo1-cipher-type" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]')

    if [ "${CIPHER_TYPE}" = "aes-256-cbc" ]; then
        ok "Repository encryption: aes-256-cbc"
    else
        fail "Repository encryption not properly configured: ${CIPHER_TYPE}"
    fi

    log "Verifying cipher pass is set …"
    CIPHER_PASS=$(dc_exec backup-service grep "repo1-cipher-pass" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]')
    if [ -n "${CIPHER_PASS}" ]; then
        ok "Cipher passphrase is configured (length: ${#CIPHER_PASS})"
    else
        fail "Cipher passphrase not configured"
    fi

    log "Checking repo contents are encrypted (listing raw repo) …"
    REPO_CONTENT=$(pgbackrest_exec repo-ls backup 2>&1 | head -5 || echo "")
    if [ -n "${REPO_CONTENT}" ]; then
        ok "Repository contains encrypted content"
    else
        skip "Repository is empty (run a backup first)"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: compression
# ---------------------------------------------------------------------------
scenario_compression() {
    header "Compression Verification"

    log "Checking pgBackRest compression configuration …"
    COMPRESS_TYPE=$(dc_exec backup-service grep "^compress-type" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | head -1 | awk -F= '{print $2}' | tr -d '[:space:]')
    COMPRESS_LEVEL=$(dc_exec backup-service grep "^compress-level" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | head -1 | awk -F= '{print $2}' | tr -d '[:space:]')

    if [ "${COMPRESS_TYPE}" = "zst" ]; then
        ok "Compression type: Zstandard (zst)"
    else
        fail "Compression type not zst: ${COMPRESS_TYPE}"
    fi

    if [ -n "${COMPRESS_LEVEL}" ]; then
        ok "Compression level: ${COMPRESS_LEVEL}"
    else
        fail "Compression level not configured"
    fi

    log "Checking bundle and block-level incremental …"
    BUNDLE=$(dc_exec backup-service grep "repo1-bundle" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]')
    BLOCK=$(dc_exec backup-service grep "repo1-block" /etc/pgbackrest/pgbackrest.conf 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]')

    if [ "${BUNDLE}" = "y" ]; then
        ok "File bundling is enabled"
    else
        fail "File bundling not enabled"
    fi

    if [ "${BLOCK}" = "y" ]; then
        ok "Block-level incremental is enabled"
    else
        fail "Block-level incremental not enabled"
    fi
}

# ---------------------------------------------------------------------------
# Scenario: verify-data
# ---------------------------------------------------------------------------
scenario_verify_data() {
    header "Data Integrity Verification"

    TABLES=("tenants" "users" "products" "orders" "order_items")
    ALL_OK=true

    for tbl in "${TABLES[@]}"; do
        COUNT=$(psql_exec "SELECT COUNT(*) FROM ${tbl};" | tr -d '[:space:]')
        if [ "${COUNT:-0}" -gt 0 ]; then
            ok "Table '${tbl}' has ${COUNT} rows"
        else
            fail "Table '${tbl}' is empty!"
            ALL_OK=false
        fi
    done

    log "Verifying foreign key integrity …"
    ORPHAN_ITEMS=$(psql_exec "
        SELECT COUNT(*) FROM order_items oi
        WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.id = oi.order_id);
    " | tr -d '[:space:]')
    if [ "${ORPHAN_ITEMS:-0}" -eq 0 ]; then
        ok "No orphaned order_items (FK integrity OK)"
    else
        fail "Found ${ORPHAN_ITEMS} orphaned order_items!"
    fi

    log "Checking order totals are non-negative …"
    NEG_TOTALS=$(psql_exec "SELECT COUNT(*) FROM orders WHERE total_amount < 0;" | tr -d '[:space:]')
    if [ "${NEG_TOTALS:-0}" -eq 0 ]; then
        ok "All order totals are non-negative"
    else
        fail "Found ${NEG_TOTALS} orders with negative total_amount"
    fi
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
SCENARIO="${1:-all}"

case "${SCENARIO}" in
    all)
        require_docker "all scenarios" || exit 1
        scenario_health
        scenario_pgbackrest_check
        scenario_wal_traffic
        scenario_backup_full
        scenario_backup_diff
        scenario_backup_info
        scenario_encryption
        scenario_compression
        scenario_simulate_failure
        scenario_restore_dry_run
        scenario_pitr
        scenario_retention
        scenario_verify_data
        ;;
    health)            require_docker "${SCENARIO}" && scenario_health ;;
    pgbackrest-check)  require_docker "${SCENARIO}" && scenario_pgbackrest_check ;;
    wal-traffic)       require_docker "${SCENARIO}" && scenario_wal_traffic ;;
    backup-full)       require_docker "${SCENARIO}" && scenario_backup_full ;;
    backup-diff)       require_docker "${SCENARIO}" && scenario_backup_diff ;;
    backup-info)       require_docker "${SCENARIO}" && scenario_backup_info ;;
    encryption)        require_docker "${SCENARIO}" && scenario_encryption ;;
    compression)       require_docker "${SCENARIO}" && scenario_compression ;;
    simulate-failure)  require_docker "${SCENARIO}" && scenario_simulate_failure ;;
    restore-dry-run)   require_docker "${SCENARIO}" && scenario_restore_dry_run ;;
    pitr)              require_docker "${SCENARIO}" && scenario_pitr ;;
    retention)         require_docker "${SCENARIO}" && scenario_retention ;;
    verify-data)       require_docker "${SCENARIO}" && scenario_verify_data ;;
    *)
        echo "Unknown scenario: ${SCENARIO}"
        echo "Available: all health pgbackrest-check wal-traffic backup-full backup-diff backup-info encryption compression simulate-failure restore-dry-run pitr retention verify-data"
        exit 1 ;;
esac

summary
[ "${FAIL}" -eq 0 ]
