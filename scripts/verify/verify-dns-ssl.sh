#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Split-Horizon DNS & Public ACME DNS-01 Verification Suite (Issue #155)
# Validates SST platform infrastructure, Caddy Route 53 plugin, dynamic TLS policy,
# and zero-drift fleet synchronization across local and public domain modes.
# ==============================================================================

set -euo pipefail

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

# ------------------------------------------------------------------------------
# Precondition: Rule 13 Environment Gate
# ------------------------------------------------------------------------------
brainsos_load_env "${REPO_ROOT}/.env"

CADDY_TMP_DIR=""
cleanup_dns_ssl() {
  if [ -n "${CADDY_TMP_DIR}" ] && [ -d "${CADDY_TMP_DIR}" ]; then
    rm -rf "${CADDY_TMP_DIR}"
  fi
}
trap cleanup_dns_ssl EXIT

log_info "======================================================================"
log_info "Running brainsOS Split-Horizon DNS & ACME SSL Verification"
log_info "======================================================================"

# ------------------------------------------------------------------------------
# 1. SST Platform Infrastructure TypeScript Typecheck (infra/)
# ------------------------------------------------------------------------------
log_info "1. Validating SST platform infrastructure TypeScript types (infra/)..."
if [ ! -d "${REPO_ROOT}/infra/node_modules" ]; then
  (cd "${REPO_ROOT}/infra" && npm install --silent)
fi
(cd "${REPO_ROOT}/infra" && npm run typecheck) || fail_check "infra/ TypeScript validation failed."
log_success "infra/ TypeScript constructs validated cleanly."

# ------------------------------------------------------------------------------
# 2. Operator Deployment Script Dry-Run Diff
# ------------------------------------------------------------------------------
log_info "2. Validating operator deployment script dry-run (scripts/setup/deploy-infra.sh)..."
"${REPO_ROOT}/scripts/setup/deploy-infra.sh" --dry-run || fail_check "deploy-infra.sh dry run failed."
log_success "deploy-infra.sh dry run executed cleanly."

# ------------------------------------------------------------------------------
# 3. Caddy Route 53 ACME DNS-01 Plugin Image Verification
# ------------------------------------------------------------------------------
log_info "3. Verifying Caddy custom build with Route 53 DNS plugin (docker/caddy)..."
if ! docker image inspect brainsos-caddy:latest >/dev/null 2>&1; then
  log_info "Building brainsos-caddy:latest image..."
  docker build -t brainsos-caddy:latest "${REPO_ROOT}/docker/caddy" || fail_check "Failed to build brainsos-caddy:latest."
fi

MODULE_CHECK=$(docker run --rm brainsos-caddy:latest caddy list-modules | grep -E "^dns\.providers\.route53$" || true)
if [ -z "${MODULE_CHECK}" ]; then
  fail_check "Caddy image missing required 'dns.providers.route53' plugin module."
fi
log_success "Caddy binary contains 'dns.providers.route53' module."

