# =============================================================================
# backup/Dockerfile
# Build context: project root (set in docker-compose.yml)
# Debian Bookworm slim + pgBackRest + postgresql-client-16
# Used for: backup-service (scheduled backups), rustfs-init-buckets
# =============================================================================
FROM debian:bookworm-slim

LABEL maintainer="Database-WAL Project"
LABEL description="pgBackRest backup service with S3/RustFS support"

# Add PostgreSQL APT repository for postgresql-client-16 + pgbackrest
RUN apt-get update && apt-get install -y --no-install-recommends \
        bash curl ca-certificates gnupg lsb-release \
    && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
       | gpg --dearmor -o /usr/share/keyrings/pgdg.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/pgdg.gpg] http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
       > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update && apt-get install -y --no-install-recommends \
        gettext-base \
        pgbackrest \
        postgresql-client-16 \
        awscli \
        cron \
        jq \
        procps \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Create required directories
RUN mkdir -p \
        /scripts \
        /etc/pgbackrest \
        /etc/pgbackrest/conf.d \
        /var/log/pgbackrest \
        /var/lib/postgresql/pgbackrest-spool \
        /var/log \
    && chmod 770 /var/log/pgbackrest \
    && chmod 750 /var/lib/postgresql/pgbackrest-spool

# Copy pgBackRest config generator
COPY pgbackrest/generate-pgbackrest-conf.sh /scripts/generate-pgbackrest-conf.sh

# Copy scripts
COPY backup/scheduler.sh     /scripts/scheduler.sh
COPY backup/init-buckets.sh  /scripts/init-buckets.sh

RUN chmod +x /scripts/*.sh

CMD ["/scripts/scheduler.sh"]
