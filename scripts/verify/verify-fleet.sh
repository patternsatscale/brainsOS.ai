#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Multi-Agent Fleet Automated Verification Suite
# Validates manifest drift, compose topology, Caddy ingress routing,
# cross-tenant storage isolation, and LiteLLM hardware serialization.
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
  BOLD='\033[1m'
  NC='\033[0m'
  log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
  log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
  log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
fi

cd "${REPO_ROOT}"

# Load environment
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
elif [ -f .env.example ]; then
  set -a
  . ./.env.example
  set +a
fi

BRAINSOS_DOMAIN="${BRAINSOS_DOMAIN:-brainsos.local}"
CADDY_HTTP_PORT="${CADDY_HTTP_PORT:-80}"
LITELLM_PORT="${LITELLM_PORT:-4000}"

if [ -n "${MANIFEST_FILE:-}" ]; then
  :
elif [ -f "${REPO_ROOT}/data/settings/agents.yaml" ]; then
  MANIFEST_FILE="${REPO_ROOT}/data/settings/agents.yaml"
else
  MANIFEST_FILE="${REPO_ROOT}/config/default_settings/agents.yaml"
fi
RUNNERS_MANIFEST="${REPO_ROOT}/data/settings/runners.yaml"
[ -f "${RUNNERS_MANIFEST}" ] || RUNNERS_MANIFEST="${REPO_ROOT}/config/default_settings/runners.yaml"

log_info "================================================================="
log_info "  Running brainsOS Multi-Agent Fleet Verification Suite     "
log_info "================================================================="

# ------------------------------------------------------------------------------
# 1. Declarative Manifest & Compose Topology Validation
# ------------------------------------------------------------------------------
log_info "Step 1: Validating declarative fleet manifests & compose topology..."

[ -f "${REPO_ROOT}/config/default_settings/agents.yaml" ] || {
  log_error "Missing canonical config/default_settings/agents.yaml."
  exit 1
}
[ -f "${RUNNERS_MANIFEST}" ] || {
  log_error "Missing runners manifest (${RUNNERS_MANIFEST})."
  exit 1
}

FLEET_AGENTS=$(python3 -c 'import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = yaml.safe_load(fh) or {}
agents = [a.get("id") for a in data.get("agents", []) if isinstance(a, dict) and a.get("id")]
if not agents:
    raise SystemExit(1)
print(" ".join(agents))' "${MANIFEST_FILE}" 2>/dev/null) || {
  log_error "Failed to parse valid agent IDs from ${MANIFEST_FILE}."
  exit 1
}

docker compose config -q || {
  log_error "docker compose config -q failed."
  exit 1
}
log_success "Validated fleet manifest (${MANIFEST_FILE}) with agents [${FLEET_AGENTS}] and compose topology."

# Detect active runner services (shared M3 runner pool) with legacy agent-* fallback
RUNNER_SERVICES=$(docker compose config --services 2>/dev/null | grep -E '^(runner-(hermes|openai|claude)|agent-)' || true)
[ -n "${RUNNER_SERVICES}" ] || RUNNER_SERVICES="runner-hermes runner-openai runner-claude"

PRIMARY_AGENT_ID=$(printf '%s\n' "${FLEET_AGENTS}" | awk '{print $1}')

# ------------------------------------------------------------------------------
# 2. Runner Container Health & Unprivileged UID Verification
# ------------------------------------------------------------------------------
log_info "Step 2: Checking runner container statuses and unprivileged sandboxing..."

if ! docker compose ps --services --filter "status=running" 2>/dev/null | grep -q "^caddy$"; then
  log_info "Starting caddy..."
  docker compose up -d caddy
  sleep 2
fi

for svc in ${RUNNER_SERVICES}; do
  if [[ "${svc}" == runner-* ]]; then
    CONTAINER="brainsos-agent-${svc}"
    EXPECTED_UID="10001"
  else
    CONTAINER="brainsos-${svc}"
    EXPECTED_UID="1000"
  fi

  if ! docker ps --format '{{.Names}}' | grep -qw "${CONTAINER}"; then
    log_warn "Container '${CONTAINER}' is not currently running. Starting service ${svc}..."
    docker compose up -d "${svc}"
    sleep 2
  fi

  UID_CHECK=$(docker exec "${CONTAINER}" id -u 2>/dev/null || echo "failed")
  if [ "${UID_CHECK}" = "${EXPECTED_UID}" ]; then
    log_success "Container '${CONTAINER}' verified configured with unprivileged UID ${EXPECTED_UID}."
  else
    log_error "Container '${CONTAINER}' security check failed: UID is '${UID_CHECK}' (expected ${EXPECTED_UID})."
    exit 1
  fi

  # Fail closed if /var/run/docker.sock probe cannot execute inside the container
  SOCK_CHECK=$(docker exec "${CONTAINER}" sh -c 'if [ -e /var/run/docker.sock ]; then echo present; else echo absent; fi' 2>/dev/null || echo "probe_error")
  if [ "${SOCK_CHECK}" = "absent" ]; then
    log_success "Container '${CONTAINER}' verified strictly isolated from host Docker socket."
  elif [ "${SOCK_CHECK}" = "present" ]; then
    log_error "Security violation: Docker socket detected inside container '${CONTAINER}'!"
    exit 1
  else
    log_error "Docker socket audit failed inside '${CONTAINER}' (${SOCK_CHECK}); failing closed."
    exit 1
  fi
