#!/usr/bin/env bash
# ==============================================================================
# brainsOS: SOGo Groupware & Isolated Database Provisioning Script
# Provisions dedicated SOGo storage directories, isolated database, and groupware.
# Rule 8 compliant (Script-Driven Discipline) & Rule 6 compliant (DB Isolation)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}/scripts/lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
    # shellcheck source=../lib/common.sh
    source "${_COMMON_LIB}"
    REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
    REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
fi

# Run from REPO_ROOT so `docker compose` discovers the root compose files from any CWD.
cd "${REPO_ROOT}"

# Source host environment with set -a so child docker compose commands inherit variables.
if [[ -f "$REPO_ROOT/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "$REPO_ROOT/.env"
    set +a
fi

echo "[INFO] ======================================================================"
echo "[INFO] brainsOS: Provisioning SOGo Groupware & CalDAV Subsystem"
echo "[INFO] ======================================================================"

COMMS_DIR="${BRAINSOS_COMMS_DIR:-$REPO_ROOT/data/comms}"
SOGO_DIR="$COMMS_DIR/sogo"
SOGO_DB_DIR="$SOGO_DIR/db"
SOGO_SPOOL_DIR="$SOGO_DIR/spool"

echo "[INFO] Target SOGo storage root: $SOGO_DIR"
mkdir -p "$SOGO_DB_DIR" "$SOGO_SPOOL_DIR"

# Enforce 5000:5000 ownership and 0750/0640 permissions (preserving initialized Postgres PG_VERSION)
if [ -d "$SOGO_DIR" ]; then
    chown 5000:5000 "$SOGO_DIR" 2>/dev/null || true
    chmod 0750 "$SOGO_DIR" 2>/dev/null || true
    if [ ! -f "$SOGO_DB_DIR/PG_VERSION" ]; then
        chown -R 5000:5000 "$SOGO_DB_DIR" 2>/dev/null || true
        find "$SOGO_DB_DIR" -type d -exec chmod 0750 {} + 2>/dev/null || true
        find "$SOGO_DB_DIR" -type f -exec chmod 0640 {} + 2>/dev/null || true
    fi
    chown -R 5000:5000 "$SOGO_SPOOL_DIR" 2>/dev/null || true
    find "$SOGO_SPOOL_DIR" -type d -exec chmod 0750 {} + 2>/dev/null || true
    find "$SOGO_SPOOL_DIR" -type f -exec chmod 0640 {} + 2>/dev/null || true
fi

# 1. Build SOGo Image natively on ARM64 / Host
echo "[INFO] Building brainsos-sogo container image..."
docker build -t brainsos-sogo:latest "$REPO_ROOT/docker/sogo"

# 2. Launch isolated database and SOGo service
echo "[INFO] Launching isolated SOGo database and daemon..."
docker compose up -d sogo-db
echo "[INFO] Waiting for sogo-db to accept connections..."
sleep 3

docker compose up -d sogo

# 3. Wait for SOGo HTTP port (20000) readiness
echo "[INFO] Waiting for SOGo to report healthy on port 20000..."
MAX_RETRIES=30
RETRY_COUNT=0
READY=false

while [ $RETRY_COUNT -lt $MAX_RETRIES ]; do
    if curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:20000/SOGo | grep -qE "200|302|401"; then
        READY=true
        break
    fi
    sleep 1
    RETRY_COUNT=$((RETRY_COUNT + 1))
done

if [ "$READY" = "true" ]; then
    echo "[SUCCESS] SOGo daemon is online and responding on http://127.0.0.1:20000/SOGo"
else
    echo "[WARN] SOGo did not respond within $MAX_RETRIES seconds. Checking docker logs..."
    SOGO_C="$(docker ps --format '{{.Names}}' | grep -E '^brainsos-(app-|net-)?sogo$' | head -n 1 || echo 'brainsos-app-sogo')"
    docker logs --tail 30 "${SOGO_C}" || true
fi

# 4. Reload Caddy Ingress if running
CADDY_C="$(docker ps --format '{{.Names}}' | grep -E '^brainsos-(ingress-|net-)?caddy$' | head -n 1 || true)"
if [ -n "${CADDY_C}" ]; then
    echo "[INFO] Reloading Caddy Ingress configuration..."
    docker exec "${CADDY_C}" caddy reload --config /etc/caddy/Caddyfile 2>/dev/null || true
fi

echo "[SUCCESS] SOGo Groupware subsystem setup complete!"
echo "[INFO] Webmail & CalDAV endpoints:"
echo "       - Direct:  http://127.0.0.1:20000/SOGo"
echo "       - Ingress: http://mail.localhost/ or http://mail.brainsos.local/"
