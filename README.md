# 🐘 Database-WAL

> **Production-ready PostgreSQL backup & recovery system powered by pgBackRest + RustFS**

[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-16.3-336791?logo=postgresql&logoColor=white)](https://www.postgresql.org/)
[![pgBackRest](https://img.shields.io/badge/pgBackRest-2.58.0-4479A1?logo=postgresql&logoColor=white)](https://pgbackrest.org/)
[![RustFS](https://img.shields.io/badge/RustFS-S3%20Compatible-orange?logo=rust&logoColor=white)](https://github.com/rustfs/rustfs)
[![Docker](https://img.shields.io/badge/Docker-Compose%20v3.9-2496ED?logo=docker&logoColor=white)](https://docs.docker.com/compose/)
[![Tests](https://img.shields.io/badge/Tests-46%2F46%20Passing-brightgreen?logo=checkmarx)](scripts/scenario-tests.sh)
[![License](https://img.shields.io/badge/License-MIT-blue)](LICENSE)

---

## 📋 Table of Contents

- [Overview](#-overview)
- [Architecture](#-architecture)
- [Features](#-features)
- [Project Structure](#-project-structure)
- [Prerequisites](#-prerequisites)
- [Quick Start](#-quick-start)
- [Configuration](#-configuration)
- [Services](#-services)
- [pgBackRest Operations](#-pgbackrest-operations)
- [Restore Operations](#-restore-operations)
- [Scenario Tests](#-scenario-tests)
- [Monitoring](#-monitoring)
- [Production Considerations](#-production-considerations)
- [Troubleshooting](#-troubleshooting)

---

## 🔍 Overview

**Database-WAL** is a complete, production-grade PostgreSQL backup infrastructure powered by **pgBackRest** — the most trusted open-source backup tool for PostgreSQL. It combines:

- **Continuous WAL archiving** — every committed transaction is durably archived via pgBackRest
- **Full & differential backups** — scheduled automated backups with configurable retention
- **Point-in-Time Recovery (PITR)** — restore to any second in history
- **AES-256-CBC encryption** — all backups encrypted at rest
- **Zstandard compression** — optimal compression ratio with fast speed
- **File bundling & block incremental** — minimized storage and faster backups
- **RustFS** — a blazing-fast, S3-compatible object store written in Rust, running entirely on-premise

All components run as Docker containers with automatic health checks, dependency ordering, and graceful restarts.

---

## 🏗 Architecture

```
┌───────────────────────────────────────────────────────────────────────────┐
│                         Docker Network: wal-network                       │
│                                                                           │
│  ┌──────────────────────┐         ┌─────────────────────────────────────┐ │
│  │   postgres-wal       │         │         backup-service              │ │
│  │                      │         │                                     │ │
│  │  PostgreSQL 16.3     │         │  Monitoring sidecar                 │ │
│  │  pgBackRest 2.58.0   │         │  • pgbackrest info (cron)           │ │
│  │                      │         │  • Repository health checks         │ │
│  │  archive_mode = on   │         │  • Backup scheduling                │ │
│  │  wal_level = replica │         └─────────────┬───────────────────────┘ │
│  │                      │                       │                         │
│  │  Runs ALL pgBackRest │        ┌──────────────┴────────────┐           │
│  │  commands:            │       │        s3-proxy            │           │
│  │  • stanza-create     │       │   nginx TLS reverse proxy  │           │
│  │  • archive-push/get  │───────▶│   HTTPS:443 → HTTP:9000   │           │
│  │  • backup (full/diff)│       │   Self-signed certificate  │           │
│  │  • restore           │       └──────────────┬─────────────┘           │
│  │                      │                       │                         │
│  │  Port: 5432          │        ┌──────────────▼────────────┐           │
│  └──────────────────────┘        │         RustFS            │           │
│                                  │                           │           │
│                                  │  S3-compatible storage    │           │
│                                  │  Erasure coding (4 vols)  │           │
│                                  │                           │           │
│                                  │  Bucket: pgbackrest-repo  │           │
│                                  │                           │           │
│                                  │  API:     Port 9000       │           │
│                                  │  Console: Port 9001       │           │
│                                  └───────────────────────────┘           │
└───────────────────────────────────────────────────────────────────────────┘
```

### Why the TLS Proxy?

pgBackRest's S3 implementation **always uses HTTPS** — there is no option to use plain HTTP.
Since RustFS only supports HTTP, we place an **nginx TLS reverse proxy** (`s3-proxy`) between
pgBackRest and RustFS. The proxy terminates TLS with a self-signed certificate and forwards
requests to RustFS over HTTP. pgBackRest is configured with `repo1-storage-verify-tls=n` to
accept the self-signed certificate.

### Startup Sequence

```
rustfs-volume-init  →  rustfs  →  s3-proxy         →  postgres-wal  →  backup-service
     (chown)          (healthy)  (healthy)              (healthy)        (crond start)
                                  rustfs-init-buckets
                                  (create bucket)
```

---

## ✨ Features

| Feature | Details |
|---|---|
| 🔄 **Continuous WAL archiving** | Async archive-push via pgBackRest to S3 |
| 📦 **Full + Differential backups** | Automated scheduling via cron |
| ⏱ **Point-in-Time Recovery** | Restore to any timestamp using WAL replay |
| 🔐 **AES-256-CBC encryption** | All backups encrypted at rest with a 64-byte passphrase |
| 🗜 **Zstandard compression** | ~87% compression ratio (39.8MB → 5.2MB) |
| 📂 **File bundling** | Small files combined for efficient S3 storage |
| 🧱 **Block incremental** | Only changed blocks stored in diff backups |
| 🗂 **Retention policies** | Configurable full (4) and differential (7) retention |
| 🏥 **Health checks** | All containers monitored; unhealthy containers restart |
| 🔐 **SCRAM-SHA-256 auth** | Secure PostgreSQL authentication |
| 📊 **Test schema + seed data** | 5 tables, 500+ users, 500 products, 1000+ orders |
| 🧪 **46 automated tests** | End-to-end scenario tests covering all functionality |
| 📝 **Async archiving** | Non-blocking WAL archiving with spool path |
| ⚡ **Parallel processing** | Multi-process backup and archive operations |

---

## 📁 Project Structure

```
Database-WAL/
├── docker-compose.yml              # Service orchestration (6 services)
├── .env                            # Environment variables (do NOT commit)
├── .env.example                    # Template for .env
│
├── postgres/                       # PostgreSQL container
│   ├── Dockerfile                  # postgres:16.3 + pgbackrest + cron
│   ├── docker-entrypoint-custom.sh # Custom entrypoint with pgBackRest hooks
│   ├── pg_hba.conf                 # Authentication rules
│   ├── postgresql.conf.template    # PostgreSQL config template
│   ├── init-db.sh                  # Database initialization
│   ├── init.sql / schema.sql       # Schema definitions
│   └── seed.sql                    # Seed data (multi-tenant e-commerce)
│
├── pgbackrest/                     # pgBackRest configuration
│   ├── generate-pgbackrest-conf.sh # Config generator from PGB_* env vars
│   └── pgbackrest.conf.template    # Reference config template
│
├── backup/                         # Backup service container
│   ├── Dockerfile                  # debian:bookworm-slim + pgbackrest
│   ├── scheduler.sh                # Monitoring sidecar (cron-based)
│   └── init-buckets.sh             # S3 bucket initializer
│
├── nginx/                          # TLS reverse proxy for S3
│   ├── Dockerfile                  # nginx:1.25-alpine + openssl
│   ├── generate-certs.sh           # Self-signed certificate generator
│   └── s3-proxy.conf               # HTTPS:443 → HTTP:9000 proxy config
│
├── scripts/
│   └── scenario-tests.sh           # 46 end-to-end test scenarios
│
├── config/                         # Additional config files
├── GUIDELINE.md                    # Project guidelines
└── README.md                       # This file
```

---

## 📋 Prerequisites

| Tool | Version | Purpose |
|---|---|---|
| Docker | 24.0+ | Container runtime |
| Docker Compose | 2.20+ | Service orchestration |
| Bash | 4.0+ | Test scripts |
| ~8 GB RAM | — | Recommended for all services |

---

## 🚀 Quick Start

### 1. Clone & Configure

```bash
git clone <repo-url> Database-WAL
cd Database-WAL

# Copy the example environment file
cp .env.example .env
# Edit .env to customize passwords and settings
```

### 2. Start the Stack

```bash
docker compose up -d
```

All services start in the correct order. Wait ~60 seconds for everything to become healthy.

### 3. Verify Health

```bash
docker compose ps
```

Expected output:
```
NAME                  STATUS
rustfs                Up (healthy)
s3-proxy              Up (healthy)
postgres-wal          Up (healthy)
backup-service        Up
```

### 4. Verify pgBackRest

```bash
# Check stanza status
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb info"
```

Expected output:
```
stanza: appdb
    status: ok
    cipher: aes-256-cbc
    db (current)
        wal archive min/max (16): 000000010000000000000002/000000010000000000000004
        full backup: 20260227-155828F
            ...
            repo1: backup size: 5.2MB
```

### 5. Run Tests

```bash
bash scripts/scenario-tests.sh all
```

All 46 tests should pass.

---

## ⚙ Configuration

### Environment Variables (`.env`)

#### PostgreSQL
| Variable | Default | Description |
|---|---|---|
| `POSTGRES_USER` | `pgadmin` | PostgreSQL superuser |
| `POSTGRES_PASSWORD` | `StrongSuperPass!2024` | Superuser password |
| `TEST_DEV_USER` | `appuser` | Application database user |
| `TEST_DEV_DB` | `appdb` | Application database name |

#### pgBackRest (PGB_* prefix)

> **Important:** Variables use `PGB_` prefix (not `PGBACKREST_`) to prevent pgBackRest from
> auto-reading them as CLI options.

| Variable | Default | Description |
|---|---|---|
| `PGB_STANZA` | `appdb` | pgBackRest stanza name |
| `PGB_REPO1_S3_ENDPOINT` | `s3-proxy` | S3 endpoint (via TLS proxy) |
| `PGB_REPO1_S3_BUCKET` | `pgbackrest-repo` | S3 bucket name |
| `PGB_REPO1_S3_REGION` | `us-east-1` | S3 region |
| `PGB_REPO1_S3_KEY` | `rustfsadmin` | S3 access key |
| `PGB_REPO1_S3_KEY_SECRET` | `rustfsadmin_secret_2024` | S3 secret key |
| `PGB_REPO1_PATH` | `/repo1` | Repository path in bucket |
| `PGB_REPO1_STORAGE_PORT` | `443` | S3 endpoint port (HTTPS) |
| `PGB_REPO1_CIPHER_TYPE` | `aes-256-cbc` | Encryption algorithm |
| `PGB_REPO1_CIPHER_PASS` | *(64-byte key)* | Encryption passphrase |
| `PGB_COMPRESS_TYPE` | `zst` | Compression algorithm |
| `PGB_COMPRESS_LEVEL` | `3` | Compression level (1-19) |
| `PGB_REPO1_RETENTION_FULL` | `4` | Keep N full backups |
| `PGB_REPO1_RETENTION_DIFF` | `7` | Keep N differential backups |
| `PGB_PROCESS_MAX` | `2` | Parallel processes |

#### Backup Schedule
| Variable | Default | Description |
|---|---|---|
| `BACKUP_CRON_SCHEDULE` | `0 2 * * 1-6` | Differential backup (Mon-Sat 2 AM) |
| `BACKUP_FULL_CRON_SCHEDULE` | `0 2 * * 0` | Full backup (Sunday 2 AM) |

### Generating a New Cipher Passphrase

```bash
openssl rand -base64 48
```

---

## 🐳 Services

### 1. `rustfs` — S3-Compatible Object Storage

RustFS provides durable, erasure-coded object storage with 4 data volumes.

- **API:** `http://localhost:9000`
- **Console:** `http://localhost:9001`
- Credentials: `RUSTFS_ACCESS_KEY` / `RUSTFS_SECRET_KEY`

### 2. `s3-proxy` — TLS Reverse Proxy

nginx-based HTTPS termination proxy required because pgBackRest S3 always uses HTTPS.

- Listens on port 443 (HTTPS) with self-signed certificate
- Proxies to `http://rustfs:9000` (HTTP)
- Certificate generated automatically at container startup

### 3. `postgres-wal` — PostgreSQL with pgBackRest

PostgreSQL 16.3 with pgBackRest integrated. Runs **all** pgBackRest database commands:

- `stanza-create` — automatic on first start (background with retry)
- `archive-push` — async WAL archiving via `archive_command`
- `backup` — full and differential backups
- `check` — configuration and WAL archiving validation

### 4. `backup-service` — Monitoring Sidecar

Monitoring-only container that runs periodic `pgbackrest info` checks via cron.
Does **not** run backup or restore commands (those run on the postgres container).

### 5. `rustfs-init-buckets` — Bucket Initializer

One-shot container that creates the `pgbackrest-repo` S3 bucket on first startup.

### 6. `rustfs-volume-init` — Permission Helper

One-shot container that fixes volume permissions for RustFS data directories.

---

## �� pgBackRest Operations

### Manual Full Backup

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb --type=full backup"
```

### Manual Differential Backup

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb --type=diff backup"
```

### Check Backup Status

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb info"
```

### Check Backup Status (JSON)

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb info --output=json"
```

### Verify Configuration

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb check"
```

### List Repository Contents

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb repo-ls backup"
```

### View Archive Status

```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb repo-ls archive"
```

---

## 🔄 Restore Operations

### Restore to Latest State

```bash
# 1. Stop PostgreSQL
docker compose stop postgres

# 2. Run restore (delta mode — only restores changed files)
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb restore --delta"

# 3. Start PostgreSQL
docker compose start postgres
```

### Point-in-Time Recovery (PITR)

```bash
# 1. Stop PostgreSQL
docker compose stop postgres

# 2. Restore to a specific point in time
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb restore --delta \
     --type=time --target='2026-02-27 15:59:59+00' \
     --target-action=promote"

# 3. Start PostgreSQL
docker compose start postgres
```

### Restore to a Specific Backup

```bash
# List available backups first
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb info"

# Restore a specific backup set
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb restore --delta \
     --set=20260227-155828F"
```

---

## 🧪 Scenario Tests

Run the full test suite:

```bash
bash scripts/scenario-tests.sh all
```

### Available Test Scenarios (46 tests)

| Scenario | Tests | Description |
|---|---|---|
| `health` | 5 | Service health: postgres, rustfs, backup-service, connectivity |
| `pgbackrest-check` | 5 | pgBackRest config, WAL archiving, archive_command |
| `wal-traffic` | 4 | INSERT/UPDATE operations, WAL switch, archive verification |
| `backup-full` | 2 | Full backup execution and validation |
| `backup-diff` | 2 | Differential backup execution and validation |
| `backup-info` | 2 | Repository info (text + JSON) |
| `encryption` | 3 | AES-256-CBC cipher type, passphrase, encrypted content |
| `compression` | 4 | Zstandard type, level, bundling, block incremental |
| `simulate-failure` | 2 | Insert bad data, record PITR target |
| `restore-dry-run` | 3 | Backup availability, WAL replay capability, repo access |
| `pitr` | 3 | PITR validation with target timestamp |
| `retention` | 4 | Full/diff retention limits, backup counts |
| `verify-data` | 7 | Table row counts, FK integrity, data constraints |

### Run Individual Scenarios

```bash
bash scripts/scenario-tests.sh health
bash scripts/scenario-tests.sh backup-full
bash scripts/scenario-tests.sh encryption
```

---

## 📊 Monitoring

### Automated Monitoring

The `backup-service` container runs `pgbackrest info` every 30 minutes via cron,
logging results to `/var/log/pgbackrest-check.log`.

### Manual Checks

```bash
# Overall backup status
docker exec postgres-wal su -s /bin/bash postgres -c "pgbackrest --stanza=appdb info"

# pgBackRest logs (detailed)
docker exec postgres-wal cat /var/log/pgbackrest/appdb-backup.log

# Archive push logs
docker exec postgres-wal cat /var/log/pgbackrest/appdb-archive-push.log

# Container logs
docker logs postgres-wal 2>&1 | grep pgbackrest
docker logs backup-service
```

### Key Metrics to Monitor

| Metric | How to Check |
|---|---|
| Last backup age | `pgbackrest info` — check timestamp |
| WAL archive gap | `pgbackrest info` — check min/max WAL |
| Repo size | `pgbackrest info` — `repo1: backup size` |
| Compression ratio | Compare `database size` vs `repo1: backup size` |
| Stanza status | `pgbackrest info` — should show `status: ok` |

---

## 🏭 Production Considerations

### Security

- ☑ Change all default passwords in `.env`
- ☑ Generate a unique cipher passphrase: `openssl rand -base64 48`
- ☑ Never commit `.env` to version control
- ☑ Use real TLS certificates instead of self-signed for the S3 proxy
- ☑ Restrict network access to RustFS ports (9000/9001)

### Performance Tuning

- Increase `PGB_PROCESS_MAX` for larger databases
- Adjust `PGB_COMPRESS_LEVEL` (higher = better ratio, slower)
- Tune PostgreSQL memory settings via environment variables:
  - `PG_SHARED_BUFFERS`, `PG_EFFECTIVE_CACHE_SIZE`, `PG_WORK_MEM`

### Backup Strategy

| Day | Backup Type | Schedule |
|---|---|---|
| Sunday | Full | 02:00 UTC |
| Monday–Saturday | Differential | 02:00 UTC |

- **Retention:** 4 full + 7 differential backups
- **WAL archiving:** Continuous (async)
- **Storage efficiency:** ~87% compression with Zstandard + encryption

### High Availability

- Consider replication slots for standby servers
- Use `archive-get` for WAL replay on replicas
- Configure `start-fast=y` for minimal backup windows

---

## 🔧 Troubleshooting

### Stanza Creation Failed

```bash
# Check postgres logs
docker logs postgres-wal 2>&1 | grep "pgbackrest-init"

# Manually create stanza
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb stanza-create --log-level-console=detail"
```

### Archive Push Errors

```bash
# Check archive push log
docker exec postgres-wal cat /var/log/pgbackrest/appdb-archive-push.log | tail -20

# Manual archive push test
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb check"
```

### S3 Connection Issues

```bash
# Verify s3-proxy is healthy
docker compose ps s3-proxy

# Test S3 connectivity from postgres container
docker exec postgres-wal curl -k https://s3-proxy:443/health

# Check nginx proxy logs
docker logs s3-proxy
```

### Permission Denied on Spool

```bash
# Fix spool directory ownership
docker exec postgres-wal chown -R postgres:postgres /var/lib/postgresql/pgbackrest-spool
```

### View Generated pgBackRest Config

```bash
docker exec postgres-wal cat /etc/pgbackrest/pgbackrest.conf
```

---

## 🛑 Stopping the Stack

```bash
# Stop containers, keep all data
docker compose down

# Stop containers AND delete all volumes (destructive!)
docker compose down -v
```

---

## 📜 License

MIT © Database-WAL Project
