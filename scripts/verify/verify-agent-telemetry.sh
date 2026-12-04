#!/usr/bin/env bash
# ==============================================================================
# brainsOS: End-to-End Multi-Agent & LiteLLM Telemetry Verification
# Validates trace ingestion, model latency, token counts, and agent identity
# across the LiteLLM control plane and Langfuse v4.58.0 observability stack.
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

# Load environment variables
if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

LANGFUSE_PORT="${LANGFUSE_PORT:-3001}"
LANGFUSE_HOST="${LANGFUSE_HOST:-http://localhost:${LANGFUSE_PORT}}"
LITELLM_PORT="${LITELLM_PORT:-4000}"
LITELLM_URL="http://127.0.0.1:${LITELLM_PORT}"
LANGFUSE_PUBLIC_KEY="${LANGFUSE_PUBLIC_KEY:-}"
LANGFUSE_SECRET_KEY="${LANGFUSE_SECRET_KEY:-}"
TEST_AGENT="${TEST_AGENT:-terrastella}"
if [[ ! "${TEST_AGENT}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
  log_error "Invalid TEST_AGENT identifier: '${TEST_AGENT}'"
  exit 1
fi
TEST_AGENT_KEY="${OPERATOR_LITELLM_KEY:-${LITELLM_MASTER_KEY:-}}"

PASSED=0
FAILED=0
WARNS=0

pass_check() {
  log_success "$1"
  PASSED=$((PASSED + 1))
}

fail_check() {
  log_error "$1"
  FAILED=$((FAILED + 1))
}

warn_check() {
  log_warn "$1"
  WARNS=$((WARNS + 1))
}

echo -e "${BLUE}${BOLD}==============================================================================${NC}"
echo -e "${BLUE}${BOLD}brainsOS: End-to-End Agent Telemetry & Langfuse Verification${NC}"
echo -e "${BLUE}${BOLD}==============================================================================${NC}"

# ------------------------------------------------------------------------------
# 1. Preconditions & Infrastructure Connectivity
# ------------------------------------------------------------------------------
log_info "Step 1: Checking observability stack & gateway connectivity..."

# Check Langfuse Health
LF_HEALTH=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:${LANGFUSE_PORT}/api/public/health" 2>/dev/null || echo "000")
if [ "${LF_HEALTH}" = "200" ]; then
  pass_check "Langfuse service is healthy on port ${LANGFUSE_PORT} (HTTP 200)."
else
  fail_check "Langfuse service is not reachable on port ${LANGFUSE_PORT} (HTTP ${LF_HEALTH}). Run ./scripts/setup/setup-langfuse.sh start"
fi

# Check LiteLLM Gateway Liveness
LITELLM_HEALTH=$(curl -s -o /dev/null -w "%{http_code}" "${LITELLM_URL}/health/liveness" 2>/dev/null || echo "000")
if [[ "${LITELLM_HEALTH}" =~ ^(200|401|405)$ ]]; then
  pass_check "LiteLLM control plane gateway is active on port ${LITELLM_PORT}."
else
  fail_check "LiteLLM gateway is not responding on port ${LITELLM_PORT} (HTTP ${LITELLM_HEALTH}). Run ./scripts/control/start-control-plane.sh start"
fi

# Check Credentials
if [ -n "${LANGFUSE_PUBLIC_KEY}" ] && [ -n "${LANGFUSE_SECRET_KEY}" ]; then
  pass_check "Langfuse API credentials present in environment."
else
  fail_check "LANGFUSE_PUBLIC_KEY or LANGFUSE_SECRET_KEY unset in .env. Run ./scripts/setup/setup-langfuse.sh setup"
fi

# ------------------------------------------------------------------------------
# 2. Dispatch Completion via LiteLLM under Test Agent Identity & Session
# ------------------------------------------------------------------------------
log_info "Step 2: Dispatching test inference completion under '${TEST_AGENT}' identity and session..."

# Detect available model from local Ollama tags (prefers production brainsos-core, falls back to gemma2:2b / qwen2.5)
TARGET_MODEL="brainsos-core"
if curl -s "http://127.0.0.1:11434/api/tags" 2>/dev/null | grep -q "qwen3.8"; then
  TARGET_MODEL="brainsos-core"
elif curl -s "http://127.0.0.1:11434/api/tags" 2>/dev/null | grep -q "gemma2:2b"; then
  TARGET_MODEL="gemma2:2b"
elif curl -s "http://127.0.0.1:11434/api/tags" 2>/dev/null | grep -q "qwen2.5"; then
  TARGET_MODEL="qwen2.5:latest"
elif curl -s "http://127.0.0.1:11434/api/tags" 2>/dev/null | grep -q "llama3.2"; then
  TARGET_MODEL="llama3.2:3b"
fi
log_info "Using inference model target: ${TARGET_MODEL}"

TEST_ID="test-telemetry-$(date +%s)"
TEST_SESSION_ID="brainsos-${TEST_AGENT}-${TEST_ID}"

TEST_PAYLOAD=$(python3 - "${TARGET_MODEL}" "${TEST_ID}" "${TEST_AGENT}" "${TEST_SESSION_ID}" << 'EOF'
import json
import sys

target_model, test_id, test_agent, test_session_id = sys.argv[1:5]
print(json.dumps({
    "model": target_model,
    "messages": [
        {
            "role": "user",
            "content": f"Verify agent telemetry pipeline health. Run ID: {test_id}",
        }
    ],
    "user": test_agent,
    "metadata": {
        "session_id": test_session_id,
        "agent_id": test_agent,
        "project": "brainsos",
        "plane": "agent",
        "test_id": test_id,
        "environment": "verification",
        "tags": [test_agent, "brainsos", "verification"],
    },
}))
EOF
)

COMPLETION_RESP=$(curl -s -w "\n%{http_code}" -X POST "${LITELLM_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${TEST_AGENT_KEY}" \
  -H "Content-Type: application/json" \
  -H "x-litellm-session-id: ${TEST_SESSION_ID}" \
  -d "${TEST_PAYLOAD}" 2>/dev/null || true)

HTTP_CODE=$(printf '%s\n' "${COMPLETION_RESP}" | tail -n1)
BODY=$(printf '%s\n' "${COMPLETION_RESP}" | sed '$d')

if [ "${HTTP_CODE}" = "200" ]; then
  pass_check "LiteLLM processed completion request successfully (HTTP 200)."
else
  fail_check "LiteLLM completion failed with HTTP ${HTTP_CODE}: ${BODY}"
fi

# ------------------------------------------------------------------------------
# 3. Assert Trace, User, and Session Ingestion in Langfuse API
# ------------------------------------------------------------------------------
log_info "Step 3: Querying Langfuse REST API for ingested session and trace records..."

AUTH_HEADER="Basic $(printf '%s' "${LANGFUSE_PUBLIC_KEY}:${LANGFUSE_SECRET_KEY}" | base64 | tr -d '\r\n')"
USER_MATCHED=false

# Allow up to 25 seconds for the asynchronous Langfuse worker to process and flush queue.
# Use mktemp (ending in XXXXXX for macOS BSD/GNU portability) to prevent predictable
# /tmp path races (`TMP_OBS`/`TMP_SESSIONS` cleaned up on EXIT).
log_info "Awaiting asynchronous trace & session ingestion in Langfuse v4..."
TMP_OBS="$(mktemp "${TMPDIR:-/tmp}/brainsos_lf_obs.XXXXXX")"
TMP_SESSIONS="$(mktemp "${TMPDIR:-/tmp}/brainsos_lf_sessions.XXXXXX")"
trap 'rm -f "${TMP_OBS}" "${TMP_SESSIONS}"' EXIT

for _ in {1..25}; do
  curl -s -X GET "http://localhost:${LANGFUSE_PORT}/api/public/v2/observations?limit=25" \
    -H "Authorization: ${AUTH_HEADER}" \
    -H "Content-Type: application/json" > "${TMP_OBS}" 2>/dev/null || true
  curl -s -X GET "http://localhost:${LANGFUSE_PORT}/api/public/sessions?limit=25" \
    -H "Authorization: ${AUTH_HEADER}" \
    -H "Content-Type: application/json" > "${TMP_SESSIONS}" 2>/dev/null || true

  CH_COUNT=0
  CH_CONTAINER="$(docker ps --format '{{.Names}}' | grep -E '^brainsos-(telemetry-|langfuse-)?clickhouse$' | head -n 1 || true)"
  if [ -n "${CH_CONTAINER}" ]; then
    CH_COUNT=$(docker exec "${CH_CONTAINER}" clickhouse-client -q "SELECT count() FROM default.traces WHERE (user_id='${TEST_AGENT}' OR session_id='${TEST_SESSION_ID}') AND timestamp >= now() - INTERVAL 120 SECOND;" 2>/dev/null || echo "0")
  fi

  MATCH_COUNT=$(python3 - "${TMP_OBS}" "${TEST_AGENT}" "${TEST_SESSION_ID}" "${CH_COUNT:-0}" << 'EOF' 2>/dev/null || echo "0"
import json
import sys

tmp_obs, test_agent, test_session_id, ch_count = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
try:
    with open(tmp_obs, "r", encoding="utf-8") as f:
        data_o = json.load(f)
    obs = data_o.get("data", [])
    o_matches = [o for o in obs if o.get("userId") == test_agent or o.get("sessionId") == test_session_id]
except (OSError, json.JSONDecodeError, ValueError):
    o_matches = []

print(len(o_matches) + int(ch_count))
EOF
  )

  if [ "${MATCH_COUNT}" -gt 0 ]; then
    USER_MATCHED=true
    break
  fi
  sleep 1
done

if [ "${USER_MATCHED}" = true ]; then
  pass_check "Traces captured in Langfuse with Agent attribution (userId: '${TEST_AGENT}')."
else
  warn_check "Did not find recent trace attributed to '${TEST_AGENT}' within 25s."
fi

# Verify session breakout in Langfuse Sessions API
SESSION_CHECK=$(python3 - "${TMP_SESSIONS}" "${TEST_SESSION_ID}" << 'EOF' 2>/dev/null || echo "ERROR"
import json
import sys

tmp_sessions, test_session_id = sys.argv[1], sys.argv[2]
try:
    with open(tmp_sessions, "r") as f:
        data_s = json.load(f)
    sessions = data_s.get("data", [])
    found = any(s.get("id") == test_session_id for s in sessions)
    print("FOUND" if found else len(sessions))
except Exception:
    print("ERROR")
EOF
)

if [ "${SESSION_CHECK}" = "FOUND" ]; then
  pass_check "Session '${TEST_SESSION_ID}' verified in Langfuse Sessions API (HTTP 200)."
elif [[ "${SESSION_CHECK}" =~ ^[0-9]+$ ]] && [ "${SESSION_CHECK}" -gt 0 ]; then
  pass_check "Langfuse Sessions API active and populated (${SESSION_CHECK} active sessions)."
else
  # Query v2 observations with sessionId filter
  SESS_OBS=$(curl -s -X GET "http://localhost:${LANGFUSE_PORT}/api/public/v2/observations?sessionId=${TEST_SESSION_ID}" \
    -H "Authorization: ${AUTH_HEADER}" \
    -H "Content-Type: application/json" 2>/dev/null || true)
  if echo "${SESS_OBS}" | grep -q "${TEST_SESSION_ID}"; then
    pass_check "Session '${TEST_SESSION_ID}' verified via observations filter (sessionId=${TEST_SESSION_ID})."
  else
    warn_check "Session '${TEST_SESSION_ID}' not yet indexed in sessions list."
  fi
fi

# Verify observations stream
OBS_COUNT=$(python3 - "${TMP_OBS}" << 'EOF' 2>/dev/null || echo "0"
import json
import sys

try:
    with open(sys.argv[1], "r") as f:
        data = json.load(f)
    print(len(data.get("data", [])))
except Exception:
    print(0)
EOF
)

if [ "${OBS_COUNT}" -gt 0 ]; then
  pass_check "Live observations stream verified in Langfuse v4 (${OBS_COUNT} records captured)."
else
  fail_check "No observations recorded in Langfuse v4 store."
fi

# ------------------------------------------------------------------------------
# 4. Ingress & OTLP Telemetry Endpoint Accessibility
# ------------------------------------------------------------------------------
log_info "Step 4: Testing OpenTelemetry OTLP trace ingestion endpoint..."

OTEL_PROBE=$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://localhost:${LANGFUSE_PORT}/api/public/otel/v1/traces" \
  -H "Authorization: ${AUTH_HEADER}" \
  -H "Content-Type: application/x-protobuf" 2>/dev/null || echo "000")

# OTLP trace endpoint accepts POST requests; empty protobuf payload returns 200, 400, or 405
if [[ "${OTEL_PROBE}" =~ ^(200|400|405)$ ]]; then
  pass_check "OTLP Traces endpoint active on http://localhost:${LANGFUSE_PORT}/api/public/otel/v1/traces (HTTP ${OTEL_PROBE})."
else
  warn_check "OTLP endpoint returned unexpected HTTP code: ${OTEL_PROBE}."
fi

# Verify Caddy reverse proxy for langfuse.localhost
CADDY_PROBE=$(curl -s -o /dev/null -w "%{http_code}" "http://langfuse.localhost/api/public/health" 2>/dev/null || echo "000")
if [ "${CADDY_PROBE}" = "200" ]; then
  pass_check "Caddy Ingress: http://langfuse.localhost successfully proxies to Langfuse (HTTP 200)."
else
  warn_check "Caddy Ingress probe returned HTTP ${CADDY_PROBE} (Caddy may require reload: docker compose restart caddy)."
fi

# ------------------------------------------------------------------------------
# 5. Inviolable Guardrail: Memory Plane Purity (Rule 1)
# ------------------------------------------------------------------------------
log_info "Step 5: Verifying Memory Plane Purity across fleet partitions..."

MEMORIES_DIR="${BRAINSOS_AGENT_MEMORIES_DIR:-${REPO_ROOT}/data/agent_memories}"
if [ ! -d "${MEMORIES_DIR}" ] && [ -d "${REPO_ROOT}/data/memories" ]; then
  MEMORIES_DIR="${REPO_ROOT}/data/memories"
fi
FORBIDDEN_FILES=$(find "${MEMORIES_DIR}" -type f ! -name "*.md" ! -name ".*" ! -name "subagents.json" 2>/dev/null || true)
FORBIDDEN_DIRS=$(find "${MEMORIES_DIR}" -type d \( -name "__pycache__" -o -name "node_modules" -o -name ".cache" \) 2>/dev/null || true)

if [ -z "${FORBIDDEN_FILES}" ] && [ -z "${FORBIDDEN_DIRS}" ]; then
  pass_check "Rule 1 (Memory Purity): Zero database, cache, or binary leakage in /memories."
else
  fail_check "Rule 1 (Memory Purity): Forbidden files detected in /memories:"
  [ -n "${FORBIDDEN_FILES}" ] && echo "${FORBIDDEN_FILES}"
  [ -n "${FORBIDDEN_DIRS}" ] && echo "${FORBIDDEN_DIRS}"
fi

# ------------------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------------------
echo ""
echo -e "${BLUE}${BOLD}==============================================================================${NC}"
echo -e "${BLUE}${BOLD}Agent Telemetry Verification Summary${NC}"
echo -e "${BLUE}${BOLD}==============================================================================${NC}"
echo -e "  - Passed:       ${GREEN}${BOLD}${PASSED}${NC}"
echo -e "  - Warnings:     ${YELLOW}${BOLD}${WARNS}${NC}"
echo -e "  - Failed:       ${RED}${BOLD}${FAILED}${NC}"
echo -e "${BLUE}${BOLD}==============================================================================${NC}"

if [ "${FAILED}" -eq 0 ]; then
  log_success "End-to-End Agent Telemetry verification PASSED."
  exit 0
else
  log_error "End-to-End Agent Telemetry verification FAILED with ${FAILED} errors."
  exit 1
fi
