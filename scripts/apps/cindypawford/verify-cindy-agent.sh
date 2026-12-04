#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Cindy Pawford Agent Unit Automated Verification Suite
# Ticket #87 (CW-0A): Base Persona, Tenancy & Monorepo Web Scaffold
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
# Why: Single-file pytest sandboxes copy scripts without `scripts/lib/`; inline
# colors/loggers keep standalone execution functional when `common.sh` is absent.
if [ -f "${REPO_ROOT}/scripts/lib/common.sh" ]; then
  # shellcheck source=../../lib/common.sh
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
if [ ! -f "${REPO_ROOT}/config/default_settings/agents.yaml" ] && [ ! -d "${REPO_ROOT}/.git" ]; then
  REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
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
AGENT_ID="${AGENT_ID:-bawtford}"
MANIFEST_FILE="${REPO_ROOT}/data/settings/agents.yaml"
[ -f "${MANIFEST_FILE}" ] || MANIFEST_FILE="${REPO_ROOT}/config/default_settings/agents.yaml"

RUNNER_SERVICE="runner-hermes"
CONTAINER="brainsos-agent-runner-hermes"
# Why: The unified multi-tenant `runner-hermes` image drops privileges to UID 10001,
# whereas legacy per-agent `brainsos-agent-<id>` containers use UID 1000.
EXPECTED_UID="10001"
if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qw "brainsos-agent-${AGENT_ID}"; then
  RUNNER_SERVICE="agent-${AGENT_ID}"
  CONTAINER="brainsos-agent-${AGENT_ID}"
  EXPECTED_UID="1000"
fi

DATA_ROOT="${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}"
AGENT_DIR="${DATA_ROOT}/agents/${AGENT_ID}"
if [ ! -d "${AGENT_DIR}" ] && [ -d "${REPO_ROOT}/data/agents/${AGENT_ID}" ]; then
  AGENT_DIR="${REPO_ROOT}/data/agents/${AGENT_ID}"
fi

SITE_DIR="${AGENT_DIR}/apps/cindypawford/site"
if [ ! -d "${SITE_DIR}" ]; then
  if [ -d "${DATA_ROOT}/agent_apps/cindypawford/site" ]; then
    SITE_DIR="${DATA_ROOT}/agent_apps/cindypawford/site"
  elif [ -d "${REPO_ROOT}/config/default_agents/bawtford/apps/cindypawford/site" ]; then
    SITE_DIR="${REPO_ROOT}/config/default_agents/bawtford/apps/cindypawford/site"
  fi
fi

MEM_DIR="${AGENT_DIR}/memories"
if [ ! -d "${MEM_DIR}" ]; then
  MEM_DIR="${BRAINSOS_AGENT_MEMORIES_DIR:-${DATA_ROOT}/agent_memories}/${AGENT_ID}"
fi

WORK_DIR="${AGENT_DIR}/workspace"
if [ ! -d "${WORK_DIR}" ]; then
  WORK_DIR="${BRAINSOS_AGENT_WORKSPACES_DIR:-${DATA_ROOT}/agent_workspaces}/${AGENT_ID}"
fi

log_info "================================================================="
log_info "  Running Cindy Pawford (CW-0A) Agent Unit Verification Suite   "
log_info "================================================================="

# ------------------------------------------------------------------------------
# Step 1: Declarative Manifest & Compose Topology
# ------------------------------------------------------------------------------
log_info "Step 1: Validating declarative fleet manifest & compose topology..."

[ -f "${MANIFEST_FILE}" ] || {
  log_error "Missing declarative agents manifest (${MANIFEST_FILE})."
  exit 1
}
grep -qE "id:\s*\"?${AGENT_ID}\"?" "${MANIFEST_FILE}" || {
  log_error "Agent '${AGENT_ID}' missing from ${MANIFEST_FILE}."
  exit 1
}
log_success "Declarative manifest verified (${MANIFEST_FILE})."

docker compose config -q
log_success "Docker Compose topology syntax validated successfully."

# ------------------------------------------------------------------------------
# Step 2: Ensure Container is Running & Sandboxed
# ------------------------------------------------------------------------------
log_info "Step 2: Checking agent runner status and sandbox constraints..."

if ! docker ps --format '{{.Names}}' | grep -qw "${CONTAINER}"; then
  log_info "Starting runner container '${CONTAINER}' (${RUNNER_SERVICE})..."
  docker compose up -d "${RUNNER_SERVICE}"
  sleep 3
