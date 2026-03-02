#!/bin/sh
# =============================================================================
# generate-certs.sh — Generate self-signed TLS certificate for S3 proxy
# =============================================================================
set -e

CERT_DIR="/etc/nginx/certs"
mkdir -p "${CERT_DIR}"

if [ ! -f "${CERT_DIR}/server.key" ] || [ ! -f "${CERT_DIR}/server.crt" ]; then
    echo "[tls-proxy] Generating self-signed TLS certificate …"
    openssl req -x509 -nodes -days 3650 \
        -newkey rsa:2048 \
        -keyout "${CERT_DIR}/server.key" \
        -out "${CERT_DIR}/server.crt" \
        -subj "/CN=s3-proxy/O=pgbackrest/C=ID" \
        -addext "subjectAltName=DNS:s3-proxy,DNS:localhost,IP:127.0.0.1"
    echo "[tls-proxy] Certificate generated ✓"
else
    echo "[tls-proxy] Certificate already exists."
fi
