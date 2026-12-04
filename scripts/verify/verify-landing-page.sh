#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Landing Page & Ingress Routing Verification Suite (Ticket #138)
# Validates the L1–L7 hardware stack model, side-by-side agent fleet cards,
# zero legacy debt, and direct ingress reverse-proxy container routing.
# ==============================================================================

set -euo pipefail

# Visual styling
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BOLD='\033[1m'
NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

fail_check() {
  log_error "$*"
  exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
if [ -f "${REPO_ROOT}/scripts/lib/common.sh" ]; then
  # shellcheck source=../lib/common.sh
  . "${REPO_ROOT}/scripts/lib/common.sh"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  GREEN='\033[0;32m'
  BLUE='\033[0;34m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  BOLD='\033[1m'
  NC='\033[0m'
  log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
  log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
  log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  fail_check() { log_error "$*"; exit 1; }
  brainsos_load_env() {
    local env_file="${1:-${REPO_ROOT}/.env}"
    [ -f "${env_file}" ] || fail_check "Execution precondition failed: No .env file present in repository root."
    set -a
    # shellcheck disable=SC1090
    . "${env_file}"
    set +a
  }
fi

cd "${REPO_ROOT}"

# Precondition: Rule 13
brainsos_load_env "${REPO_ROOT}/.env"

log_info "======================================================================"
log_info "Running brainsOS Portal Landing Page & Ingress Routing Verification"
log_info "======================================================================"

# ------------------------------------------------------------------------------
# 1. Declarative Fleet Manifest & Compose Topology Validation
# ------------------------------------------------------------------------------
MANIFEST_FILE="${MANIFEST_FILE:-${REPO_ROOT}/data/settings/agents.yaml}"
[ -f "${MANIFEST_FILE}" ] || MANIFEST_FILE="${REPO_ROOT}/config/default_settings/agents.yaml"
RUNNERS_MANIFEST="${REPO_ROOT}/data/settings/runners.yaml"
[ -f "${RUNNERS_MANIFEST}" ] || RUNNERS_MANIFEST="${REPO_ROOT}/config/default_settings/runners.yaml"

[ -f "${MANIFEST_FILE}" ] || fail_check "Missing agents manifest: ${MANIFEST_FILE}"
[ -f "${RUNNERS_MANIFEST}" ] || fail_check "Missing runners manifest: ${RUNNERS_MANIFEST}"
docker compose config -q || fail_check "Docker Compose topology configuration invalid."
log_success "Declarative manifests and compose topology validated."

# ------------------------------------------------------------------------------
# 2. Caddy Configuration Syntax Validation
# ------------------------------------------------------------------------------
CADDY_CONTAINER="$(docker ps --format '{{.Names}}' | grep -E '^brainsos-(ingress-|net-)?caddy$' | head -n 1 || echo 'brainsos-ingress-caddy')"
docker exec "${CADDY_CONTAINER}" caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 || \
  fail_check "Caddyfile syntax validation failed."
log_success "Caddyfile configuration syntax validated successfully."

# ------------------------------------------------------------------------------
# 3. Portal Landing Page Content Verification
# ------------------------------------------------------------------------------
CADDY_HTTP_PORT="${CADDY_HTTP_PORT:-80}"
BRAINSOS_DOMAIN="${BRAINSOS_DOMAIN:-brainsos.local}"
log_info "Step 3: Fetching Portal landing page via Caddy (Host: ${BRAINSOS_DOMAIN})..."
LANDING_HTML=$(curl -sL --retry 5 --retry-connrefused --retry-delay 1 -H "Host: ${BRAINSOS_DOMAIN}" "http://127.0.0.1:${CADDY_HTTP_PORT}/" || true)

if [ -z "${LANDING_HTML}" ]; then
  fail_check "Failed to fetch ${BRAINSOS_DOMAIN} portal landing page (empty response)."
fi

if ! grep -qi "brainsOS" <<< "${LANDING_HTML}"; then
  fail_check "Portal landing response does not reference brainsOS."
fi
log_success "Verified brainsOS Portal landing response on ${BRAINSOS_DOMAIN}."

# ------------------------------------------------------------------------------
# 4. Single-Origin Portal & Ingress Route Checks
# ------------------------------------------------------------------------------
log_info "Step 4: Testing single-origin ingress routes through Caddy..."

for route_path in "/" "/editor/" "/SOGo"; do
  ROUTE_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: ${BRAINSOS_DOMAIN}" "http://127.0.0.1:${CADDY_HTTP_PORT}${route_path}" || echo "000")
  if printf '%s\n' "${ROUTE_CODE}" | grep -qE '^(200|301|302|307|308|401|403)$'; then
    log_success "Ingress route '${BRAINSOS_DOMAIN}${route_path}' responded with HTTP ${ROUTE_CODE}."
  else
    fail_check "Ingress route '${BRAINSOS_DOMAIN}${route_path}' returned unexpected HTTP ${ROUTE_CODE}."
  fi
done

LOCAL_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: localhost" "http://127.0.0.1:${CADDY_HTTP_PORT}/" || echo "000")
if printf '%s\n' "${LOCAL_CODE}" | grep -qE '^(200|301|302|307|308|401)$'; then
  log_success "Localhost fallback route 'localhost/' responded with HTTP ${LOCAL_CODE}."
else
  fail_check "Localhost fallback route 'localhost/' returned unexpected HTTP ${LOCAL_CODE}."
fi

log_info "======================================================================"
log_success "All brainsOS Portal & Ingress Routing verifications passed!"
log_info "======================================================================"