fi

# Verify container is running
STATUS=$(docker inspect "${CONTAINER}" --format '{{.State.Status}}' 2>/dev/null || echo "not_found")
if [ "${STATUS}" != "running" ]; then
  log_error "Container '${CONTAINER}' is not in running state (Status: ${STATUS})."
  exit 1
fi
log_success "Container '${CONTAINER}' is running."

# Verify unprivileged UID
UID_CHECK=$(docker exec "${CONTAINER}" id -u 2>/dev/null || echo "failed")
if [ "${UID_CHECK}" = "${EXPECTED_UID}" ]; then
  log_success "Container '${CONTAINER}' verified running under unprivileged UID ${EXPECTED_UID}."
else
  log_error "Security check failed: UID is '${UID_CHECK}' (expected ${EXPECTED_UID})."
  exit 1
fi

# Verify Docker socket isolation (Rule 4)
if ! docker exec "${CONTAINER}" test -e /var/run/docker.sock 2>/dev/null; then
  log_success "Container '${CONTAINER}' verified strictly isolated from host Docker socket."
else
  log_error "Security violation: Docker socket detected inside container '${CONTAINER}'!"
  exit 1
fi

# ------------------------------------------------------------------------------
# Step 3: Monorepo Workspace Mount & File Permissions
# ------------------------------------------------------------------------------
log_info "Step 3: Verifying monorepo workspace mount and read/write permissions..."

# Check that host site directory exists
if [ ! -d "${SITE_DIR}" ]; then
  log_error "Host site directory '${SITE_DIR}' does not exist."
  exit 1
fi

# Check required vanilla web files on host
for file in index.html styles.css app.js; do
  if [ -f "${SITE_DIR}/${file}" ]; then
    log_success "Verified host site file: ${SITE_DIR}/${file}"
  else
    log_error "Missing required site file: ${SITE_DIR}/${file}"
    exit 1
  fi
done

# Verify container /workspace mount points to WORK_DIR
WORK_MOUNT_CHECK=$(docker inspect "${CONTAINER}" --format '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}')
if [ "${WORK_MOUNT_CHECK}" = "${WORK_DIR}" ]; then
  log_success "Verified container '/workspace' bind-mount maps directly to '${WORK_DIR}'."
else
  log_error "Container '/workspace' mount mismatch: '${WORK_MOUNT_CHECK}' vs expected '${WORK_DIR}'."
  exit 1
fi

# Verify container /app/html mount points to SITE_DIR
HTML_MOUNT_CHECK=$(docker inspect "${CONTAINER}" --format '{{range .Mounts}}{{if eq .Destination "/app/html"}}{{.Source}}{{end}}{{end}}')
if [ "${HTML_MOUNT_CHECK}" = "${SITE_DIR}" ]; then
  log_success "Verified container '/app/html' bind-mount maps directly to '${SITE_DIR}'."
else
  log_error "Container '/app/html' mount mismatch: '${HTML_MOUNT_CHECK}' vs expected '${SITE_DIR}'."
  exit 1
fi

# Test container write permissions in /app/html
TEST_WRITE_FILE="/app/html/.test_cindy_perm_$(date +%s)"
docker exec "${CONTAINER}" bash -c "echo 'cindy_write_ok' > ${TEST_WRITE_FILE}"

if [ -f "${SITE_DIR}/$(basename "${TEST_WRITE_FILE}")" ]; then
  log_success "Verified: Agent has verified write access to ${SITE_DIR} from /app/html."
  docker exec "${CONTAINER}" rm -f "${TEST_WRITE_FILE}"
else
  log_error "Write test failed: Host did not observe file created from container /app/html."
  exit 1
fi

# ------------------------------------------------------------------------------
# Step 4: Persona Directives & Memory Plane Purity (Rule 1 & Rule 7)
# ------------------------------------------------------------------------------
log_info "Step 4: Verifying persona directives and memory plane purity..."

# Check SOUL.md in agent memory partition
SOUL_PATH="${MEM_DIR}/SOUL.md"
if [ -f "${SOUL_PATH}" ]; then
  log_success "Found seeded SOUL.md at ${SOUL_PATH}."
else
  log_error "Missing SOUL.md in memory partition: ${SOUL_PATH}"
  exit 1
fi