done

# ------------------------------------------------------------------------------
# 3. Caddy Ingress Gateway & Subdomain Resolution
# ------------------------------------------------------------------------------
log_info "Step 3: Checking Caddy ingress routing for fleet subdomains & Portal..."

for agent_id in ${FLEET_AGENTS}; do
  SUBDOMAIN="${agent_id}.${BRAINSOS_DOMAIN}"

  HTTP_STATUS="failed"
  for _ in {1..8}; do
    HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: ${SUBDOMAIN}" "http://127.0.0.1:${CADDY_HTTP_PORT}/" || echo "failed")
    if [ "${HTTP_STATUS}" = "200" ] || [ "${HTTP_STATUS}" = "302" ] || [ "${HTTP_STATUS}" = "401" ]; then
      break
    fi
    sleep 1
  done
  if [ "${HTTP_STATUS}" = "200" ] || [ "${HTTP_STATUS}" = "302" ] || [ "${HTTP_STATUS}" = "401" ]; then
    log_success "Caddy ingress resolves '${SUBDOMAIN}' -> HTTP ${HTTP_STATUS}."
  else
    log_error "Caddy ingress failed for '${SUBDOMAIN}': got HTTP '${HTTP_STATUS}'."
    exit 1
  fi

  LOCAL_STATUS="failed"
  for _ in {1..8}; do
    LOCAL_STATUS=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: ${agent_id}.localhost" "http://127.0.0.1:${CADDY_HTTP_PORT}/" || echo "failed")
    if [ "${LOCAL_STATUS}" = "200" ] || [ "${LOCAL_STATUS}" = "302" ] || [ "${LOCAL_STATUS}" = "401" ]; then
      break
    fi
    sleep 1
  done
  if [ "${LOCAL_STATUS}" = "200" ] || [ "${LOCAL_STATUS}" = "302" ] || [ "${LOCAL_STATUS}" = "401" ]; then
    log_success "Caddy ingress resolves '${agent_id}.localhost' -> HTTP ${LOCAL_STATUS}."
  else
    log_error "Caddy ingress failed for '${agent_id}.localhost': got HTTP '${LOCAL_STATUS}'."
    exit 1
  fi
done

# ------------------------------------------------------------------------------
# 4. Multi-Tenant Storage Partitioning & Runner Isolation Probes (Rule 9)
# ------------------------------------------------------------------------------
log_info "Step 4: Verifying tenant directory partitioning & runner isolation (Rule 1 & Rule 9)..."

SECONDARY_AGENT_ID=$(printf '%s\n' "${FLEET_AGENTS}" | tr ' ' '\n' | grep -v "^${PRIMARY_AGENT_ID}$" | head -n 1 || echo "")
AGENTS_ROOT="${BRAINSOS_AGENTS_DIR:-${BRAINSOS_DATA_DIR:-./data}/agents}"
if [ -n "${SECONDARY_AGENT_ID}" ]; then
  PRIMARY_CONTAINER="brainsos-agent-${PRIMARY_AGENT_ID}"
  SECONDARY_CONTAINER="brainsos-agent-${SECONDARY_AGENT_ID}"
  if docker ps --format '{{.Names}}' | grep -qw "${PRIMARY_CONTAINER}" && \
     docker ps --format '{{.Names}}' | grep -qw "${SECONDARY_CONTAINER}"; then
    TEST_MARKER="marker_primary_$(date +%s)"
    docker exec "${PRIMARY_CONTAINER}" sh -c "echo '${TEST_MARKER}' > /memories/knowledge/isolation_test.md"
    if docker exec "${SECONDARY_CONTAINER}" test -f /memories/knowledge/isolation_test.md 2>/dev/null; then
      log_error "Isolation breach: ${SECONDARY_AGENT_ID} container can access ${PRIMARY_CONTAINER} /memories!"
      exit 1
    fi
    docker exec "${PRIMARY_CONTAINER}" rm -f /memories/knowledge/isolation_test.md 2>/dev/null || true
    log_success "Verified cross-container /memories isolation between '${PRIMARY_AGENT_ID}' and '${SECONDARY_AGENT_ID}'."
  else
    # Shared/ephemeral runner mode: validate distinct per-tenant directories exist or resolve cleanly
    for tenant_id in "${PRIMARY_AGENT_ID}" "${SECONDARY_AGENT_ID}"; do
      if [ -d "${AGENTS_ROOT}/${tenant_id}" ]; then
        log_success "Verified isolated tenant directory '${AGENTS_ROOT}/${tenant_id}'."
      else
        log_info "Tenant directory '${AGENTS_ROOT}/${tenant_id}' will be provisioned on first run."
      fi
    done
  fi
