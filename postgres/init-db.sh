#!/usr/bin/env bash
# =============================================================================
# init-db.sh  –  /docker-entrypoint-initdb.d/init-db.sh
# Executed by the official postgres image after initdb, while the temporary
# server is running. Sets up roles, databases, schema, and seed data.
# =============================================================================
set -euo pipefail

LOG="[init-db]"

log()  { echo "${LOG} $*"; }
die()  { echo "${LOG} ERROR: $*" >&2; exit 1; }

: "${POSTGRES_USER:?}"
: "${TEST_DEV_USER:?}"
: "${TEST_DEV_PASSWORD:?}"
: "${TEST_DEV_DB:?}"
: "${POSTGRES_REPLICATION_USER:?}"
: "${POSTGRES_REPLICATION_PASSWORD:?}"
: "${DEFAULT_ADMIN_USERNAME:=admin}"
: "${DEFAULT_ADMIN_SECRET:=secret}"
: "${DEFAULT_ADMIN_SALT:=salt}"

# ---------------------------------------------------------------------------
# Create app user + database
# ---------------------------------------------------------------------------
log "Creating role ${TEST_DEV_USER} …"
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname postgres <<-EOSQL
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${TEST_DEV_USER}') THEN
            CREATE USER "${TEST_DEV_USER}"
                WITH ENCRYPTED PASSWORD '${TEST_DEV_PASSWORD}'
                NOSUPERUSER NOCREATEDB NOCREATEROLE LOGIN;
        END IF;
    END;
    \$\$;
EOSQL

log "Creating database ${TEST_DEV_DB} …"
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname postgres <<-EOSQL
    SELECT 'CREATE DATABASE "${TEST_DEV_DB}" OWNER "${POSTGRES_USER}"
             ENCODING ''UTF8'' TEMPLATE template0'
    WHERE NOT EXISTS (
        SELECT FROM pg_database WHERE datname = '${TEST_DEV_DB}'
    )\gexec
    GRANT CONNECT ON DATABASE "${TEST_DEV_DB}" TO "${TEST_DEV_USER}";
EOSQL

# ---------------------------------------------------------------------------
# Create replication user
# ---------------------------------------------------------------------------
log "Creating replication role ${POSTGRES_REPLICATION_USER} …"
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname postgres <<-EOSQL
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${POSTGRES_REPLICATION_USER}') THEN
            CREATE USER "${POSTGRES_REPLICATION_USER}"
                WITH ENCRYPTED PASSWORD '${POSTGRES_REPLICATION_PASSWORD}'
                REPLICATION LOGIN;
        END IF;
    END;
    \$\$;
EOSQL

# ---------------------------------------------------------------------------
# Load schema
# ---------------------------------------------------------------------------
log "Loading schema into ${TEST_DEV_DB} …"
psql -v ON_ERROR_STOP=1 \
     --username "${POSTGRES_USER}" \
     --dbname "${TEST_DEV_DB}" \
     -f /scripts/schema.sql

# Grant default privileges
psql -v ON_ERROR_STOP=1 --username "${POSTGRES_USER}" --dbname "${TEST_DEV_DB}" <<-EOSQL
    GRANT USAGE ON SCHEMA public TO "${TEST_DEV_USER}";
    GRANT CREATE ON SCHEMA public TO "${TEST_DEV_USER}";
    ALTER DEFAULT PRIVILEGES IN SCHEMA public
        GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO "${TEST_DEV_USER}";
    ALTER DEFAULT PRIVILEGES IN SCHEMA public
        GRANT USAGE, SELECT ON SEQUENCES TO "${TEST_DEV_USER}";
    GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO "${TEST_DEV_USER}";
    GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO "${TEST_DEV_USER}";
EOSQL

# ---------------------------------------------------------------------------
# Seed data
# ---------------------------------------------------------------------------
log "Loading seed data …"
psql -v ON_ERROR_STOP=0 \
     --username "${POSTGRES_USER}" \
     --dbname "${TEST_DEV_DB}" \
     -c "SET app.admin_username='${DEFAULT_ADMIN_USERNAME}';" \
     -c "SET app.admin_secret='${DEFAULT_ADMIN_SECRET}';" \
     -c "SET app.admin_salt='${DEFAULT_ADMIN_SALT}';" \
     -f /scripts/seed.sql 2>&1 | grep -v "^$" || true

log "Database initialisation complete ✓"