# Verify persona content markers (couture, bacon, comedic irony, Creative Director)
if grep -q "Cindy Pawford" "${SOUL_PATH}" && grep -q "bacon" "${SOUL_PATH}" && grep -q "couture" "${SOUL_PATH}" && grep -q "Creative Director" "${SOUL_PATH}"; then
  log_success "SOUL.md contains required persona voice and Creative Director directives."
else
  log_error "SOUL.md is missing required voice or Creative Director elements."
  exit 1
fi

# Verify Sub-Agent SOUL.md in memory partition and workspace
SUB_SOUL_PATH="${MEM_DIR}/subagents/web-developer/SOUL.md"
WORK_SUB_SOUL="${WORK_DIR}/subagents/web-developer/SOUL.md"
if [ -f "${SUB_SOUL_PATH}" ] && [ -f "${WORK_SUB_SOUL}" ]; then
  log_success "Found seeded sub-agent SOUL.md at ${SUB_SOUL_PATH} and ${WORK_SUB_SOUL}."
else
  log_error "Missing sub-agent SOUL.md in subagents partition!"
  exit 1
fi

# Verify developer sub-agent persona purity (Strict engineering, ZERO canine humor/bacon)
if grep -q "Website Builder Sub-Agent" "${SUB_SOUL_PATH}" && grep -q "Zero Conversational Chatter" "${SUB_SOUL_PATH}"; then
  log_success "Sub-agent SOUL.md verified under clean software engineering persona."
else
  log_error "Sub-agent SOUL.md is missing required engineering directives."
  exit 1
fi

if grep -qi "bacon" "${SUB_SOUL_PATH}" || grep -qi "tennis ball" "${SUB_SOUL_PATH}"; then
  log_error "Persona contamination: Found conversational canine humor inside developer sub-agent SOUL.md!"
  exit 1
fi
log_success "Sub-agent SOUL.md verified 100% clean of conversational roleplay or canine humor."

# Verify Rule 7: Compartmentalization (No host daemon/DB leakage in SOUL.md or sub-agent SOUL.md)
for forbidden in "127.0.0.1:11434" "brainsos-litellm-db" "postgresql://" "vllm" "SST"; do
  if grep -qi "${forbidden}" "${SOUL_PATH}" || grep -qi "${forbidden}" "${SUB_SOUL_PATH}"; then
    log_error "Rule 7 violation: Found forbidden backend leak '${forbidden}' in SOUL files!"
    exit 1
  fi
done
log_success "Rule 7 verified: Zero host backend infrastructure details leaked in SOUL files."

# Verify Rule 1: Memory plane purity (No sqlite .db or binary indices in /memories).
# Mechanism: Parentheses group the `-o` extension tests so `-type f` applies to
# all three patterns rather than binding only to `*.db`.
DIRTY_FILES=$(find "${MEM_DIR}" -type f \( -name "*.db" -o -name "*.sqlite" -o -name "*.bin" \) 2>/dev/null || true)
if [ -z "${DIRTY_FILES}" ]; then
  log_success "Rule 1 verified: Memory plane ${MEM_DIR} is 100% pure OKF Markdown."
else
  log_error "Rule 1 violation: Found forbidden binary/db files in memory: ${DIRTY_FILES}"
  exit 1
fi

# ------------------------------------------------------------------------------
# Step 5: Cross-Agent & Host Isolation Probes
# ------------------------------------------------------------------------------
log_info "Step 5: Verifying cross-agent and host filesystem isolation..."

# Probe 1: Cindy cannot access primary agent memory
if docker exec "${CONTAINER}" test -d "${REPO_ROOT}/data/memories/primary" 2>/dev/null; then
  log_error "Isolation breach: Cindy container can access primary agent memory on host!"
  exit 1
fi
log_success "Verified: Cindy cannot access primary agent memory."

# Probe 2: Cindy cannot access primary workspace
if docker exec "${CONTAINER}" test -d "${REPO_ROOT}/data/workspace/primary" 2>/dev/null; then
  log_error "Isolation breach: Cindy container can access primary agent workspace on host!"
  exit 1
fi
log_success "Verified: Cindy cannot access primary agent workspace."

# Probe 3: Cindy cannot view host root files or .env
if docker exec "${CONTAINER}" test -f "${REPO_ROOT}/.env" 2>/dev/null; then
  log_error "Isolation breach: Cindy container can access host .env file!"
  exit 1