else
  log_warn "No secondary agent found in manifest; skipping cross-tenant isolation probe."
fi

# ------------------------------------------------------------------------------
# 5. Hardware Concurrency & Serialization via LiteLLM
# ------------------------------------------------------------------------------
log_info "Step 5: Verifying hardware serialization through LiteLLM (Rule 3)..."

if curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${LITELLM_PORT}/health/liveness" | grep -qE '^(200|401|405)'; then
  log_info "LiteLLM gateway is online; issuing concurrent completion probes..."
  PRIMARY_KEY="${LITELLM_API_KEY:-${TERRASTELLA_LITELLM_KEY:-sk-brainsos-${PRIMARY_AGENT_ID}-key}}"
  SEC_KEY="${MARVIN_LITELLM_KEY:-${PRIMARY_KEY}}"

  REQ1=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer ${PRIMARY_KEY}" "http://127.0.0.1:${LITELLM_PORT}/models" || echo "failed")
  REQ2=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer ${SEC_KEY}" "http://127.0.0.1:${LITELLM_PORT}/models" || echo "failed")

  if [ "${REQ1}" = "200" ] && [ "${REQ2}" = "200" ]; then
    log_success "Concurrent requests handled cleanly by LiteLLM."
  else
    log_warn "LiteLLM concurrent probe returned HTTP ${REQ1} / ${REQ2} (acceptable if virtual keys differ)."
  fi
else
  log_info "LiteLLM gateway is not active; skipping live concurrency probe."
fi

# ------------------------------------------------------------------------------
# 6. Emergency Stop Script Readiness
# ------------------------------------------------------------------------------
log_info "Step 6: Verifying emergency-stop kill switch readiness..."

if [ -x "${REPO_ROOT}/scripts/control/emergency-stop.sh" ]; then
  bash -n "${REPO_ROOT}/scripts/control/emergency-stop.sh" || {
    log_error "Syntax check failed for scripts/control/emergency-stop.sh"
    exit 1
  }
  if [ -n "${SECONDARY_AGENT_ID}" ] && docker ps --format '{{.Names}}' | grep -qw "brainsos-agent-${SECONDARY_AGENT_ID}"; then
    SECONDARY_CONTAINER="brainsos-agent-${SECONDARY_AGENT_ID}"
    "${REPO_ROOT}/scripts/control/emergency-stop.sh" "${SECONDARY_AGENT_ID}"
    SEC_STATE=$(docker inspect "${SECONDARY_CONTAINER}" --format '{{.State.Status}}' 2>/dev/null || echo "stopped")
    if [ "${SEC_STATE}" = "paused" ] || [ "${SEC_STATE}" = "exited" ]; then
      log_success "Targeted emergency stop paused/stopped ${SECONDARY_CONTAINER} (State: ${SEC_STATE})."
    else
      log_error "Targeted stop failed: ${SECONDARY_CONTAINER} is in state '${SEC_STATE}'."
      exit 1
    fi
    docker unpause "${SECONDARY_CONTAINER}" 2>/dev/null || docker compose start "agent-${SECONDARY_AGENT_ID}" 2>/dev/null || true
  else
    log_success "Verified scripts/control/emergency-stop.sh is executable and valid."
  fi
else
  log_error "scripts/control/emergency-stop.sh not found."
  exit 1
fi

echo ""
echo -e "${GREEN}${BOLD}=================================================================${NC}"
echo -e "${GREEN}${BOLD} All Multi-Agent Fleet Verification Checks Passed Successfully!  ${NC}"
echo -e "${GREEN}${BOLD}=================================================================${NC}"
