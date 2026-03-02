# 📚 Database-WAL — Full Technical Documentation

> Deep-dive reference for developers and operators who need to understand, extend,
> debug, or re-implement this pgBackRest + RustFS + PostgreSQL backup system.

---

## Table of Contents

1. [System Overview & Design Decisions](#1-system-overview--design-decisions)
2. [Component Deep-Dives](#2-component-deep-dives)
   - [2.1 RustFS Object Storage](#21-rustfs-object-storage)
   - [2.2 nginx S3 TLS Proxy](#22-nginx-s3-tls-proxy)
   - [2.3 PostgreSQL Container](#23-postgresql-container)
   - [2.4 pgBackRest Configuration](#24-pgbackrest-configuration)
   - [2.5 Backup Service (Monitoring Sidecar)](#25-backup-service-monitoring-sidecar)
3. [Startup Sequence — Step by Step](#3-startup-sequence--step-by-step)
4. [WAL Archiving — How It Works](#4-wal-archiving--how-it-works)
5. [Backup Types — Full vs Differential](#5-backup-types--full-vs-differential)
6. [Encryption Deep-Dive](#6-encryption-deep-dive)
7. [Compression Deep-Dive](#7-compression-deep-dive)
8. [S3 Repository Layout](#8-s3-repository-layout)
9. [Environment Variable Reference](#9-environment-variable-reference)
10. [pgBackRest Configuration Reference](#10-pgbackrest-configuration-reference)
11. [Docker Networking & Dependencies](#11-docker-networking--dependencies)
12. [Restore Operations — Complete Guide](#12-restore-operations--complete-guide)
13. [The PGB_ Prefix — Why It Exists](#13-the-pgb_-prefix--why-it-exists)
14. [The TLS Proxy — Why It Exists](#14-the-tls-proxy--why-it-exists)
15. [Spool Directory — Why It Moved](#15-spool-directory--why-it-moved)
16. [The postgres Role — Why It Was Created](#16-the-postgres-role--why-it-was-created)
17. [Cron Schedule Logic](#17-cron-schedule-logic)
18. [Health Checks](#18-health-checks)
19. [Database Schema](#19-database-schema)
20. [Scenario Tests — What Each Tests](#20-scenario-tests--what-each-tests)
21. [Common Problems & Exact Fixes](#21-common-problems--exact-fixes)
22. [Extending the System](#22-extending-the-system)
23. [Key File Locations Cheatsheet](#23-key-file-locations-cheatsheet)

---

## 1. System Overview & Design Decisions

### What This System Does

At its core this is a **continuous backup system** for PostgreSQL. Every committed
transaction is persisted to object storage in near-real-time through WAL archiving.
Periodic full/differential base backups allow efficient recovery at any point in time.

### Technology Stack

| Component | Version | Role |
|-----------|---------|------|
| PostgreSQL | 16.3 | Primary database |
| pgBackRest | 2.58.0 | Backup engine |
| RustFS | latest | S3-compatible object storage |
| nginx | 1.25-alpine | TLS reverse proxy |
| Debian Bookworm | slim | Backup service base |
| Docker Compose | v3.9 | Orchestration |

### Key Design Decisions (and Why)

#### Decision 1: pgBackRest instead of custom scripts
Custom shell scripts using `pg_basebackup` + `aws s3 cp` are fragile. They
have no understanding of PostgreSQL internals, no retry logic for WAL segments,
no encryption/compression coordination, and no concept of backup catalogs.
pgBackRest is purpose-built for PostgreSQL backup — it understands WAL, can
do delta restores, has block-level incremental backups, and manages retention
automatically.

#### Decision 2: All pgBackRest commands run on the postgres container
pgBackRest requires read access to `$PGDATA` (the raw data directory) for
backup operations. The `backup-service` container mounts `db_data` read-only,
but it **does not** run `pgbackrest backup` because the stanza needs the
database to be running *on the same machine* (or via SSH/TLS, which adds
complexity). The simplest and most reliable architecture is: postgres
container owns all backup logic; backup-service is only a monitoring sidecar.

#### Decision 3: PGB_ environment variable prefix
pgBackRest reads **all** environment variables starting with `PGBACKREST_` and
treats them as CLI option overrides (converting underscores to hyphens). This
caused subtle conflicts in previous iterations. The `PGB_` prefix is custom
and ignored by pgBackRest — variables are explicitly passed only through the
generated `pgbackrest.conf`.

#### Decision 4: nginx TLS proxy
pgBackRest's S3 driver always uses HTTPS. There is no config option to force
plain HTTP. RustFS (like most self-hosted S3 implementations) defaults to HTTP.
The solution: nginx sits between pgBackRest and RustFS, terminates TLS, and
forwards requests over HTTP.

#### Decision 5: Spool directory inside db_data volume
The async archiving spool path was moved from a Docker named volume
(`pgbackrest_spool`) to `/var/lib/postgresql/pgbackrest-spool` — which lives
inside the `db_data` volume. On macOS Docker Desktop, named volumes can have
UID/GID mapping inconsistencies that break file ownership. Placing the spool
inside an already-working volume that the `postgres` user controls avoids this.

---

## 2. Component Deep-Dives

### 2.1 RustFS Object Storage

#### What is RustFS?
RustFS is a MinIO-compatible, S3-compatible object store written in Rust.
It implements the AWS S3 API, meaning any tool that can talk to S3 can talk
to RustFS. It uses erasure coding for data durability.

#### Erasure Coding Configuration
```
/data/rustfs{0...3}  →  4 volumes
```
With 4 volumes, RustFS uses Reed-Solomon erasure coding. Data can survive
the failure of up to 2 volumes (`n/2` parity). This is configured via:
```yaml
RUSTFS_VOLUMES=/data/rustfs{0...3}
```
The `{0...3}` notation is RustFS syntax for `/data/rustfs0`, `/data/rustfs1`,
`/data/rustfs2`, `/data/rustfs3`.

#### Why the Volume Init Container?
RustFS runs as UID 10001 inside its container. Docker named volumes are
created as root. The `rustfs-volume-init` Alpine container runs first to
`chown -R 10001:10001` all data directories before RustFS starts:
```yaml
command: >
  sh -c "chown -R 10001:10001 /data0 /data1 /data2 /data3 /logs && exit 0"
```

#### Object Cache
```yaml
RUSTFS_OBJECT_CACHE_ENABLE=true
RUSTFS_OBJECT_CACHE_TTL_SECS=300
```
Objects are cached in memory for 300 seconds to accelerate repeated reads
(relevant during restore when pgBackRest reads many small WAL/backup files).

#### Health Check
```bash
curl -sf http://127.0.0.1:9000/health      # S3 API
curl -sf http://127.0.0.1:9001/rustfs/console/health  # Console
```
Both endpoints must respond for the container to be `healthy`.

#### Bucket Layout
```
pgbackrest-repo/
├── backup/
│   └── appdb/
│       ├── 20260227-155828F/          ← full backup
│       │   ├── backup.manifest.gz     ← encrypted manifest
│       │   └── bundle/                ← bundled data files
│       └── 20260227-155951F_20260227-155954D/  ← diff backup
└── archive/
    └── appdb/
        └── 16-1/
            └── 0000000100000000/
                ├── 000000010000000000000002-<sha1>.zst  ← archived WAL
                └── 000000010000000000000003-<sha1>.zst
```

---

### 2.2 nginx S3 TLS Proxy

#### Why nginx and not stunnel or socat?
nginx is already in the Docker ecosystem, widely understood, has a small
footprint on Alpine, and can handle the streaming needs of large backup
transfers natively.

#### Certificate Generation
The `nginx/generate-certs.sh` script runs at container startup:
```sh
openssl req -x509 -nodes -days 3650 \
    -newkey rsa:2048 \
    -keyout /etc/nginx/certs/server.key \
    -out    /etc/nginx/certs/server.crt \
    -subj "/CN=s3-proxy/O=pgbackrest/C=ID" \
    -addext "subjectAltName=DNS:s3-proxy,DNS:localhost,IP:127.0.0.1"
```
Key details:
- **CN=s3-proxy** matches the Docker service name used as the endpoint
- **SAN** includes `DNS:s3-proxy` which is what pgBackRest resolves
- **3650 days** (10 years) — no expiry concern for dev/internal use
- **-nodes** — no passphrase on the key (nginx reads it unattended)
- Cert is generated only if it doesn't exist (idempotent across restarts)

#### nginx.conf Deep-Dive
```nginx
server {
    listen 443 ssl;
    server_name s3-proxy;

    ssl_certificate     /etc/nginx/certs/server.crt;
    ssl_certificate_key /etc/nginx/certs/server.key;
    ssl_protocols       TLSv1.2 TLSv1.3;   # Drop TLS 1.0/1.1

    client_max_body_size 0;     # No upload size limit (backup files can be GBs)

    location / {
        proxy_pass http://rustfs:9000;
        proxy_set_header Host $http_host;  # Preserve S3 virtual-host header

        proxy_buffering off;               # Stream directly — don't buffer in nginx
        proxy_request_buffering off;       # Don't buffer uploads either

        # Long timeouts for large backup chunks
        proxy_connect_timeout 300;
        proxy_send_timeout 300;
        proxy_read_timeout 300;
    }
}
```

**Why `proxy_buffering off`?** Backup files can be hundreds of MBs. Without
disabling buffering, nginx would try to buffer the entire response in memory
or on disk before forwarding it, causing timeouts and memory exhaustion.

**Why `proxy_set_header Host $http_host`?** S3 uses the Host header for
virtual-hosted bucket addressing. Some S3 clients send `Host: s3-proxy`
and RustFS needs to see that to route the request correctly with path-style
addressing (`/bucket/key`).

#### pgBackRest TLS Verification
```ini
repo1-storage-verify-tls=n
```
This disables certificate chain verification. Since we use a self-signed cert,
there's no CA to verify against. In production, replace with a proper cert
and set `repo1-storage-verify-tls=y`.

---

### 2.3 PostgreSQL Container

#### Dockerfile Walkthrough
```dockerfile
FROM postgres:16.3
```
The official `postgres:16.3` image is based on Debian Bookworm. It already
contains `initdb`, `pg_ctl`, `psql`, and the official entrypoint script at
`/usr/local/bin/docker-entrypoint.sh`.

```dockerfile
RUN apt-get install -y pgbackrest cron curl ca-certificates gettext-base
```
- **pgbackrest**: The backup tool itself
- **cron**: For scheduled backups
- **curl**: For health check scripts
- **ca-certificates**: For TLS validation
- **gettext-base**: Provides `envsubst` for template rendering

```dockerfile
RUN mkdir -p /etc/pgbackrest /etc/pgbackrest/conf.d \
    /var/log/pgbackrest /var/lib/postgresql/pgbackrest-spool \
    && chown -R postgres:postgres ...
```
These directories are created in the image layer. The `chown` at build time
sets ownership that persists into the container. However, the spool path
`/var/lib/postgresql/pgbackrest-spool` lives under the `db_data` volume
mount point — so at runtime, the volume overlay covers these built-in
directories, and the entrypoint's `chown` call reinforces ownership.

```dockerfile
ENTRYPOINT ["/scripts/docker-entrypoint-custom.sh"]
```
This **replaces** the official entrypoint. Our custom entrypoint does its
setup, then calls the official one via `exec`.

#### Custom Entrypoint — Execution Order
The entrypoint runs as **root** (Docker default). The execution sequence is:

```
[root] generate-pgbackrest-conf.sh   → writes /etc/pgbackrest/pgbackrest.conf
[root] mkdir + chown + chmod          → fix ownership of all pgBackRest dirs
[root] write hook 01                  → /docker-entrypoint-initdb.d/01-pg_hba.sh
[root] write hook 02                  → /docker-entrypoint-initdb.d/02-create-pgbackrest-role.sh
[root] write hook 03                  → /docker-entrypoint-initdb.d/03-wal-config.sh
[root] write hook 04                  → /docker-entrypoint-initdb.d/04-pgbackrest-stanza.sh
[root] install cron jobs              → /var/spool/cron/crontabs/postgres
[root] start cron daemon              → runs in background
[root] launch background subshell     → stanza-create loop (& fork)
[root] exec docker-entrypoint.sh postgres  → becomes PostgreSQL process
         ↓
         [postgres image entrypoint, still as root initially]
         ↓ runs initdb if PGDATA is empty
         ↓ sources /docker-entrypoint-initdb.d/* as postgres user
              01-pg_hba.sh            → copies custom pg_hba.conf
              02-create-pgbackrest-role.sh → CREATE ROLE postgres
              03-wal-config.sh        → appends archive_command to postgresql.conf
              04-pgbackrest-stanza.sh → prints deferral message
              init-db.sh              → creates users, databases, schema, seed data
         ↓ starts PostgreSQL normally
         ↓
         [background subshell wakes up]
              pg_isready loop (up to 30 × 5s = 150s)
              su -s /bin/bash postgres -c "pgbackrest stanza-create"
              chown spool dirs again
              pgbackrest check
```

#### The initdb Hook System
The official `postgres` Docker image automatically runs all scripts in
`/docker-entrypoint-initdb.d/` in alphanumeric order, **only when PGDATA
is empty** (i.e., first start). Our entrypoint **writes** these hooks at
runtime rather than baking them in — this allows hooks to reference
runtime env vars (like `PGB_STANZA`) that aren't known at image build time.

#### pg_hba.conf Configuration
```
local   all  all              trust          # OS socket — no password (pgBackRest uses this)
host    all  all  127.0.0.1   scram-sha-256  # Loopback — password required
host    all  all  0.0.0.0/0   scram-sha-256  # Network — password required
```
The `local trust` line is critical: pgBackRest connects via the Unix domain
socket as OS user `postgres`, mapping to DB role `postgres`. With `trust`,
no password is needed. All network connections (including Docker container
to container) use `scram-sha-256`.

#### PostgreSQL Tuning Parameters
```bash
-c max_connections=300           # Supports many concurrent app connections
-c shared_buffers=2GB            # 25% of RAM — main PostgreSQL cache
-c effective_cache_size=6GB      # 75% of RAM — query planner hint
-c maintenance_work_mem=512MB    # For VACUUM, CREATE INDEX
-c work_mem=32MB                 # Per-sort/hash operation
-c max_worker_processes=8        # Background worker slots
-c max_parallel_workers_per_gather=4
-c max_parallel_workers=8
-c random_page_cost=1.1          # SSD-optimized (vs 4.0 for HDD)
-c effective_io_concurrency=200  # SSD — many concurrent I/O operations
-c default_statistics_target=100 # More accurate query planning statistics
-c deadlock_timeout=1s
```
These are passed as CLI flags to `postgres`, which override values in
`postgresql.conf`. They take effect on every start.

---

### 2.4 pgBackRest Configuration

#### Generated Config Structure
The file `/etc/pgbackrest/pgbackrest.conf` has three sections:

```ini
[appdb]                   ← Stanza: maps pgBackRest to a PostgreSQL cluster
pg1-path=/var/lib/postgresql/data
pg1-port=5432
pg1-database=postgres     ← Database to connect to for backup coordination

[global]                  ← All repos, encryption, compression, retention
repo1-type=s3
...

[global:archive-push]     ← Archive-push-specific overrides
compress-level=3
process-max=2

[global:archive-get]      ← Archive-get-specific overrides
process-max=2
```

#### What is a Stanza?
A **stanza** in pgBackRest is a named configuration that maps to exactly one
PostgreSQL cluster. It defines:
- Where PostgreSQL stores its data (`pg1-path`)
- How to connect to PostgreSQL (`pg1-port`, `pg1-database`)
- Where to store backups (the repository — S3 in our case)

The stanza name (`appdb`) appears in all pgBackRest commands and in the
S3 object paths. You can have multiple stanzas for multiple PostgreSQL
clusters, each with its own backup history.

#### The `stanza-create` Command
`pgbackrest --stanza=appdb stanza-create` does the following:
1. Connects to PostgreSQL to read the system identifier (`pg_control`)
2. Creates the S3 prefix `pgbackrest-repo/backup/appdb/` and
   `pgbackrest-repo/archive/appdb/`
3. Writes `archive.info` and `backup.info` — encrypted catalog files

This command is **idempotent** — running it multiple times is safe.

#### The `check` Command
`pgbackrest --stanza=appdb check` does the following:
1. Verifies pgBackRest config is valid
2. Forces a WAL segment switch: `SELECT pg_switch_wal()`
3. Waits for that segment to be archived (archive-push)
4. Confirms the segment appears in the S3 repository

If `check` passes, WAL archiving is confirmed working end-to-end.

---

### 2.5 Backup Service (Monitoring Sidecar)

#### Role Clarification
The `backup-service` container does **not** run `pgbackrest backup`. Here's
why: pgBackRest's backup command needs a connection to the running PostgreSQL
cluster AND read access to `$PGDATA`. While we mount `db_data` read-only,
running backup from a separate container would require configuring pgBackRest
for remote operation (via TLS or SSH host connections), which adds complexity.

Instead, **backup scheduling is on the postgres container** (via the cron
installed in the entrypoint), and backup-service only provides:
- Repository health monitoring (`pgbackrest info` every 30 min)
- A running cron process (health check target)

#### scheduler.sh Flow
```
generate-pgbackrest-conf.sh   → writes pgbackrest.conf in this container
wait_for_postgres()            → polls pg_isready (up to 180s)
install_crontab()              → writes */30 * * * * pgbackrest info
show_status()                  → prints current pgbackrest info to log
start cron                     → exec cron -f (foreground)
```

---

## 3. Startup Sequence — Step by Step

```
t=0s   rustfs-volume-init starts
       → chown -R 10001:10001 all rustfs volumes
       → exits successfully

t=1s   rustfs starts (waits for rustfs-volume-init)
       → binds :9000 (S3 API) and :9001 (console)
       → health check polls http://127.0.0.1:9000/health every 30s

t=40s  rustfs becomes healthy (passes health check)

t=40s  [parallel] rustfs-init-buckets starts
       → aws s3 mb s3://pgbackrest-repo
       → exits successfully

t=40s  [parallel] s3-proxy starts
       → generate-certs.sh → creates /etc/nginx/certs/server.{key,crt}
       → nginx starts, listens on :443
       → health check polls https://localhost:443/

t=50s  s3-proxy becomes healthy

t=50s  postgres starts (waits for rustfs healthy + s3-proxy healthy + init-buckets complete)
       → entrypoint runs as root:
         → generate-pgbackrest-conf.sh
         → chmod/chown all pgBackRest dirs
         → writes initdb hooks (01, 02, 03, 04)
         → installs cron for postgres user
         → starts cron daemon
         → forks background stanza-create subshell (sleeps 10s)
         → exec docker-entrypoint.sh postgres [flags]
           → if PGDATA empty: runs initdb
           → runs /docker-entrypoint-initdb.d/*.sh (init hooks)
             → 01: copies pg_hba.conf
             → 02: CREATE ROLE postgres WITH LOGIN SUPERUSER
             → 03: appends archive_command to postgresql.conf
             → 04: no-op (stanza creation deferred)
             → init-db.sh: creates app user, database, schema, seed data
           → starts PostgreSQL (listens on :5432)
       → health check: pg_isready every 10s

t=60s  postgres becomes healthy (passes health check)
       → background subshell: pg_isready returns true
       → su -s /bin/bash postgres -c "pgbackrest stanza-create"
       → chown spool dirs
       → pgbackrest check (archives one WAL segment)
       → WAL archiving is now active

t=60s  backup-service starts (waits for postgres healthy + rustfs healthy + s3-proxy healthy)
       → generate-pgbackrest-conf.sh
       → wait_for_postgres (connects via pg_isready)
       → installs monitoring crontab
       → exec cron -f
```

---

## 4. WAL Archiving — How It Works

### What is WAL?
Write-Ahead Log (WAL) is PostgreSQL's durability mechanism. **Before** any
data page is modified, PostgreSQL writes a description of the change to the
WAL log. If the server crashes, PostgreSQL replays WAL on recovery.

WAL is stored in `$PGDATA/pg_wal/` as 16 MB segment files with names like:
```
000000010000000000000001   ← timeline 1, segment 1
000000010000000000000002   ← timeline 1, segment 2
```

### archive_command
When `archive_mode = on`, PostgreSQL calls `archive_command` for each
completed WAL segment:
```bash
archive_command = 'pgbackrest --stanza=appdb archive-push %p'
```
`%p` is replaced with the full path to the WAL segment file, e.g.:
```bash
pgbackrest --stanza=appdb archive-push /var/lib/postgresql/data/pg_wal/000000010000000000000002
```

### Async Archiving
With `archive-async=y`, the `archive-push` command does **not** wait for the
S3 upload to complete before returning success to PostgreSQL. Instead:

1. pgBackRest copies the WAL file to the **spool directory**:
   `/var/lib/postgresql/pgbackrest-spool/archive/appdb/in/`
2. Returns success immediately to PostgreSQL
3. A background archiver process picks up the file and uploads to S3
4. On success, writes a `.ok` status file to `.../out/`

When PostgreSQL calls `archive-push` for the same segment again (if it hasn't
seen the `.ok` yet), pgBackRest checks the spool `.ok` file and returns
success immediately without re-uploading.

**Why does this matter?** If S3 is temporarily slow, synchronous archiving
would block PostgreSQL's WAL writer, causing performance degradation. Async
archiving decouples PostgreSQL from S3 latency.

### WAL Naming Convention
```
000000010000000000000002
│       │               └── segment number (hex) = 2
│       └── LSN high bits (8 hex chars)
└── timeline (8 hex chars) = timeline 1
```

### archive_timeout
```ini
archive_timeout = 300
```
Forces a WAL segment switch every 300 seconds even if the segment isn't full.
This limits the maximum data loss window to 5 minutes (the amount of WAL that
could exist only in memory and not yet archived).

### WAL Compression
```ini
wal_compression = on
```
PostgreSQL compresses individual WAL records before writing to disk. This
reduces WAL volume and speeds up archiving. Note: this is PostgreSQL's
internal compression, separate from pgBackRest's archive compression.

---

## 5. Backup Types — Full vs Differential

### Full Backup
```bash
pgbackrest --stanza=appdb --type=full backup
```
- Copies **every file** in `$PGDATA` to S3
- Creates a complete, self-contained backup set
- Can restore independently, without other backups
- Takes the most time and S3 space

Scheduled: **Sunday at 02:00** (`BACKUP_FULL_CRON_SCHEDULE=0 2 * * 0`)

### Differential Backup
```bash
pgbackrest --stanza=appdb --type=diff backup
```
- Copies only files **changed since the last full backup**
- References the prior full backup for files that haven't changed
- Faster and smaller than full, but requires the full backup to restore
- pgBackRest handles the reference chain automatically

Scheduled: **Monday–Saturday at 02:00** (`BACKUP_CRON_SCHEDULE=0 2 * * 1-6`)

### Incremental Backup (not scheduled, but available)
```bash
pgbackrest --stanza=appdb --type=incr backup
```
- Copies only files changed since the **last backup** (full or diff)
- Smallest and fastest; requires the full chain to restore
- pgBackRest manages chain references automatically

### Block-Level Incremental (`repo1-block=y`)
This is pgBackRest 2.46+ feature. For files larger than a threshold,
pgBackRest doesn't re-copy the entire file even if it changed — it computes
which **blocks** (8KB PostgreSQL pages) within the file changed and stores
only those blocks.

Effect in our test: A diff backup after inserting data was only **408 bytes**
in the repository, because only a handful of data pages changed.

### File Bundling (`repo1-bundle=y`)
PostgreSQL data directories contain thousands of small files (one per table
and index, plus configuration files). Uploading thousands of tiny objects to
S3 is slow due to per-request overhead. File bundling groups small files
together into larger bundle objects, reducing S3 API calls.

### Backup Labels
pgBackRest backup labels encode the start time:
```
20260227-155828F          ← Full backup, started 2026-02-27 15:58:28 UTC
20260227-155951F_20260227-155954D  ← Diff backup: based on 155951F full, started 155954
```
Format: `YYYYMMDD-HHMMSS[type]` where type is `F`=full, `D`=diff, `I`=incr.

### Retention Policy
```ini
repo1-retention-full=4    # Keep 4 most recent full backups
repo1-retention-diff=7    # Keep 7 differential backups per full
```
pgBackRest automatically expires old backups after each new backup completes.
WAL archives older than the oldest retained backup are also expired.

---

## 6. Encryption Deep-Dive

### Algorithm: AES-256-CBC
```ini
repo1-cipher-type=aes-256-cbc
repo1-cipher-pass=<64-byte passphrase>
```

**AES-256** = 256-bit key Advanced Encryption Standard (symmetric block cipher)  
**CBC** = Cipher Block Chaining mode — each block XOR'd with previous ciphertext

### What Gets Encrypted?
Everything in the S3 repository:
- `backup.info` — the backup catalog
- `archive.info` — the WAL archive catalog
- All backup data files (bundled and block-incremental)
- All archived WAL segments (stored as `.zst` with encryption layered on top)

The encryption happens **inside pgBackRest** before upload. S3 only ever
sees ciphertext. Neither RustFS nor the nginx proxy can read the data.

### Key Derivation
pgBackRest derives the actual AES key from the passphrase using OpenSSL's
`EVP_BytesToKey` (MD5-based). The passphrase itself is the 64-byte base64
string in `repo1-cipher-pass`.

### Generating a Strong Passphrase
```bash
openssl rand -base64 48
# Produces: zWaf6XtpjIVZC5444yXB+cgFDFl7MxGlgkZSaoPvTGirhPygu4jOKOXf9LO4vjfO
```
This generates 48 bytes of random data, base64-encoded to 64 characters.

### Critical Warning
**If you lose the passphrase, ALL backups are unrecoverable.** Store it in
a secure secrets manager (HashiCorp Vault, AWS Secrets Manager, etc.). Never
commit it to version control.

### Where the Passphrase Lives
1. In `.env` as `PGB_REPO1_CIPHER_PASS`
2. Passed to the postgres container as an environment variable
3. Written into `pgbackrest.conf` by `generate-pgbackrest-conf.sh`
4. pgBackRest reads it from config for every backup/restore operation

---

## 7. Compression Deep-Dive

### Algorithm: Zstandard (zst)
```ini
compress-type=zst
compress-level=3
```

**Zstandard (zstd)** was developed by Facebook and is now an IETF standard.
It's significantly faster than gzip at equivalent or better compression ratios.

### Compression Level Guide
| Level | Speed | Ratio | Use Case |
|-------|-------|-------|----------|
| 1 | Fastest | Lowest | Real-time, very large databases |
| 3 | Fast | Good | **Default — balanced** |
| 6 | Medium | Better | Slower storage, cost optimization |
| 9 | Slow | High | Archival, maximum storage savings |
| 19 | Very slow | Highest | Maximum compression |

Our config uses **level 3** — fast enough not to slow down WAL archiving
while still achieving ~87% compression on PostgreSQL data (39.8MB → 5.2MB).

### Observed Compression Results
```
Full backup:
  database size:       39.8MB    ← actual PostgreSQL data pages
  backup size:          5.2MB    ← after compression + encryption in S3
  ratio:               13%       ← stored 87% smaller

Differential backup:
  database size:       8.3KB     ← only changed pages
  backup size:         408B      ← tiny — block incremental + compression
```

### WAL Compression vs Backup Compression
There are **two separate compression stages**:

1. **PostgreSQL WAL compression** (`wal_compression=on` in `postgresql.conf`):
   Compresses individual WAL records at the database level before writing to
   `pg_wal/`. This is an internal PostgreSQL feature.

2. **pgBackRest archive compression** (`compress-type=zst` in pgbackrest.conf):
   When archiving a WAL segment to S3, pgBackRest compresses the entire
   16 MB segment file. The `.zst` extension in S3 object names indicates this:
   `000000010000000000000002-<sha1>.zst`

These two compressions stack: PostgreSQL-compressed WAL records are then
Zstandard-compressed by pgBackRest.

---

## 8. S3 Repository Layout

```
pgbackrest-repo/
│
├── backup/
│   └── appdb/
│       ├── backup.info               ← Encrypted catalog of all backups
│       ├── backup.info.copy          ← Redundant copy
│       │
│       ├── 20260227-155828F/         ← Full backup
│       │   ├── backup.manifest       ← Encrypted file list + checksums
│       │   ├── backup.manifest.copy  ← Redundant copy
│       │   └── bundle/
│       │       ├── 1                 ← Bundled small files (encrypted + compressed)
│       │       ├── 2
│       │       └── ...
│       │
│       └── 20260227-155951F_20260227-155954D/  ← Diff backup
│           ├── backup.manifest
│           ├── backup.manifest.copy
│           └── bundle/
│               └── 1                ← Only changed blocks (very small)
│
└── archive/
    └── appdb/
        └── 16-1/                    ← PostgreSQL major version 16, system ID suffix
            ├── archive.info          ← Encrypted WAL archive catalog
            ├── archive.info.copy
            └── 0000000100000000/    ← WAL segment range directory
                ├── 000000010000000000000002-d7eaea323af48302857f1edebe0935e38b95ec46.zst
                ├── 000000010000000000000003-490b9579b1b2dece15f2e0ff33acff813ca3bf62.zst
                └── ...
```

### WAL Object Naming
```
000000010000000000000002  -  d7eaea323af48302857f1edebe0935e38b95ec46  .zst
│                              │                                          │
WAL segment name               SHA1 hash of the uncompressed segment      compression
```
The SHA1 hash allows pgBackRest to detect if the same segment name was
archived with different content (split-brain detection).

### The `.info` Files
`backup.info` and `archive.info` are the pgBackRest catalogs. They contain:
- Database system identifier (links backups to a specific PostgreSQL instance)
- Backup history (labels, timestamps, WAL start/stop)
- Checksum of each backup set

These files are what pgBackRest reads when you run `pgbackrest info`.
They are **encrypted** — you cannot read them directly from S3.

---

## 9. Environment Variable Reference

All variables with defaults. The `PGB_*` prefix is our convention (not pgBackRest's).

### PostgreSQL Variables
| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `POSTGRES_USER` | ✅ | — | Superuser created by `initdb`. **Must not be `postgres`** in this setup (we create `postgres` manually for pgBackRest). |
| `POSTGRES_PASSWORD` | ✅ | — | Superuser password |
| `TEST_DEV_USER` | ✅ | — | Application user created by `init-db.sh` |
| `TEST_DEV_PASSWORD` | ✅ | — | App user password |
| `TEST_DEV_DB` | ✅ | — | Application database name |
| `POSTGRES_REPLICATION_USER` | ✅ | — | Replication user |
| `POSTGRES_REPLICATION_PASSWORD` | ✅ | — | Replication password |
| `DEFAULT_ADMIN_USERNAME` | ❌ | `admin` | Seeded into schema |
| `DEFAULT_ADMIN_SECRET` | ❌ | `secret` | Admin password in seed |
| `DEFAULT_ADMIN_SALT` | ❌ | `salt` | Admin salt in seed |

### PostgreSQL Tuning Variables (all optional)
| Variable | Default |
|----------|---------|
| `PG_MAX_CONNECTIONS` | `300` |
| `PG_SHARED_BUFFERS` | `2GB` |
| `PG_EFFECTIVE_CACHE_SIZE` | `6GB` |
| `PG_MAINTENANCE_WORK_MEM` | `512MB` |
| `PG_WORK_MEM` | `32MB` |
| `PG_MAX_WORKER_PROCESSES` | `8` |
| `PG_MAX_PARALLEL_WORKERS_PER_GATHER` | `4` |
| `PG_MAX_PARALLEL_WORKERS` | `8` |
| `PG_RANDOM_PAGE_COST` | `1.1` (SSD) |
| `PG_EFFECTIVE_IO_CONCURRENCY` | `200` (SSD) |

### RustFS Variables
| Variable | Required | Default |
|----------|----------|---------|
| `RUSTFS_ACCESS_KEY` | ✅ | — |
| `RUSTFS_SECRET_KEY` | ✅ | — |
| `RUSTFS_ENDPOINT` | ❌ | `http://rustfs:9000` |
| `RUSTFS_REGION` | ❌ | `us-east-1` |
| `RUSTFS_BUCKET_WAL` | ❌ | `pg-wal-archive` (legacy, unused) |
| `RUSTFS_BUCKET_BASE` | ❌ | `pg-base-backups` (legacy, unused) |

### pgBackRest Variables (PGB_* prefix)
| Variable | Required | Default | Notes |
|----------|----------|---------|-------|
| `PGB_STANZA` | ❌ | `appdb` | Must match PostgreSQL db name |
| `PGB_REPO1_S3_ENDPOINT` | ✅ | `s3-proxy` | Docker service name |
| `PGB_REPO1_S3_BUCKET` | ✅ | `pgbackrest-repo` | Must exist before use |
| `PGB_REPO1_S3_REGION` | ❌ | `us-east-1` | S3 region (any for RustFS) |
| `PGB_REPO1_S3_KEY` | ✅ | — | RustFS access key |
| `PGB_REPO1_S3_KEY_SECRET` | ✅ | — | RustFS secret key |
| `PGB_REPO1_PATH` | ❌ | `/repo1` | Path prefix inside bucket |
| `PGB_REPO1_STORAGE_PORT` | ❌ | `443` | HTTPS port on s3-proxy |
| `PGB_REPO1_CIPHER_TYPE` | ❌ | `aes-256-cbc` | Only supported cipher |
| `PGB_REPO1_CIPHER_PASS` | ✅ | — | 64-byte passphrase |
| `PGB_COMPRESS_TYPE` | ❌ | `zst` | Options: `none`, `gz`, `bz2`, `lz4`, `zst` |
| `PGB_COMPRESS_LEVEL` | ❌ | `3` | 1–19 for zst |
| `PGB_REPO1_RETENTION_FULL` | ❌ | `4` | Number of full backups to keep |
| `PGB_REPO1_RETENTION_DIFF` | ❌ | `7` | Diff backups per full to keep |
| `PGB_PROCESS_MAX` | ❌ | `2` | Parallel processes for backup/restore |
| `BACKUP_CRON_SCHEDULE` | ❌ | `0 2 * * 1-6` | Differential backup schedule |
| `BACKUP_FULL_CRON_SCHEDULE` | ❌ | `0 2 * * 0` | Full backup schedule |

---

## 10. pgBackRest Configuration Reference

### Full Generated `pgbackrest.conf` Annotated

```ini
# =============================================================================
# Stanza section — defines the PostgreSQL cluster
# =============================================================================
[appdb]
pg1-path=/var/lib/postgresql/data   # PGDATA — must match actual data directory
pg1-port=5432                        # PostgreSQL port
pg1-database=postgres                # Database to connect for backup coordination
                                     # (must be a superuser-accessible database)

# =============================================================================
# Global section — repository and feature settings
# =============================================================================
[global]

# --- S3 Repository ---
repo1-type=s3                        # Repository type
repo1-s3-endpoint=s3-proxy           # Hostname pgBackRest connects to
repo1-s3-bucket=pgbackrest-repo      # S3 bucket name
repo1-s3-region=us-east-1            # AWS region (used in request signing)
repo1-s3-key=rustfsadmin             # Access key for HMAC signing
repo1-s3-key-secret=<secret>         # Secret key for HMAC signing
repo1-s3-uri-style=path              # path = /bucket/key (vs host = bucket.endpoint)
repo1-storage-port=443               # Port to connect to (HTTPS)
repo1-storage-verify-tls=n           # Skip TLS cert verification (self-signed)
repo1-path=/repo1                    # Path prefix within bucket

# --- Encryption ---
repo1-cipher-type=aes-256-cbc        # Encryption algorithm
repo1-cipher-pass=<passphrase>       # Encryption passphrase

# --- Compression ---
compress-type=zst                    # Zstandard compression
compress-level=3                     # Compression level (balanced)

# --- Advanced Backup Features ---
repo1-bundle=y                       # Bundle small files together
repo1-block=y                        # Block-level incremental (page-level diff)

# --- Retention ---
repo1-retention-full=4               # Keep 4 full backups
repo1-retention-diff=7               # Keep 7 diff backups per full

# --- Performance ---
process-max=2                        # Parallel processes for backup/restore
start-fast=y                         # Immediate checkpoint at backup start
                                     # (reduces backup window at cost of brief I/O spike)

# --- Logging ---
log-level-console=info               # Print INFO+ to stdout
log-level-file=detail                # Log DETAIL+ to log files
log-path=/var/log/pgbackrest         # Log directory

# --- Async Archiving ---
archive-async=y                      # Return immediately from archive-push
spool-path=/var/lib/postgresql/pgbackrest-spool  # Local spool for async

# =============================================================================
# Archive-push section — overrides for WAL archiving
# =============================================================================
[global:archive-push]
compress-level=3                     # Zst level for WAL files
process-max=2                        # Parallel WAL upload processes

# =============================================================================
# Archive-get section — overrides for WAL recovery
# =============================================================================
[global:archive-get]
process-max=2                        # Parallel WAL download processes
```

### URI Style: Path vs Host
```ini
repo1-s3-uri-style=path
```
AWS S3 uses **virtual-hosted style** by default: `https://bucket.s3.amazonaws.com/key`  
RustFS and most self-hosted S3 implementations use **path style**: `https://host/bucket/key`

Path style must be explicitly set because pgBackRest defaults to host style.

---

## 11. Docker Networking & Dependencies

### Network
```yaml
networks:
  wal-network:
    driver: bridge
```
All containers share a single Docker bridge network. Containers communicate
using their **service names** as hostnames (Docker DNS). For example,
`postgres-wal` resolves `rustfs` to the RustFS container IP.

### Dependency Graph
```
rustfs-volume-init
    └── rustfs (waits: service_completed_successfully)
              ├── s3-proxy (waits: service_healthy)
              │       └── postgres (waits: service_healthy)
              │                   └── backup-service (waits: service_healthy)
              └── rustfs-init-buckets (waits: service_healthy)
                          └── postgres (waits: service_completed_successfully)
```

### Condition Types
- `service_completed_successfully`: Container must have exited with code 0
- `service_healthy`: Container must pass its health check
- `service_started`: Container process has started (no health check required)

### Port Exposures
| Port | Service | Access |
|------|---------|--------|
| `5432` | postgres-wal | Application connections |
| `9000` | rustfs | S3 API (direct HTTP, for `aws` CLI tools) |
| `9001` | rustfs | Web console |
| `443` | s3-proxy | Not exposed externally (internal only) |

Note: Port 443 (s3-proxy) is **not** mapped to the host. pgBackRest reaches
it via Docker DNS (`s3-proxy:443`), not through the host network.

---

## 12. Restore Operations — Complete Guide

### Understanding Delta Mode
```bash
pgbackrest --stanza=appdb restore --delta
```
Without `--delta`: pgBackRest **deletes all files** in `$PGDATA` before
restoring — this is destructive and slow.

With `--delta`: pgBackRest compares checksums of existing files against the
backup manifest. Only files that differ (or are missing) are downloaded.
This is much faster for incremental restores.

**Always use `--delta` unless you suspect filesystem corruption.**

### Restore to Latest (Most Common)
```bash
# Step 1: Stop PostgreSQL
docker compose stop postgres

# Step 2: Restore from the most recent backup + replay all available WAL
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb restore --delta"

# Step 3: Restart PostgreSQL (it will replay WAL automatically)
docker compose start postgres
```

After restore, PostgreSQL enters **recovery mode**. It replays WAL segments
from the archive (retrieved via `archive_command` → `archive-get`) until it
reaches the end of available WAL, then promotes to a normal primary.

### Point-in-Time Recovery (PITR)
```bash
# Stop postgres
docker compose stop postgres

# Restore to a specific timestamp
docker exec postgres-wal su -s /bin/bash postgres -c "
    pgbackrest --stanza=appdb restore --delta \
        --type=time \
        --target='2026-02-27 15:59:59+00' \
        --target-action=promote
"

# Start postgres
docker compose start postgres
```

**How PITR works internally:**
1. pgBackRest selects the most recent backup that started **before** the target
2. Restores that backup's files to `$PGDATA`
3. Writes a `recovery.signal` file (PostgreSQL 12+ recovery trigger)
4. Writes `postgresql.auto.conf` with `recovery_target_time` and
   `recovery_target_action=promote`
5. PostgreSQL starts in recovery mode, replays WAL up to the target time
6. When target time is reached: promotes to primary

### Restore to a Specific Backup
```bash
# List backups to find the label
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb info"

# Restore that specific backup (no WAL replay beyond backup stop point)
docker exec postgres-wal su -s /bin/bash postgres -c "
    pgbackrest --stanza=appdb restore --delta \
        --set=20260227-155828F \
        --type=immediate \
        --target-action=promote
"
```

`--type=immediate` stops recovery as soon as the backup's consistent point is
reached, without replaying any additional WAL.

### Recovery Target Types
| Type | Option | Description |
|------|--------|-------------|
| Default | (none) | Replay all available WAL |
| Time | `--type=time --target='YYYY-MM-DD HH:MM:SS+TZ'` | Stop at timestamp |
| LSN | `--type=lsn --target='0/4000060'` | Stop at Log Sequence Number |
| XID | `--type=xid --target='12345'` | Stop at transaction ID |
| Name | `--type=name --target='my_savepoint'` | Stop at named restore point |
| Immediate | `--type=immediate` | Stop at consistent point |

### Target Actions
| Action | Description |
|--------|-------------|
| `promote` | Promote to primary after reaching target (default for most cases) |
| `pause` | Pause recovery; manually inspect, then `SELECT pg_wal_replay_resume()` |
| `shutdown` | Shut down server after reaching target |

---

## 13. The PGB_ Prefix — Why It Exists

This is one of the most important design decisions in this project.

### What pgBackRest Does with Environment Variables
pgBackRest reads **all** environment variables whose names begin with
`PGBACKREST_` and treats them as command-line option overrides. The mapping:
- `PGBACKREST_STANZA` → `--stanza`
- `PGBACKREST_REPO1_S3_HOST` → `--repo1-s3-host` (deprecated option!)
- `PGBACKREST_HOST_TYPE` → `--host-type` (invalid option → error)

### What Went Wrong with `PGBACKREST_*` Prefix
In earlier iterations, all env vars used the `PGBACKREST_` prefix:
```yaml
PGBACKREST_REPO1_S3_ENDPOINT: rustfs:9000
PGBACKREST_REPO1_STORAGE_PORT: 9000
PGBACKREST_HOST_TYPE: none
```

pgBackRest read `PGBACKREST_REPO1_S3_ENDPOINT` as `repo1-s3-endpoint=rustfs:9000`
but **also** tried to interpret `PGBACKREST_REPO1_S3_HOST` as the deprecated
`repo1-s3-host` option, which maps to `repo1-storage-host`. Combined with
`PGBACKREST_HOST_TYPE=none` being read as `host-type=none` (not a valid option),
the connection logic was silently broken, causing TLS errors later.

### The Fix
Rename all env vars to `PGB_*`. pgBackRest ignores these entirely.
The `generate-pgbackrest-conf.sh` script reads them and writes them into
the config file explicitly — pgBackRest reads config from file, not from env.

### Rule of Thumb
**Never** set environment variables starting with `PGBACKREST_` in any
container running pgBackRest, unless you deliberately want pgBackRest to
use them as CLI overrides (and you understand exactly what they do).

---

## 14. The TLS Proxy — Why It Exists

### The Fundamental Problem
pgBackRest's S3 client is implemented in C using libcurl. The option
`repo1-storage-verify-tls=n` disables certificate verification, but it does
**not** allow plain HTTP. The `repo1-type=s3` implementation always uses
HTTPS for connections, with no HTTP fallback.

Attempting to connect to `http://rustfs:9000` via pgBackRest produces:
```
[101]: TLS error [1:167772427] wrong version number
```
This error means: "I tried to do a TLS handshake, but the server sent a plain
HTTP response instead of a TLS ClientHello."

### Why Not Add TLS to RustFS?
RustFS can be configured with TLS certificates, but:
1. It requires providing cert/key files via environment variables or volume mounts
2. The cert generation and management adds similar complexity to the proxy approach
3. nginx is more controllable and debuggable than RustFS's TLS configuration

The proxy approach also provides an architectural benefit: it can be replaced
independently (e.g., with a real CA-signed cert, or replaced with stunnel or
an AWS Load Balancer in production) without touching the database container.

### Alternative Approaches (Not Used)
1. **RustFS with TLS**: Possible, but requires cert management in RustFS
2. **pgBackRest `repo-host`**: Configures pgBackRest remote operation, but
   that's for multi-host deployments, not fixing the HTTP/HTTPS problem
3. **Compile pgBackRest with HTTP support**: Not possible — it's hardcoded

---

## 15. Spool Directory — Why It Moved

### Original Location: Docker Named Volume
```yaml
volumes:
  pgbackrest_spool:

services:
  postgres:
    volumes:
      - pgbackrest_spool:/var/spool/pgbackrest
```

### The Problem: macOS Docker Volume UID Mapping
On macOS with Docker Desktop, Docker named volumes run in a Linux VM.
When a container creates files in a named volume, the UID/GID in the volume
can differ from what the container's `/etc/passwd` expects.

Symptoms:
- `ls -la /var/spool/pgbackrest` showed UID `100:103` (unmapped IDs)
- `chown -R postgres:postgres` appeared to succeed but files remained UID 100
- pgBackRest archive-push: `[41] Permission denied` on `.ok` status files

### Root Cause
Docker Desktop on macOS uses a translation layer (osxfs or virtiofs) between
macOS filesystem and the Linux VM. Named volume UIDs can be mis-mapped when
the volume is first initialized by a container with a different UID than the
final consumer.

### The Fix: Use db_data Volume Instead
The `/var/lib/postgresql/data` directory (`db_data` volume) already works
correctly with the `postgres` user (UID 999) because the official
`postgres:16.3` image initializes this volume as the `postgres` user.
Placing the spool under this path inherits the correct ownership:
```
/var/lib/postgresql/pgbackrest-spool   ← inside db_data volume
```
The `postgres` user (UID 999) owns the `db_data` volume, so any subdirectory
created under it by the `postgres` user has correct ownership.

---

## 16. The `postgres` Role — Why It Was Created

### The Problem
pgBackRest connects to PostgreSQL using the **operating system user** running
the pgBackRest process. When we run:
```bash
su -s /bin/bash postgres -c "pgbackrest stanza-create"
```
...pgBackRest connects to PostgreSQL via Unix socket as OS user `postgres`,
which maps to DB role `postgres` (that's how `local trust` auth works).

But our PostgreSQL superuser is `pgadmin` (set via `POSTGRES_USER=pgadmin`).
The role `postgres` doesn't exist → connection fails:
```
FATAL: role "postgres" does not exist
```

### The Fix: initdb Hook
`/docker-entrypoint-initdb.d/02-create-pgbackrest-role.sh` creates the role:
```sql
CREATE ROLE postgres WITH LOGIN SUPERUSER;
```
This runs during first start, as part of the initdb hook sequence, using the
`pgadmin` superuser to create the `postgres` superuser.

### Why Not Just Use `pgadmin`?
pgBackRest determines which DB user to connect as from the OS user running
the process. You can override it with `pg1-user` in pgbackrest.conf, but
that changes the authentication path. The simpler approach is to create the
`postgres` role that pgBackRest expects.

### Why `local trust`?
```
local  all  all  trust
```
The `trust` method on local socket connections means: if you are OS user
`postgres` and connect via socket, you're authenticated without a password.
This is appropriate because:
1. Local socket access requires OS-level access to the socket file
2. pgBackRest runs on the same host as PostgreSQL (same container)
3. The `postgres` OS user already has full access to `$PGDATA`

---

## 17. Cron Schedule Logic

### Backup Cron (on postgres-wal container)
File: `/var/spool/cron/crontabs/postgres`
```cron
# Full backup — Sunday at 02:00 UTC
0 2 * * 0  pgbackrest --stanza=appdb --type=full backup >> /var/log/pgbackrest-cron.log 2>&1

# Differential backup — Monday-Saturday at 02:00 UTC
0 2 * * 1-6  pgbackrest --stanza=appdb --type=diff backup >> /var/log/pgbackrest-cron.log 2>&1
```

This runs as the `postgres` user (the cron file is in `/var/spool/cron/crontabs/postgres`).

### Monitoring Cron (on backup-service container)
File: `/var/spool/cron/crontabs/root`
```cron
# Repository status check every 30 minutes
*/30 * * * *  pgbackrest --stanza=appdb info >> /var/log/pgbackrest-cron.log 2>&1
```

### Cron Syntax Reference
```
┌──── minute (0-59)
│  ┌─── hour (0-23)
│  │  ┌── day of month (1-31)
│  │  │  ┌─ month (1-12)
│  │  │  │  ┌ day of week (0-7, 0 and 7 = Sunday)
│  │  │  │  │
0  2  *  *  0    → Sunday at 02:00
0  2  *  *  1-6  → Monday through Saturday at 02:00
*/30 * * * *     → Every 30 minutes
```

---

## 18. Health Checks

### rustfs
```yaml
test: ["CMD", "sh", "-c",
  "curl -sf http://127.0.0.1:9000/health && curl -sf http://127.0.0.1:9001/rustfs/console/health"]
interval: 30s
timeout: 10s
retries: 5
start_period: 40s
```
Two endpoints checked: S3 API and web console. `start_period: 40s` gives
RustFS time to initialize erasure coding volumes before health checking starts.

### s3-proxy
```yaml
test: ["CMD-SHELL", "wget -q --spider --no-check-certificate https://localhost:443/ || exit 0"]
interval: 10s
timeout: 5s
retries: 3
start_period: 10s
```
Uses `wget` (available in Alpine) to test HTTPS. `--no-check-certificate`
accepts the self-signed cert. `|| exit 0` makes the check pass even if nginx
returns a non-2xx response (a 400/502 from nginx still means nginx is running).

### postgres
```yaml
test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER} -d ${TEST_DEV_DB} || exit 1"]
interval: 10s
timeout: 5s
retries: 5
start_period: 30s
```
`pg_isready` does a lightweight connection test — no actual query, just a
connection handshake. Uses the superuser and application database.

### backup-service
```yaml
test: ["CMD-SHELL", "pgrep -f 'cron' || exit 1"]
interval: 30s
timeout: 5s
retries: 3
```
Simply checks that a cron process is running. The backup-service's main job
is to keep cron alive for monitoring tasks.

---

## 19. Database Schema

The seed schema models a multi-tenant SaaS e-commerce application with 5 tables.

### Entity Relationship
```
tenants (1)
    └── users (N)        — 1 tenant has many users
    └── products (N)     — 1 tenant has many products
    └── orders (N)       — 1 tenant has many orders
              └── order_items (N)  — 1 order has many items
                       └── products (FK)  — each item references a product
```

### Table Summaries

#### `tenants`
| Column | Type | Notes |
|--------|------|-------|
| id | UUID | PK, `uuid_generate_v4()` |
| name | VARCHAR(120) | Tenant display name |
| slug | VARCHAR(60) | Unique, URL-safe identifier |
| plan | VARCHAR(30) | `free`/`starter`/`pro`/`enterprise` CHECK |
| is_active | BOOLEAN | Soft-delete flag |
| created_at / updated_at | TIMESTAMPTZ | Audit timestamps |

#### `users`
| Column | Type | Notes |
|--------|------|-------|
| id | UUID | PK |
| tenant_id | UUID | FK → tenants(id) CASCADE |
| username | VARCHAR(60) | Unique per tenant |
| email | VARCHAR(254) | Unique per tenant |
| password_hash | TEXT | bcrypt/argon2 hash |
| salt | TEXT | Password salt |
| role | VARCHAR(30) | `superadmin`/`admin`/`member`/`viewer` CHECK |
| is_active | BOOLEAN | |
| last_login_at | TIMESTAMPTZ | Nullable |

Trigram index on `username` for full-text search.

#### `products`
| Column | Type | Notes |
|--------|------|-------|
| id | UUID | PK |
| tenant_id | UUID | FK → tenants(id) CASCADE |
| sku | VARCHAR(60) | Unique per tenant |
| price | NUMERIC(12,2) | CHECK >= 0 |
| stock_qty | INTEGER | CHECK >= 0 |

#### `orders`
| Column | Type | Notes |
|--------|------|-------|
| id | UUID | PK |
| tenant_id | UUID | FK → tenants(id) CASCADE |
| user_id | UUID | FK → users(id) |
| status | VARCHAR(30) | `pending`/`confirmed`/`shipped`/`delivered`/`cancelled` CHECK |
| total_amount | NUMERIC(14,2) | Denormalized total |
| currency | CHAR(3) | ISO 4217 code |
| notes | TEXT | Nullable |

#### `order_items`
| Column | Type | Notes |
|--------|------|-------|
| id | UUID | PK |
| order_id | UUID | FK → orders(id) CASCADE |
| product_id | UUID | FK → products(id) |
| qty | INTEGER | CHECK > 0 |
| unit_price | NUMERIC(12,2) | Price at time of order |
| line_total | NUMERIC(14,2) | `GENERATED ALWAYS AS (qty * unit_price)` |

### Seed Data Counts
| Table | Count |
|-------|-------|
| tenants | 5 |
| users | ~500 (100 per tenant) |
| products | ~500 (100 per tenant) |
| orders | ~1000 initial |
| order_items | ~5000 initial |

---

## 20. Scenario Tests — What Each Tests

### `scenario_health` (5 tests)
| Test | What it checks |
|------|----------------|
| postgres container healthy | `docker compose ps postgres` shows "healthy" |
| rustfs container healthy | `docker compose ps rustfs` shows "healthy" |
| backup-service running | `docker compose ps backup-service` shows "running" |
| PostgreSQL connectivity | `SELECT version()` returns "PostgreSQL" |
| RustFS S3 API reachable | `curl -sf http://rustfs:9000/health` from backup-service |

### `scenario_pgbackrest_check` (5 tests)
| Test | What it checks |
|------|----------------|
| pgBackRest check | `pgbackrest check` — triggers WAL switch, verifies archiving |
| backup-service repo query | `pgbackrest info` from backup-service |
| archive_command set | `SHOW archive_command` contains "pgbackrest" |
| archive_mode = on | `SHOW archive_mode` = "on" |
| wal_level = replica | `SHOW wal_level` = "replica" |

### `scenario_wal_traffic` (4 tests)
| Test | What it checks |
|------|----------------|
| Insert 1000 rows | `INSERT INTO orders ...` succeeds |
| Mass UPDATE | `UPDATE products SET stock_qty...` succeeds |
| WAL switch | `SELECT pg_switch_wal()` succeeds |
| WAL archived | `pgbackrest info --output=json` shows "archive" key |

### `scenario_backup_full` (2 tests)
| Test | What it checks |
|------|----------------|
| Full backup runs | `pgbackrest backup --type=full` exits 0 |
| Full backup in catalog | JSON info shows `"type":"full"` |

### `scenario_backup_diff` (2 tests)
| Test | What it checks |
|------|----------------|
| Diff backup runs | `pgbackrest backup --type=diff` exits 0 |
| Diff backup in catalog | JSON info shows `"type":"diff"` |

### `scenario_backup_info` (2 tests)
| Test | What it checks |
|------|----------------|
| Text info output | `pgbackrest info` prints content |
| JSON info valid | `pgbackrest info --output=json` contains `"name"` key |

### `scenario_encryption` (3 tests)
| Test | What it checks |
|------|----------------|
| Cipher type | `grep ^repo1-cipher-type` in config = "aes-256-cbc" |
| Cipher pass set | `grep ^repo1-cipher-pass` is non-empty |
| Repo has content | `pgbackrest repo-ls backup` returns content |

### `scenario_compression` (4 tests)
| Test | What it checks |
|------|----------------|
| Compression type | `grep ^compress-type` = "zst" |
| Compression level | `grep ^compress-level` = "3" |
| Bundling enabled | `grep repo1-bundle` = "y" |
| Block incremental | `grep repo1-block` = "y" |

### `scenario_simulate_failure` (2 tests)
| Test | What it checks |
|------|----------------|
| Bad data inserted | INSERT with `*** SIMULATED BAD DATA ***` in notes |
| Count verified | Bad rows visible in orders table |

This scenario also saves a PITR target timestamp to `/tmp/pitr_target.txt`
for use by the `pitr` scenario.

### `scenario_restore_dry_run` (3 tests)
| Test | What it checks |
|------|----------------|
| Backups available | JSON info backup count > 0 |
| WAL archive available | JSON info has "archive" section |
| Repo accessible | `pgbackrest repo-ls backup` returns content |

### `scenario_pitr` (3 tests)
| Test | What it checks |
|------|----------------|
| Backups before target | JSON info has full/diff backup |
| WAL archive available | JSON info has archive section |
| PITR command shown | Prints the restore command for the saved timestamp |

### `scenario_retention` (4 tests)
| Test | What it checks |
|------|----------------|
| Full retention set | Config has `repo1-retention-full` |
| Diff retention set | Config has `repo1-retention-diff` |
| Full count ≤ limit | `fullCount <= PGB_REPO1_RETENTION_FULL` |
| Total backup count | Reports full + diff count |

### `scenario_verify_data` (7 tests)
| Test | What it checks |
|------|----------------|
| tenants non-empty | COUNT(*) > 0 |
| users non-empty | COUNT(*) > 0 |
| products non-empty | COUNT(*) > 0 |
| orders non-empty | COUNT(*) > 0 |
| order_items non-empty | COUNT(*) > 0 |
| FK integrity | No order_items without matching orders |
| Non-negative totals | No orders with total_amount < 0 |

---

## 21. Common Problems & Exact Fixes

### Problem: stanza-create fails — "role does not exist"
```
FATAL: role "root" does not exist
```
**Cause:** pgBackRest running as OS user `root`, connecting via socket, but
no `root` DB role exists.  
**Fix:** Use `su -s /bin/bash postgres -c "pgbackrest stanza-create"`.

```
FATAL: role "postgres" does not exist
```
**Cause:** `POSTGRES_USER` is not `postgres`, and the `postgres` role wasn't created.  
**Fix:** Ensure `02-create-pgbackrest-role.sh` ran. Check with:
```sql
SELECT rolname FROM pg_roles WHERE rolname = 'postgres';
```

### Problem: archive-push — "Permission denied" on spool
```
[041]: unable to get info for path/file '/var/spool/pgbackrest/.../.ok': [13] Permission denied
```
**Cause:** Spool directory owned by wrong UID (Docker volume UID mapping issue on macOS).  
**Fix (immediate):**
```bash
docker exec postgres-wal chown -R postgres:postgres /var/lib/postgresql/pgbackrest-spool
docker exec postgres-wal chmod -R 770 /var/lib/postgresql/pgbackrest-spool
```
**Fix (permanent):** Ensure spool path is under `db_data` volume, not a named volume.

### Problem: TLS error "wrong version number"
```
[101]: TLS error [1:167772427] wrong version number
```
**Cause:** pgBackRest trying HTTPS to an HTTP-only endpoint.  
**Fix:** Ensure `s3-proxy` service is running and healthy. Verify pgBackRest
config points to `s3-proxy:443` not `rustfs:9000`:
```bash
docker exec postgres-wal grep "endpoint\|port" /etc/pgbackrest/pgbackrest.conf
```

### Problem: "host-type" warning / "repo1-storage-host" conflict
```
WARN: --host-type option is not valid and will be ignored
```
**Cause:** A `PGBACKREST_HOST_TYPE` or `PGBACKREST_REPO1_S3_HOST` environment
variable is being read by pgBackRest.  
**Fix:** Rename all pgBackRest env vars from `PGBACKREST_*` to `PGB_*`.

### Problem: WAL archiving not working after restore
After a restore, PostgreSQL generates new WAL under the original timeline.
pgBackRest may reject archives that look like duplicates.  
**Fix:** Run `pgbackrest check` after restart to verify archiving is working.
If needed, run `pgbackrest stanza-upgrade` to update the catalog for a new
database system ID (only after a full restore that changes the system ID).

### Problem: Backup fails with "WAL segment not archived before timeout"
```
[082]: WAL segment 000000010000000000000003 was not archived before the 60000ms timeout
```
**Cause:** During backup, pgBackRest requires WAL from just before the backup
start to be archived. If archive-push is slow (e.g., large WAL backlog), this
times out.  
**Fix options:**
1. Increase the check timeout: add `archive-check-timeout=120` to `[global]`
2. Ensure WAL archiving is not backlogged: `pgbackrest check`
3. The spool `.ok` file check was also a cause in earlier iterations

### Problem: Differential backup larger than expected
**Cause:** No recent full backup exists (diff falls back to copying everything).  
**Fix:** Run a manual full backup first:
```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb --type=full backup"
```

### Problem: pgbackrest info shows "no valid backups"
```
status: error (no valid backups)
wal archive min/max (16): 000000010000000000000002/000000010000000000000002
```
**Normal state:** WAL archiving is working (archive min/max shows segments),
but no backup has been taken yet.  
**Fix:** Run a full backup:
```bash
docker exec postgres-wal su -s /bin/bash postgres -c \
    "pgbackrest --stanza=appdb --type=full backup"
```

### Problem: init-buckets fails with "connection refused"
**Cause:** `rustfs` not yet healthy when init-buckets ran.  
**Fix:** This shouldn't happen due to `depends_on: rustfs: condition: service_healthy`.
If it does, check rustfs health check is passing:
```bash
docker logs rustfs | tail -20
docker compose ps rustfs
```

---

## 22. Extending the System

### Adding a Second PostgreSQL Instance
1. Add a new `postgres2` service in `docker-compose.yml` with a different port
2. Create a new stanza name (e.g., `appdb2`) in a new `.env` variable
3. The new postgres container will generate its own `pgbackrest.conf` with
   `PGB_STANZA=appdb2`
4. Add `PGB2_*` variables if needed, or run separate configurations

### Adding a Real S3 Bucket (AWS)
1. Change in `.env`:
   ```
   PGB_REPO1_S3_ENDPOINT=s3.amazonaws.com
   PGB_REPO1_STORAGE_PORT=443
   PGB_REPO1_S3_REGION=us-east-1
   PGB_REPO1_S3_KEY=<AWS access key>
   PGB_REPO1_S3_KEY_SECRET=<AWS secret key>
   ```
2. Remove/disable the `s3-proxy` service from `docker-compose.yml`
   (AWS S3 already speaks HTTPS natively)
3. Change `repo1-storage-verify-tls=y` (or remove the line — `y` is default)
4. Remove `depends_on: s3-proxy` from postgres and backup-service

### Adding a Standby / Replica
pgBackRest supports configuring standby servers:
1. Add `pg2-path`, `pg2-host`, `pg2-host-user` to `pgbackrest.conf`
2. Set up SSH key trust between primary and standby
3. Configure `archive-copy=y` to copy archives to the standby

### Replacing Self-Signed Cert with a Real CA Cert
1. Obtain cert from Let's Encrypt or internal CA
2. Place `server.crt` and `server.key` in `nginx/certs/` (bind mount or secret)
3. Update `nginx/generate-certs.sh` to skip generation if cert exists
4. Change in pgbackrest.conf: `repo1-storage-verify-tls=y`

### Adding pgBackRest Monitoring with Prometheus
pgBackRest 2.36+ supports metrics export:
1. Add to `pgbackrest.conf`:
   ```ini
   metric-push=prometheus
   ```
2. Run `pgbackrest metric-push` on a schedule
3. Point Prometheus scraper at the exporter

### Increasing Backup Frequency
Change in `.env`:
```bash
# Differential every 6 hours
BACKUP_CRON_SCHEDULE="0 */6 * * 1-6"

# Full twice a week
BACKUP_FULL_CRON_SCHEDULE="0 2 * * 0,3"
```

---

## 23. Key File Locations Cheatsheet

### Inside `postgres-wal` Container
| Path | Contents |
|------|----------|
| `/etc/pgbackrest/pgbackrest.conf` | Generated pgBackRest config |
| `/var/lib/postgresql/data/` | PostgreSQL data directory (PGDATA) |
| `/var/lib/postgresql/data/pg_wal/` | WAL segments |
| `/var/lib/postgresql/data/postgresql.conf` | PostgreSQL config |
| `/var/lib/postgresql/data/pg_hba.conf` | Authentication config |
| `/var/lib/postgresql/pgbackrest-spool/` | Async archive spool |
| `/var/log/pgbackrest/` | pgBackRest operation logs |
| `/var/log/pgbackrest/appdb-backup.log` | Backup operation log |
| `/var/log/pgbackrest/appdb-archive-push.log` | Archive push log |
| `/var/log/pgbackrest-cron.log` | Cron backup output |
| `/var/spool/cron/crontabs/postgres` | Backup cron schedule |
| `/docker-entrypoint-initdb.d/` | initdb hooks (written at runtime) |
| `/scripts/generate-pgbackrest-conf.sh` | Config generator |
| `/scripts/docker-entrypoint-custom.sh` | Custom entrypoint |

### Inside `backup-service` Container
| Path | Contents |
|------|----------|
| `/etc/pgbackrest/pgbackrest.conf` | Generated pgBackRest config |
| `/var/log/pgbackrest-cron.log` | Monitoring cron output |
| `/var/spool/cron/crontabs/root` | Monitoring cron schedule |
| `/scripts/scheduler.sh` | Container main process |
| `/scripts/init-buckets.sh` | S3 bucket creator |

### Inside `s3-proxy` Container
| Path | Contents |
|------|----------|
| `/etc/nginx/certs/server.crt` | TLS certificate |
| `/etc/nginx/certs/server.key` | TLS private key |
| `/etc/nginx/conf.d/s3-proxy.conf` | nginx proxy config |
| `/var/log/nginx/access.log` | nginx access log |
| `/var/log/nginx/error.log` | nginx error log |

### In S3 (RustFS) Bucket `pgbackrest-repo`
| Path | Contents |
|------|----------|
| `/repo1/backup/appdb/backup.info` | Encrypted backup catalog |
| `/repo1/backup/appdb/<label>/` | Backup data files |
| `/repo1/archive/appdb/16-1/` | Archived WAL segments |
| `/repo1/archive/appdb/archive.info` | Encrypted WAL catalog |

### On Host Machine
| Path | Contents |
|------|----------|
| `.env` | Runtime configuration (never commit!) |
| `.env.example` | Configuration template |
| `docker-compose.yml` | Service definitions |
| `pgbackrest/generate-pgbackrest-conf.sh` | Config generator source |
| `postgres/docker-entrypoint-custom.sh` | Entrypoint source |
| `nginx/s3-proxy.conf` | nginx config source |
| `nginx/generate-certs.sh` | Cert generator source |
| `scripts/scenario-tests.sh` | Test suite |

---

*End of Technical Documentation*