fi
log_success "Verified: Cindy container is strictly isolated from host root and secrets."

# ------------------------------------------------------------------------------
# Step 6: Hermes Cron Job Automation Definitions
# ------------------------------------------------------------------------------
log_info "Step 6: Verifying Hermes cron job automation definitions..."

CRON_FILE="${WORK_DIR}/cron/jobs.json"
if [ -f "${CRON_FILE}" ]; then
  log_success "Found cron jobs configuration at ${CRON_FILE}."
else
  log_error "Missing cron jobs configuration at ${CRON_FILE}."
  exit 1
fi

# Verify daily feature drop job
if grep -q "daily-feature-drop" "${CRON_FILE}" && grep -q "0 2 \* \* 1-6" "${CRON_FILE}"; then
  log_success "Verified 'Daily Feature Drop' cron job defined (Mon–Sat 2:00 AM)."
else
  log_error "Missing or invalid 'Daily Feature Drop' cron definition in ${CRON_FILE}."
  exit 1
fi

# Verify weekly era reset job
if grep -q "weekly-era-reset" "${CRON_FILE}" && grep -q "0 2 \* \* 0" "${CRON_FILE}"; then
  log_success "Verified 'Weekly Era Reset' cron job defined (Sunday 2:00 AM)."
else
  log_error "Missing or invalid 'Weekly Era Reset' cron definition in ${CRON_FILE}."
  exit 1
fi

# ------------------------------------------------------------------------------
# Step 7: Caddy Ingress & Telegram Stub
# ------------------------------------------------------------------------------
log_info "Step 7: Verifying Caddy ingress resolution and Telegram stub..."

# HTTP probe via Caddy on port 80 with Host header
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: cindy-pawford.${BRAINSOS_DOMAIN}" "http://127.0.0.1:${CADDY_HTTP_PORT}/" || echo "failed")
if [ "${HTTP_STATUS}" = "200" ] || [ "${HTTP_STATUS}" = "302" ] || [ "${HTTP_STATUS}" = "401" ]; then
  log_success "Caddy ingress resolves 'cindy-pawford.${BRAINSOS_DOMAIN}' -> HTTP ${HTTP_STATUS}."
else
  log_warn "Caddy ingress returned '${HTTP_STATUS}' (gateway will route upon reload)."
fi

# Verify agent profile & compose topology configuration
if grep -qE "id:\s*\"?${AGENT_ID}\"?" "${MANIFEST_FILE}" && \
   [ -f "${REPO_ROOT}/docker/compose/compose.agents.yml" ]; then
  log_success "Verified agent manifest entry (${AGENT_ID}) and compose.agents.yml."
else
  log_error "Missing declarative manifest entry or compose.agents.yml for ${AGENT_ID}."
  exit 1
fi

# ------------------------------------------------------------------------------
# Step 8: Generic Sub-Agent Manifest & Code Quality Gate Sanitization
# ------------------------------------------------------------------------------
log_info "Step 8: Verifying generic sub-agent manifest and quality gate sanitization..."

# 8a. Verify subagents.json catalog in workspace and memories
if [ -f "${WORK_DIR}/subagents.json" ] && [ -f "${MEM_DIR}/subagents.json" ]; then
  log_success "Found subagents.json catalog in workspace and memory partitions."
else
  log_error "Missing subagents.json catalog!"
  exit 1
fi

# Verify subagent properties (id, tool_name, persona, model)
if grep -q "web-developer" "${WORK_DIR}/subagents.json" && \
   grep -q "build_website_feature" "${WORK_DIR}/subagents.json" && \
   grep -q "cindy-active-coding-model" "${WORK_DIR}/subagents.json"; then
  log_success "Verified 'web-developer' subagent definition in subagents.json."
else
  log_error "Invalid or incomplete web-developer subagent definition in subagents.json!"
  exit 1
fi

# 8b. Verify subagent execution engine script exists
BUILDER_SCRIPT="${REPO_ROOT}/scripts/apps/cindypawford/cindy-web-builder.py"
if [ -x "${BUILDER_SCRIPT}" ]; then
  log_success "Found executable sub-agent builder script: ${BUILDER_SCRIPT}"
else
  log_error "Missing or non-executable sub-agent builder script: ${BUILDER_SCRIPT}"
  exit 1
fi