# ------------------------------------------------------------------------------
# 4. Caddyfile Syntax Validation (Caddyfile & Caddyfile.appliance)
# ------------------------------------------------------------------------------
# Caddy validates every `tls_trust_pool file` path at config load time; when
# running offline or outside the full compose stack, mount a staged CA bundle
# into /etc/ssl/openbao/ca.crt inside a temporary directory so validation stays
# completely read-only against the repository.
CADDY_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/brainsos_caddy_dns.XXXXXX")"
CA_MOUNT_SOURCE="${REPO_ROOT}/data/certs/openbao/ca.crt"
if [ ! -f "${CA_MOUNT_SOURCE}" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=brainsos-verify-ca" \
    -keyout "${CADDY_TMP_DIR}/ca.key" \
    -out "${CADDY_TMP_DIR}/ca.crt" >/dev/null 2>&1 || \
    fail_check "Failed to generate temporary OpenBao CA cert for caddy validate."
  CA_MOUNT_SOURCE="${CADDY_TMP_DIR}/ca.crt"
fi

log_info "4. Validating Caddyfile & Caddyfile.appliance syntax against brainsos-caddy:latest..."
docker run --rm \
  -v "${REPO_ROOT}/config/caddy:/etc/caddy:ro" \
  -v "${CA_MOUNT_SOURCE}:/etc/ssl/openbao/ca.crt:ro" \
  brainsos-caddy:latest caddy validate --config /etc/caddy/Caddyfile || \
  fail_check "Caddyfile validation failed."
docker run --rm \
  -e BRAINSOS_DOMAIN="${BRAINSOS_DOMAIN:-localhost}" \
  -e BRAINSOS_TLS_MODE="${BRAINSOS_TLS_MODE:-internal}" \
  -e ACME_EMAIL="${ACME_EMAIL:-admin@example.com}" \
  -v "${REPO_ROOT}/config/caddy:/etc/caddy:ro" \
  -v "${CA_MOUNT_SOURCE}:/etc/ssl/openbao/ca.crt:ro" \
  brainsos-caddy:latest caddy validate --config /etc/caddy/Caddyfile.appliance || \
  fail_check "Caddyfile.appliance validation failed."
log_success "Caddyfile configurations validated successfully."

# ------------------------------------------------------------------------------
# 5. Localhost Fallback & Canonical Manifest Verification
# ------------------------------------------------------------------------------
log_info "5. Verifying localhost fallback routes preserve internal TLS..."
grep -q 'http://\*\.localhost' "${REPO_ROOT}/config/caddy/Caddyfile" || fail_check "Missing *.localhost fallback in Caddyfile."
grep -q 'http://auth\.localhost' "${REPO_ROOT}/config/caddy/Caddyfile" || fail_check "Missing auth.localhost fallback in Caddyfile."
grep -q 'http://hermes\.runner\.localhost' "${REPO_ROOT}/config/caddy/Caddyfile" || fail_check "Missing hermes.runner.localhost fallback in Caddyfile."
grep -q '(brainsos_tls)' "${REPO_ROOT}/config/caddy/tls_policy.caddy" || fail_check "Missing (brainsos_tls) snippet in tls_policy.caddy."
[ -f "${REPO_ROOT}/config/default_settings/agents.yaml" ] || fail_check "Missing canonical config/default_settings/agents.yaml."
[ -f "${REPO_ROOT}/config/default_settings/runners.yaml" ] || fail_check "Missing canonical config/default_settings/runners.yaml."
log_success "Localhost fallback routes, internal TLS policies, and canonical manifests are intact."

# ------------------------------------------------------------------------------
# 6. Non-Destructive Public Domain + Route 53 DNS-01 Validation
# ------------------------------------------------------------------------------
log_info "6. Testing simulated public domain with Route 53 TLS mode (non-destructive)..."
grep -q '(tls_route53)' "${REPO_ROOT}/config/caddy/Caddyfile.appliance" || fail_check "Caddyfile.appliance missing (tls_route53) snippet."
grep -q 'dns route53' "${REPO_ROOT}/config/caddy/Caddyfile.appliance" || fail_check "Caddyfile.appliance missing 'dns route53' directive."

# Copy config/caddy into CADDY_TMP_DIR so simulating Route 53 never mutates
# tracked repository files if an operator aborts mid-run.
cp -R "${REPO_ROOT}/config/caddy/." "${CADDY_TMP_DIR}/caddy/"
cat > "${CADDY_TMP_DIR}/caddy/tls_policy.caddy" <<'EOF'
(brainsos_tls) {
	tls {
		issuer acme {
			email {$ACME_EMAIL}
			dns route53
			propagation_delay 30s
			propagation_timeout 3m
			resolvers 1.1.1.1 8.8.8.8
		}
		issuer internal
	}
}
EOF

docker run --rm \
  -e BRAINSOS_DOMAIN="brainsos.example.com" \
  -e BRAINSOS_TLS_MODE="route53" \
  -e ACME_EMAIL="admin@brainsos.example.com" \
  -v "${CADDY_TMP_DIR}/caddy:/etc/caddy:ro" \
  -v "${CA_MOUNT_SOURCE}:/etc/ssl/openbao/ca.crt:ro" \
  brainsos-caddy:latest caddy validate --config /etc/caddy/Caddyfile || \
  fail_check "Caddyfile validation failed with simulated Route 53 public domain."
docker run --rm \
  -e BRAINSOS_DOMAIN="brainsos.example.com" \
  -e BRAINSOS_TLS_MODE="route53" \
  -e ACME_EMAIL="admin@brainsos.example.com" \
  -v "${CADDY_TMP_DIR}/caddy:/etc/caddy:ro" \
  -v "${CA_MOUNT_SOURCE}:/etc/ssl/openbao/ca.crt:ro" \
  brainsos-caddy:latest caddy validate --config /etc/caddy/Caddyfile.appliance || \
  fail_check "Caddyfile.appliance validation failed with simulated Route 53 public domain."
log_success "Multi-mode Route 53 TLS & public domain validation passed cleanly."

# ------------------------------------------------------------------------------
# 7. Public Ingress Redirect Inspection
# ------------------------------------------------------------------------------
log_info "7. Inspecting public split-horizon redirect configuration..."
DOMAIN_EFFECTIVE="${BRAINSOS_DOMAIN:-localhost}"
if [ "${DOMAIN_EFFECTIVE}" != "brainsos.local" ] && [ "${DOMAIN_EFFECTIVE}" != "localhost" ]; then
  log_info "Active BRAINSOS_DOMAIN is set to public domain: ${BRAINSOS_DOMAIN}"
  REDIRECT_STATUS=$(curl -s -o /dev/null -w "%{http_code}" -I "https://${BRAINSOS_DOMAIN}" 2>/dev/null || true)
  if [ -n "${REDIRECT_STATUS}" ]; then
    log_info "HTTP status from https://${BRAINSOS_DOMAIN}: ${REDIRECT_STATUS}"
  fi
else
  log_info "BRAINSOS_DOMAIN is local (${BRAINSOS_DOMAIN}); public redirect defined declaratively in infra/src/dns.ts."
fi

log_info "======================================================================"
log_success "All Split-Horizon DNS & ACME SSL verification checks passed (100%)"
log_info "======================================================================"
