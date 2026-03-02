# =============================================================================
# postgres/Dockerfile
# Build context: project root (set in docker-compose.yml)
# PostgreSQL 16.3 + pgBackRest for WAL archiving to RustFS/S3
# =============================================================================
FROM postgres:16.3

LABEL maintainer="Database-WAL Project"
LABEL description="PostgreSQL 16 with pgBackRest WAL archiving + S3/RustFS support"

# Install pgBackRest + cron + dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
        curl \
        ca-certificates \
        gettext-base \
        pgbackrest \
        cron \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Create pgBackRest directories
RUN mkdir -p \
        /etc/pgbackrest \
        /etc/pgbackrest/conf.d \
        /var/log/pgbackrest \
        /var/lib/postgresql/pgbackrest-spool \
    && chown -R postgres:postgres \
        /etc/pgbackrest \
        /var/log/pgbackrest \
        /var/lib/postgresql/pgbackrest-spool

# Copy configuration templates
COPY postgres/postgresql.conf.template /etc/postgresql/postgresql.conf.template
COPY postgres/pg_hba.conf              /etc/postgresql/pg_hba.conf

# Copy pgBackRest config generator
COPY pgbackrest/generate-pgbackrest-conf.sh /scripts/generate-pgbackrest-conf.sh

# Copy scripts (build context = project root)
RUN mkdir -p /scripts
COPY postgres/init-db.sh                  /docker-entrypoint-initdb.d/init-db.sh
COPY postgres/schema.sql                  /scripts/schema.sql
COPY postgres/seed.sql                    /scripts/seed.sql
COPY postgres/docker-entrypoint-custom.sh /scripts/docker-entrypoint-custom.sh

RUN chmod +x \
        /docker-entrypoint-initdb.d/init-db.sh \
        /scripts/docker-entrypoint-custom.sh \
        /scripts/generate-pgbackrest-conf.sh

EXPOSE 5432

ENTRYPOINT ["/scripts/docker-entrypoint-custom.sh"]