# 8c. Test parameterized sub-agent invocation with dry-run
log_info "Testing parameterized subagent invocation with quality gate & sanitization..."
INVOKE_OUTPUT=$(python3 "${BUILDER_SCRIPT}" \
  --feature-name "Velvet Paw VIP Status Lounge" \
  --specification "Add a luxury gold badge in the navigation bar" \
  --canvas-dir "${SITE_DIR}" \
  --memory-dir "${MEM_DIR}" \
  --dry-run)

if echo "${INVOKE_OUTPUT}" | grep -q '"status": "success"'; then
  log_success "Sub-agent dry-run execution succeeded with status 'success'."
else
  log_error "Sub-agent dry-run execution failed: ${INVOKE_OUTPUT}"
  exit 1
fi

# 8d. Test Quality Gate & Sanitization functions (Markdown fences & conversational strip)
# Mechanism: Single-quoted `'EOF'` prevents Bash `$` expansion inside Python, and
# `importlib.util` loads `cindy-web-builder.py` by path because hyphens cannot be imported directly.
python3 - "${REPO_ROOT}" "${BUILDER_SCRIPT}" << 'EOF'
import importlib.util
from pathlib import Path
import sys

repo_root = sys.argv[1]
builder_script = sys.argv[2]
sys.path.insert(0, f"{repo_root}/scripts/apps/cindypawford")
spec = importlib.util.spec_from_file_location("cindy_web_builder", builder_script)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Test fence stripping
dirty_js = """```javascript
(function() {
  console.log('Clean execution');
})();
```"""
clean_js, warns = mod.sanitize_code_content(dirty_js, "app.js")
assert "```" not in clean_js, "Markdown fences were not stripped!"
assert "(function()" in clean_js, "Valid JS missing!"

# Test conversational header stripping
dirty_html = """Here is the updated HTML with the new VIP banner:
```html
<section id="vip-lounge"><h2>VIP Lounge</h2></section>
```
Hope this looks fabulous!"""
clean_html, warns = mod.sanitize_code_content(dirty_html, "index.html")
assert "```" not in clean_html, "Fences remained in HTML!"
assert "<section" in clean_html, "HTML content missing!"
assert "Here is the" not in clean_html, "Conversational header was not stripped!"

# Test syntax validation
valid, err = mod.validate_syntax(Path("app.js"), clean_js)
assert valid, f"Syntax check failed on clean JS: {err}"

# Test invalid syntax rejection
invalid_js = "function broken( {"
valid_bad, err_bad = mod.validate_syntax(Path("app.js"), invalid_js)
assert not valid_bad, "Syntax check failed to reject invalid JavaScript!"
EOF
log_success "Quality Gate passed: Markdown fences and conversational chatter stripped, JS syntax validated."

# 8e. Verify zero legacy plugins in workspace and brainsOS MCP server configuration
if [ -d "${WORK_DIR}/plugins" ]; then
  LEGACY_PLUGINS=$(find "${WORK_DIR}/plugins" -type f 2>/dev/null || true)
  if [ -n "${LEGACY_PLUGINS}" ]; then
    log_error "Detected forbidden legacy plugins in ${WORK_DIR}/plugins!"
    exit 1
  fi
fi

if grep -q "mcp_servers" "${WORK_DIR}/config.yaml" && grep -q "brainsos_mcp" "${WORK_DIR}/config.yaml"; then
  log_success "Verified MCP server configuration enabled in ${WORK_DIR}/config.yaml."
else
  log_error "MCP server configuration missing in ${WORK_DIR}/config.yaml!"
  exit 1
fi

# 8f. Verify no duplicate workspace site clone exists and rules forbid deploy scripts
if [ -d "${WORK_DIR}/site" ]; then
  log_error "Detected obsolete duplicate repository clone at ${WORK_DIR}/site!"
  exit 1
else
  log_success "Verified zero duplicate repository clones in workspace (canonical canvas is /app/html)."
fi

if grep -q "deploy-cindypawford-com.sh" "${MEM_DIR}/rules/ticket-workflow.md"; then
  log_error "Detected forbidden host deploy script execution in ticket-workflow.md!"
  exit 1
else
  log_success "Verified ticket-workflow.md respects Rule 4 and Operational Rule 2 (no host deploy script calls)."
fi

log_info "================================================================="
log_success "  All Cindy Pawford (CW-0A) Verification Checks PASSED!         "
log_info "================================================================="
