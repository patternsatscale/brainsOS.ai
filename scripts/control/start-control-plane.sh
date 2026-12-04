#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Native Host Control Plane Service Manager
# Manages the host inference engine (Ollama) and AI proxy gateway (LiteLLM)
# ==============================================================================

# -e: abort on failure, -u: forbid unset variables, -o pipefail: catch pipeline errors.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}/scripts/lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  source "${_COMMON_LIB}"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  GREEN='\033[0;32m'
  BLUE='\033[0;34m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  NC='\033[0m'
  log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
  log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
  log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)}"
  if [ -z "${REPO_ROOT}" ]; then
    _check_dir="${SCRIPT_DIR}"
    while [ "${_check_dir}" != "/" ] && [ -n "${_check_dir}" ]; do
      if [ -f "${_check_dir}/config/default_settings/agents.yaml" ] || [ -f "${_check_dir}/config/agents.yaml" ] || [ -d "${_check_dir}/.git" ]; then
        REPO_ROOT="${_check_dir}"
        break
      fi
      _check_dir="$(dirname "${_check_dir}")"
    done
    [ -z "${REPO_ROOT}" ] && REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  fi
fi

cd "${REPO_ROOT}"

# Load environment variables (set -a exports keys to child daemons/containers).
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
  _env_updates=()
  if [ -z "${SYSTEM_API_TOKEN:-}" ]; then
    SYSTEM_API_TOKEN="$(openssl rand -hex 16 2>/dev/null || python3 -c 'import secrets; print(secrets.token_hex(16))')"
    export SYSTEM_API_TOKEN
    _env_updates+=("SYSTEM_API_TOKEN=${SYSTEM_API_TOKEN}")
  fi
  if ! grep -q "^BRAINSOS_UNIT_NAME=" .env; then
    _env_updates+=("BRAINSOS_UNIT_NAME=Enterprise Agent Box")
    export BRAINSOS_UNIT_NAME="Enterprise Agent Box"
  fi
  if [ "${#_env_updates[@]}" -gt 0 ]; then
    # Update .env atomically via env-upsert.sh so symlinks and 0600 permissions stay intact.
    if [ -x "${REPO_ROOT}/scripts/control/env-upsert.sh" ]; then
      "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${REPO_ROOT}/.env" "${_env_updates[@]}" >/dev/null
    else
      for _kv in "${_env_updates[@]}"; do
        echo "${_kv}" >> .env
      done
    fi
  fi
fi

PID_DIR="${BRAINSOS_CONTROL_PLANE_DIR:-${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}/control_plane}"
LOG_DIR="${PID_DIR}"
mkdir -p "${PID_DIR}"

OLLAMA_PID_FILE="${PID_DIR}/ollama.pid"
OLLAMA_BRIDGE_PID_FILE="${PID_DIR}/ollama_bridge.pid"
LITELLM_PID_FILE="${PID_DIR}/litellm.pid"
DGX_BRIDGE_PID_FILE="${PID_DIR}/dgx_bridge.pid"
QUEUE_WORKER_PID_FILE="${PID_DIR}/queue_worker.pid"
QUEUE_WORKER_LOCK_FILE="${PID_DIR}/queue_worker.lock"
SYSTEM_API_PID_FILE="${PID_DIR}/system_api.pid"
BRAINSOS_SYSTEM_API_PORT="${BRAINSOS_SYSTEM_API_PORT:-8010}"
VENV_PYTHON="${REPO_ROOT}/.venv/bin/python"
if [ ! -x "${VENV_PYTHON}" ]; then
  VENV_PYTHON="python3"
fi
LITELLM_PORT="${LITELLM_PORT:-4000}"
LITELLM_DB_PORT="${LITELLM_DB_PORT:-5432}"
DGX_BRIDGE_PORT="${DGX_BRIDGE_PORT:-11001}"
DGX_BRIDGE_BIND="${DGX_BRIDGE_BIND:-}"
BRAINSOS_INGRESS_PORT="${BRAINSOS_INGRESS_PORT:-8000}"
LITELLM_MASTER_KEY="${LITELLM_MASTER_KEY:-}"
HERMES_LITELLM_KEY="${HERMES_LITELLM_KEY:-}"
OPERATOR_LITELLM_KEY="${OPERATOR_LITELLM_KEY:-}"
TERRASTELLA_LITELLM_KEY="${TERRASTELLA_LITELLM_KEY:-}"
MARVIN_LITELLM_KEY="${MARVIN_LITELLM_KEY:-}"
BAWTFORD_LITELLM_KEY="${BAWTFORD_LITELLM_KEY:-}"
DATABASE_URL="${DATABASE_URL:-}"
INFERENCE_NUM_CTX="${INFERENCE_NUM_CTX:-4096}"

SETSID_CMD=""
if command -v setsid >/dev/null 2>&1; then
  SETSID_CMD="setsid"
fi

# Observability Plane (Langfuse & OpenTelemetry)
LANGFUSE_AUTO_START="${LANGFUSE_AUTO_START:-false}"
LANGFUSE_PORT="${LANGFUSE_PORT:-3001}"
LANGFUSE_HOST="${LANGFUSE_HOST:-http://langfuse.brainsos.local:${LANGFUSE_PORT}}"
LANGFUSE_PUBLIC_KEY="${LANGFUSE_PUBLIC_KEY:-}"
LANGFUSE_SECRET_KEY="${LANGFUSE_SECRET_KEY:-}"
LANGFUSE_OTEL_AUTH="${LANGFUSE_OTEL_AUTH:-}"

# Ensure .venv/bin is in PATH for dev tools
export PATH="${REPO_ROOT}/.venv/bin:${PATH}"
export DATABASE_URL="${DATABASE_URL}"
export INFERENCE_NUM_CTX="${INFERENCE_NUM_CTX}"
export BRAINSOS_CORE_MODEL="${BRAINSOS_CORE_MODEL:-ollama_chat/llama3.2:3b}"

# Host inference engine toggle. Appliances (#322) route to cloud models (e.g. Bedrock)
# and ship no host Ollama: OLLAMA_ENABLED=false skips start, model seeding and status.
OLLAMA_ENABLED="${OLLAMA_ENABLED:-true}"
ollama_enabled() {
  [[ ! "${OLLAMA_ENABLED}" =~ ^(false|0|no)$ ]]
}

# Helper to detect Docker bridge gateway IP
get_docker_gateway() {
  local gw
  gw=$(ip -4 addr show docker0 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 || true)
  echo "${gw:-172.17.0.1}"
}

# Helper to resolve a container's first Docker bridge IPv4 address (when host ports are unpublished on appliances)
get_container_ip() {
  local name="$1"
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "${name}" 2>/dev/null | awk '{print $1}' || true
}

# Helper to resolve reachable LiteLLM base URL (host loopback in dev; container bridge IP on locked-down appliances)
get_litellm_url() {
  if curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${LITELLM_PORT}/health/liveness" 2>/dev/null | grep -qE '^(200|401|405)'; then
    echo "http://127.0.0.1:${LITELLM_PORT}"
    return 0
  fi
  local ip
  ip=$(get_container_ip brainsos-control-litellm)
  if [ -n "${ip}" ]; then
    echo "http://${ip}:4000"
    return 0
  fi
  echo "http://127.0.0.1:${LITELLM_PORT}"
}

# Helper to check if LiteLLM database container is running and healthy (Rule 6: isolated on brainsos-control-net)
check_db_ready() {
  local status
  status=$(docker inspect --format '{{.State.Health.Status}}' brainsos-control-litellm-db 2>/dev/null || docker inspect --format '{{.State.Health.Status}}' brainsos-infra-litellm-db 2>/dev/null || true)
  if [ "${status}" = "healthy" ]; then
    return 0
  fi
  docker compose exec -T litellm-db pg_isready -U "${LITELLM_DB_USER:-litellm}" -d "${LITELLM_DB_NAME:-litellm}" >/dev/null 2>&1
}

# Helper to check if containerized LiteLLM gateway is responding
check_litellm_ready() {
  local url
  url="$(get_litellm_url)"
  if curl -s -o /dev/null -w "%{http_code}" "${url}/health/liveness" 2>/dev/null | grep -qE '^(200|401|405)'; then
    return 0
  fi
  # Appliance lockdown overlay unpublishes the loopback port; trust the container healthcheck
  [ "$(docker inspect --format '{{.State.Health.Status}}' brainsos-control-litellm 2>/dev/null || true)" = "healthy" ]
}

# Helper to identify ASUS Ascent GX10 / DGX OS hardware context
is_gx10_hardware() {
  if [[ "$(uname -s)" != "Linux" ]]; then
    return 1
  fi
  if declare -F brainsos_is_gx10 >/dev/null 2>&1; then
    brainsos_is_gx10
    return $?
  fi
  local dmi_dir
  for dmi_dir in /sys/class/dmi/id /sys/devices/virtual/dmi/id; do
    if [ -f "${dmi_dir}/product_name" ] && grep -qi "GX10" "${dmi_dir}/product_name" 2>/dev/null; then
      return 0
    fi
    if [ -f "${dmi_dir}/sys_vendor" ] && grep -qi "ASUS" "${dmi_dir}/sys_vendor" 2>/dev/null \
      && [ -f "${dmi_dir}/board_name" ] && grep -qi "GX10" "${dmi_dir}/board_name" 2>/dev/null; then
      return 0
    fi
  done
  if [ -d "/opt/nvidia/dgx-dashboard-service" ] || uname -r 2>/dev/null | grep -qi "nvidia"; then
    return 0
  fi
  return 1
}

# ------------------------------------------------------------------------------
# Host System Management & Telemetry API Daemon (brainsos_telemetry.system)
# ------------------------------------------------------------------------------
start_system_api() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet brainsos-system-api.service 2>/dev/null; then
    log_info "Host System API is managed by systemd (brainsos-system-api.service active)."
    return 0
  fi

  local current_pid=""
  if [ -f "${SYSTEM_API_PID_FILE}" ] && kill -0 "$(cat "${SYSTEM_API_PID_FILE}" 2>/dev/null)" 2>/dev/null; then
    current_pid="$(cat "${SYSTEM_API_PID_FILE}")"
  fi

  local sys_api_host
  sys_api_host="$(PYTHONPATH="${REPO_ROOT}/packages/brainsOS-telemetry:${PYTHONPATH:-}" "${VENV_PYTHON}" -c "from brainsos_telemetry.system import get_default_api_host; print(get_default_api_host())" 2>/dev/null || echo "127.0.0.1")"
  if [ -z "${sys_api_host}" ] || [ "${sys_api_host}" = "0.0.0.0" ] || [ "${sys_api_host}" = "::" ]; then
    sys_api_host="127.0.0.1"
  fi

  if [ -n "${current_pid}" ] && { curl -s "http://${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT}/health" >/dev/null 2>&1 || curl -s "http://127.0.0.1:${BRAINSOS_SYSTEM_API_PORT}/health" >/dev/null 2>&1; }; then
    log_info "Host System API is already running and healthy (PID: ${current_pid}, http://${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT})."
    return 0
  fi

  # [b] bracket prevents pgrep -f from matching its own pattern string.
  local stale_pids
  stale_pids="$(pgrep -f "[b]rainsos_telemetry.system" 2>/dev/null || true)"
  if [ -n "${stale_pids}" ]; then
    for p in ${stale_pids}; do
      kill "${p}" 2>/dev/null || true
    done
    sleep 0.5
    for p in ${stale_pids}; do
      kill -9 "${p}" 2>/dev/null || true
    done
  fi
  rm -f "${SYSTEM_API_PID_FILE}"

  if command -v lsof >/dev/null 2>&1; then
    local port_pids
    port_pids=$(lsof -ti :"${BRAINSOS_SYSTEM_API_PORT}" 2>/dev/null || true)
    if [ -n "${port_pids}" ]; then
      for p in ${port_pids}; do kill -9 "${p}" 2>/dev/null || true; done
    fi
  fi

  # setsid + nohup + disown + </dev/null detaches the background daemon from our
  # controlling TTY and session so it survives terminal/subshell exits cleanly.
  log_info "Starting Host System Management & Telemetry API (${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT})..."
  BRAINSOS_SYSTEM_API_HOST="${sys_api_host}" \
  BRAINSOS_SYSTEM_API_PORT="${BRAINSOS_SYSTEM_API_PORT}" \
  SYSTEM_API_TOKEN="${SYSTEM_API_TOKEN:-}" \
  PYTHONPATH="${REPO_ROOT}/packages/brainsOS-telemetry:${REPO_ROOT}/packages/brainsOS-appliance:${REPO_ROOT}/packages/brainsOS-agent:${PYTHONPATH:-}" \
  nohup ${SETSID_CMD} "${VENV_PYTHON}" -m brainsos_telemetry.system --host "${sys_api_host}" --port "${BRAINSOS_SYSTEM_API_PORT}" </dev/null >"${LOG_DIR}/system_api.log" 2>&1 &
  local sys_api_pid=$!
  disown "${sys_api_pid}" 2>/dev/null || true
  echo "${sys_api_pid}" > "${SYSTEM_API_PID_FILE}"

  local ready=false
  for _ in {1..30}; do
    if curl -s "http://${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT}/health" >/dev/null 2>&1 || curl -s "http://127.0.0.1:${BRAINSOS_SYSTEM_API_PORT}/health" >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 0.5
  done
  if [ "${ready}" = true ]; then
    log_success "Host System API started (PID: ${sys_api_pid}, http://${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT})."
  else
    log_warn "Host System API launched (PID: ${sys_api_pid}), health endpoint still initializing."
    [ -f "${LOG_DIR}/system_api.log" ] && tail -n 20 "${LOG_DIR}/system_api.log" >&2 || true
  fi
}

stop_system_api() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet brainsos-system-api.service 2>/dev/null; then
    log_info "Host System API is managed by systemd (brainsos-system-api.service); skipping manual PID stop."
    return 0
  fi

  local pids
  pids=$(pgrep -f "[b]rainsos_telemetry.system" 2>/dev/null || true)
  if [ -f "${SYSTEM_API_PID_FILE}" ]; then
    local fpid
    fpid=$(cat "${SYSTEM_API_PID_FILE}" 2>/dev/null || true)
    [ -n "${fpid}" ] && pids="${pids} ${fpid}"
    rm -f "${SYSTEM_API_PID_FILE}"
  fi

  if [ -n "${pids}" ]; then
    log_info "Stopping Host System API process(es)..."
    for p in ${pids}; do
      kill "${p}" 2>/dev/null || true
    done
    sleep 0.5
    for p in $(pgrep -f "[b]rainsos_telemetry.system" 2>/dev/null || true); do
      kill -9 "${p}" 2>/dev/null || true
    done
    log_success "Host System API stopped."
  fi
}

status_system_api() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet brainsos-system-api.service 2>/dev/null; then
    log_success "Host System API: RUNNING (systemd: brainsos-system-api.service on port ${BRAINSOS_SYSTEM_API_PORT})"
    return 0
  fi

  local pid=""
  if [ -f "${SYSTEM_API_PID_FILE}" ] && kill -0 "$(cat "${SYSTEM_API_PID_FILE}" 2>/dev/null)" 2>/dev/null; then
    pid="$(cat "${SYSTEM_API_PID_FILE}")"
  else
    pid="$(pgrep -f "[b]rainsos_telemetry.system" 2>/dev/null | head -n 1 || true)"
    [ -n "${pid}" ] && echo "${pid}" > "${SYSTEM_API_PID_FILE}"
  fi

  local sys_api_host
  sys_api_host="$(PYTHONPATH="${REPO_ROOT}/packages/brainsOS-telemetry:${PYTHONPATH:-}" "${VENV_PYTHON}" -c "from brainsos_telemetry.system import get_default_api_host; print(get_default_api_host())" 2>/dev/null || echo "127.0.0.1")"
  if [ -z "${sys_api_host}" ] || [ "${sys_api_host}" = "0.0.0.0" ] || [ "${sys_api_host}" = "::" ]; then
    sys_api_host="127.0.0.1"
  fi

  if curl -s "http://${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT}/health" >/dev/null 2>&1 || curl -s "http://127.0.0.1:${BRAINSOS_SYSTEM_API_PORT}/health" >/dev/null 2>&1; then
    log_success "Host System API: RUNNING (PID: ${pid:-unknown}, http://${sys_api_host}:${BRAINSOS_SYSTEM_API_PORT})"
  elif [ -n "${pid}" ] && kill -0 "${pid}" 2>/dev/null; then
    log_warn "Host System API: STARTING (PID: ${pid}, port ${BRAINSOS_SYSTEM_API_PORT})"
  else
    log_warn "Host System API: NOT RUNNING on port ${BRAINSOS_SYSTEM_API_PORT}"
  fi
}

# ------------------------------------------------------------------------------
# Action: Stop
# ------------------------------------------------------------------------------
stop_services() {
  log_info "Stopping brainsOS host control plane..."

  stop_system_api
  
  # 1. Stop containerized LiteLLM gateway
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qE "brainsos-(control-|infra-)?litellm"; then
    log_info "Stopping containerized LiteLLM gateway..."
    docker compose stop litellm 2>/dev/null || true
    log_success "LiteLLM stopped."
  fi

  # Fallback: terminate legacy host PID if present
  if [ -f "${LITELLM_PID_FILE}" ]; then
    PID=$(cat "${LITELLM_PID_FILE}")
    if kill -0 "${PID}" 2>/dev/null; then
      log_info "Stopping legacy host LiteLLM (PID: ${PID})..."
      kill "${PID}" || true
      for i in {1..20}; do
        if ! kill -0 "${PID}" 2>/dev/null; then
          break
        fi
        sleep 0.5
      done
      if kill -0 "${PID}" 2>/dev/null; then
        kill -9 "${PID}" 2>/dev/null || true
      fi
    fi
    rm -f "${LITELLM_PID_FILE}"
  fi

  # Fallback: terminate any residual host process on LITELLM_PORT (excluding docker containers)
  if command -v lsof >/dev/null 2>&1; then
    PORT_PIDS=$(lsof -ti :"${LITELLM_PORT}" 2>/dev/null || true)
    if [ -n "${PORT_PIDS}" ]; then
      for p in ${PORT_PIDS}; do
        if ! ps -p "${p}" -o comm= 2>/dev/null | grep -qE "(docker|containerd)"; then
          log_info "Stopping residual host process on port ${LITELLM_PORT} (PID: ${p})..."
          kill "${p}" 2>/dev/null || true
        fi
      done
    fi
  fi

  # Stop Unified Queue Worker if running
  # Bracketed regex ([b]..., [s]...) prevents `pgrep -f` from matching its own subshell command string.
  WORKER_PIDS=$(pgrep -f "[b]rainsos_agent.worker" 2>/dev/null || true)
  if [ -f "${QUEUE_WORKER_PID_FILE}" ]; then
    PID=$(cat "${QUEUE_WORKER_PID_FILE}" 2>/dev/null || true)
    if [ -n "${PID}" ]; then
      WORKER_PIDS="${WORKER_PIDS} ${PID}"
    fi
    rm -f "${QUEUE_WORKER_PID_FILE}"
  fi
  rm -f "${QUEUE_WORKER_LOCK_FILE}"

  if [ -n "${WORKER_PIDS}" ]; then
    log_info "Stopping Unified Queue Worker process(es)..."
    for p in ${WORKER_PIDS}; do
      kill "${p}" 2>/dev/null || true
    done
    for _ in {1..10}; do
      STILL_RUNNING=$(pgrep -f "[b]rainsos_agent.worker" 2>/dev/null || true)
      [ -z "${STILL_RUNNING}" ] && break
      sleep 0.2
    done
    for p in $(pgrep -f "[b]rainsos_agent.worker" 2>/dev/null || true); do
      kill -9 "${p}" 2>/dev/null || true
    done
    log_success "Unified Queue Worker stopped."
  fi

  if command -v lsof >/dev/null 2>&1; then
    INGRESS_PIDS=$(lsof -ti :"${BRAINSOS_INGRESS_PORT}" 2>/dev/null || true)
    if [ -n "${INGRESS_PIDS}" ]; then
      for p in ${INGRESS_PIDS}; do kill -9 "${p}" 2>/dev/null || true; done
    fi
  fi

  # Stop DGX Telemetry bridge if running
  if [ -f "${DGX_BRIDGE_PID_FILE}" ]; then
    PID=$(cat "${DGX_BRIDGE_PID_FILE}")
    if kill -0 "${PID}" 2>/dev/null; then
      log_info "Stopping DGX Telemetry bridge (PID: ${PID})..."
      kill "${PID}" 2>/dev/null || true
    fi
    rm -f "${DGX_BRIDGE_PID_FILE}"
    log_success "DGX Telemetry bridge stopped."
  fi

  if command -v lsof >/dev/null 2>&1; then
    DGX_PIDS=$(lsof -ti :"${DGX_BRIDGE_PORT}" 2>/dev/null || true)
    if [ -n "${DGX_PIDS}" ]; then
      for p in ${DGX_PIDS}; do kill "${p}" 2>/dev/null || true; done
    fi
  fi

  # Stop Ollama control-net loopback bridge if running
  if [ -f "${OLLAMA_BRIDGE_PID_FILE}" ]; then
    PID=$(cat "${OLLAMA_BRIDGE_PID_FILE}" 2>/dev/null || true)
    if [ -n "${PID}" ] && kill -0 "${PID}" 2>/dev/null; then
      kill "${PID}" 2>/dev/null || true
    fi
    rm -f "${OLLAMA_BRIDGE_PID_FILE}"
  fi
  for p in $(pgrep -f "[s]ocat TCP4*-LISTEN:11434," 2>/dev/null || true); do
    kill "${p}" 2>/dev/null || true
  done

  if [ -f "${OLLAMA_PID_FILE}" ]; then
    PID=$(cat "${OLLAMA_PID_FILE}")
    if kill -0 "${PID}" 2>/dev/null; then
      log_info "Stopping host Ollama (PID: ${PID})..."
      kill "${PID}" || true
      for _ in {1..20}; do
        if ! kill -0 "${PID}" 2>/dev/null; then
          break
        fi
        sleep 0.5
      done
      if kill -0 "${PID}" 2>/dev/null; then
        kill -9 "${PID}" 2>/dev/null || true
      fi
    fi
    rm -f "${OLLAMA_PID_FILE}"
    log_success "Host Ollama stopped."
  fi

  # Stop local Langfuse stack only if explicitly requested (e.g., STOP_LANGFUSE=true)
  if [[ "${STOP_LANGFUSE:-false}" =~ ^(true|1|yes)$ ]]; then
    log_info "Stopping local Langfuse container stack..."
    "${REPO_ROOT}/scripts/setup/setup-langfuse.sh" stop 2>/dev/null || true
  fi
}

# ------------------------------------------------------------------------------
# Action: Status
# ------------------------------------------------------------------------------
status_services() {
  log_info "Checking brainsOS host control plane status..."
  
  # Ollama status
  if ! ollama_enabled; then
    log_info "Ollama: DISABLED (OLLAMA_ENABLED=false; cloud model routing)"
  elif curl -s "http://127.0.0.1:11434/api/tags" >/dev/null 2>&1; then
    log_success "Ollama: RUNNING on http://127.0.0.1:11434"
  else
    log_warn "Ollama: NOT RUNNING on http://127.0.0.1:11434"
  fi

  # Database status (Rule 6: isolated on brainsos-control-net)
  if check_db_ready; then
    log_success "Database (PostgreSQL): RUNNING (brainsos-control-litellm-db: healthy, Rule 6 isolated)"
  else
    log_warn "Database (PostgreSQL): NOT RUNNING (brainsos-control-litellm-db)"
  fi

  # LiteLLM status (Containerized)
  if check_litellm_ready; then
    log_success "LiteLLM: RUNNING (brainsos-control-litellm on http://127.0.0.1:${LITELLM_PORT})"
  else
    log_warn "LiteLLM: NOT RUNNING on http://127.0.0.1:${LITELLM_PORT}"
  fi

  # Langfuse Observability status
  LOCAL_LF_BODY=$(curl -s "http://localhost:${LANGFUSE_PORT}/api/public/health" 2>/dev/null || true)
  if [ -z "${LOCAL_LF_BODY}" ]; then
    LF_IP="$(get_container_ip brainsos-telemetry-langfuse-web)"
    if [ -n "${LF_IP}" ]; then
      LOCAL_LF_BODY=$(curl -s "http://${LF_IP}:3000/api/public/health" 2>/dev/null || true)
    fi
  fi
  REMOTE_LF_BODY=$(curl -s "${LANGFUSE_HOST}/api/public/health" 2>/dev/null || true)

  if [ -n "${LOCAL_LF_BODY}" ] && echo "${LOCAL_LF_BODY}" | grep -q '"status":"OK"'; then
    log_success "Langfuse: RUNNING locally on http://localhost:${LANGFUSE_PORT} (http://langfuse.brainsos.local:${LANGFUSE_PORT})"
  elif [ -n "${REMOTE_LF_BODY}" ] && echo "${REMOTE_LF_BODY}" | grep -q '"status":"OK"'; then
    log_success "Langfuse: RUNNING remotely at ${LANGFUSE_HOST}"
  else
    log_info "Langfuse: NOT RUNNING (LANGFUSE_AUTO_START=${LANGFUSE_AUTO_START})"
  fi

  # DGX Telemetry Bridge status (ASUS GX10 hardware profile only)
  if is_gx10_hardware && curl -s "http://127.0.0.1:11000" >/dev/null 2>&1; then
    BRIDGE_BIND="${DGX_BRIDGE_BIND:-$(get_docker_gateway)}"
    if curl -s "http://${BRIDGE_BIND}:${DGX_BRIDGE_PORT}" >/dev/null 2>&1; then
      log_success "DGX Bridge: RUNNING on http://${BRIDGE_BIND}:${DGX_BRIDGE_PORT} -> 127.0.0.1:11000"
    else
      log_warn "DGX Bridge: NOT RUNNING on http://${BRIDGE_BIND}:${DGX_BRIDGE_PORT}"
    fi
  fi

  # Unified Queue Worker & Ingress status
  WORKER_PID=""
  if [ -f "${QUEUE_WORKER_PID_FILE}" ] && kill -0 "$(cat "${QUEUE_WORKER_PID_FILE}")" 2>/dev/null; then
    WORKER_PID="$(cat "${QUEUE_WORKER_PID_FILE}")"
  else
    WORKER_PID="$(pgrep -f "[b]rainsos_agent.worker" | head -n 1 || true)"
    if [ -n "${WORKER_PID}" ]; then
      echo "${WORKER_PID}" > "${QUEUE_WORKER_PID_FILE}"
    fi
  fi

  if [ -n "${WORKER_PID}" ] && kill -0 "${WORKER_PID}" 2>/dev/null; then
    if curl -s "http://127.0.0.1:${BRAINSOS_INGRESS_PORT}/health/liveness" >/dev/null 2>&1; then
      log_success "Queue Worker & Ingress: RUNNING (PID: ${WORKER_PID}, http://127.0.0.1:${BRAINSOS_INGRESS_PORT})"
    else
      log_success "Queue Worker: RUNNING (PID: ${WORKER_PID})"
    fi
  else
    log_info "Queue Worker: NOT RUNNING"
  fi

  # Shared Stateless Hermes Runner status
  if docker compose ps runner-hermes 2>/dev/null | grep -qE "(Up|running)"; then
    log_success "Hermes Runner: RUNNING (runner-hermes:8642)"
  else
    log_info "Hermes Runner: NOT RUNNING (Run: docker compose up -d runner-hermes)"
  fi

  # Host System Management & Telemetry API status
  status_system_api
}

# ------------------------------------------------------------------------------
# Action: Start
# ------------------------------------------------------------------------------
start_services() {
  log_info "Starting brainsOS host control plane..."

  # 1. Start Ollama if not already responding
  if ! ollama_enabled; then
    log_info "Host Ollama disabled (OLLAMA_ENABLED=false); skipping inference engine and model seeding."
  elif curl -s "http://127.0.0.1:11434/api/tags" >/dev/null 2>&1; then
    log_info "Ollama is already running on http://127.0.0.1:11434."
  else
    log_info "Starting host Ollama daemon (bound strictly to 127.0.0.1:11434)..."
    OLLAMA_HOST="127.0.0.1:11434" nohup ${SETSID_CMD} ollama serve </dev/null >"${PID_DIR}/ollama.log" 2>&1 &
    OLLAMA_PID=$!
    disown "${OLLAMA_PID}" 2>/dev/null || true
    echo "${OLLAMA_PID}" > "${OLLAMA_PID_FILE}"
    
    # Wait for Ollama
    READY=false
    for _ in {1..30}; do
      if curl -s "http://127.0.0.1:11434/api/tags" >/dev/null 2>&1; then
        READY=true
        break
      fi
      sleep 1
    done

    if [ "${READY}" != true ]; then
      log_error "Failed to start Ollama on http://127.0.0.1:11434."
      [ -f "${PID_DIR}/ollama.log" ] && tail -n 20 "${PID_DIR}/ollama.log" >&2 || true
      exit 1
    fi
    log_success "Host Ollama started (PID: ${OLLAMA_PID})."
  fi

  # 1.5. Ensure required LLM weights are seeded in Ollama
  if ollama_enabled && [ -f "${REPO_ROOT}/scripts/setup/setup-models.sh" ]; then
    log_info "Verifying required LLM model weights in Ollama..."
    "${REPO_ROOT}/scripts/setup/setup-models.sh" || log_warn "Model seeding encountered a warning."
  fi

  # 2. Verify or start dedicated LiteLLM PostgreSQL database container (Rule 6: isolated)
  if check_db_ready; then
    log_info "LiteLLM PostgreSQL database is already responding (brainsos-control-litellm-db)."
  else
    log_info "Starting dedicated LiteLLM PostgreSQL database (brainsos-control-litellm-db)..."
    docker compose up -d litellm-db
    
    DB_READY=false
    for _ in {1..30}; do
      if check_db_ready; then
        DB_READY=true
        break
      fi
      sleep 1
    done

    if [ "${DB_READY}" != true ]; then
      log_error "Failed to start LiteLLM PostgreSQL database container (brainsos-control-litellm-db)."
      docker compose logs --tail 20 litellm-db >&2 || true
      exit 1
    fi
    log_success "LiteLLM PostgreSQL database started and responding."
  fi

  # 2.5. Optional: Start Langfuse Observability Stack if LANGFUSE_AUTO_START is enabled
  if [[ "${LANGFUSE_AUTO_START}" =~ ^(true|1|yes)$ ]]; then
    if curl -s "http://localhost:${LANGFUSE_PORT}/api/public/health" 2>/dev/null | grep -q '"status":"OK"' || \
       curl -s "http://localhost:3001/api/public/health" 2>/dev/null | grep -q '"status":"OK"'; then
      log_info "Langfuse observability stack is already running."
    else
      log_info "LANGFUSE_AUTO_START=true: Launching Langfuse observability stack..."
      "${REPO_ROOT}/scripts/setup/setup-langfuse.sh" start
    fi
  fi

  # 3. Verify or start containerized LiteLLM gateway
  if check_litellm_ready; then
    log_info "LiteLLM gateway is already running on http://127.0.0.1:${LITELLM_PORT}."
  else
    log_info "Starting containerized LiteLLM gateway (brainsos-control-litellm)..."
    docker compose up -d litellm

    READY=false
    for _ in $(seq 1 90); do
      if check_litellm_ready; then
        READY=true
        break
      fi
      sleep 1
    done

    if [ "${READY}" != true ]; then
      log_error "Failed to start LiteLLM on port ${LITELLM_PORT}."
      log_error "Check container logs with: docker compose logs litellm"
      exit 1
    fi
    log_success "LiteLLM gateway started."
  fi

  # 3.5. On Linux, bridge LiteLLM's isolated control-net host.docker.internal:11434 -> 127.0.0.1:11434 (Rule 2)
  if [[ "$(uname -s)" == "Linux" ]] && ollama_enabled && curl -s "http://127.0.0.1:11434/api/tags" >/dev/null 2>&1 && command -v socat >/dev/null 2>&1; then
    OLLAMA_GW_IP="$(docker exec brainsos-control-litellm awk '$2 == "host.docker.internal" {print $1; exit}' /etc/hosts 2>/dev/null || true)"
    if [ -n "${OLLAMA_GW_IP}" ] && [ "${OLLAMA_GW_IP}" != "127.0.0.1" ]; then
      if ! curl -s --connect-timeout 1 "http://${OLLAMA_GW_IP}:11434/api/tags" >/dev/null 2>&1; then
        for p in $(pgrep -f "[s]ocat TCP4*-LISTEN:11434," 2>/dev/null || true); do kill "${p}" 2>/dev/null || true; done
        RANGE_OPT=",range=${OLLAMA_GW_IP%.*}.0/24"
        nohup ${SETSID_CMD} socat "TCP4-LISTEN:11434,fork,reuseaddr,bind=${OLLAMA_GW_IP}${RANGE_OPT}" "TCP4:127.0.0.1:11434" \
          </dev/null >"${PID_DIR}/ollama_bridge.log" 2>&1 &
        OLLAMA_BRIDGE_PID=$!
        disown "${OLLAMA_BRIDGE_PID}" 2>/dev/null || true
        echo "${OLLAMA_BRIDGE_PID}" > "${OLLAMA_BRIDGE_PID_FILE}"
        log_success "Control-plane Ollama loopback bridge started (PID: ${OLLAMA_BRIDGE_PID}, ${OLLAMA_GW_IP}:11434 -> 127.0.0.1:11434)."
      fi
    fi
  fi

  # 4. Provision fleet virtual keys in LiteLLM control plane database
  if [ -n "${LITELLM_MASTER_KEY}" ]; then
    provision_vkey() {
      local key="$1"
      local alias="$2"
      local budget="${3:-}"
      [ -z "${key}" ] && return 0

      local litellm_url
      litellm_url="$(get_litellm_url)"

      local py_bin="${VENV_PYTHON:-python3}"
      local encoded_key
      encoded_key=$("${py_bin}" -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${key}")

      local key_info
      key_info=$(curl -s -X GET "${litellm_url}/key/info?key=${encoded_key}" \
        -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" || echo "")

      # Parse JSON structurally instead of grep regex so special chars or nested status keys never mis-match.
      if [ -n "${key_info}" ] && "${py_bin}" -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
info = data.get("info") if isinstance(data, dict) and isinstance(data.get("info"), dict) else data
ok = isinstance(info, dict) and info.get("key_alias") == sys.argv[2] and info.get("status") != "deleted"
sys.exit(0 if ok else 1)
' "${key_info}" "${alias}"; then
        log_info "LiteLLM virtual key '${alias}' is already active and verified."
        return 0
      fi

      # If an older key exists under this alias (or legacy brainsos-operator / */editor/), delete it first to satisfy unique key alias constraint
      local del_keys_payload
      del_keys_payload=$("${py_bin}" -c 'import json, sys; print(json.dumps({"keys": [sys.argv[1]]}))' "${key}")
      local del_aliases_payload
      del_aliases_payload=$("${py_bin}" -c '
import json, sys
alias, domain = sys.argv[1], sys.argv[2]
aliases = [alias]
if alias == "brainsOs.console" or "/editor/" in alias:
    aliases.extend(["brainsOS.console", "brainsos-operator", f"{domain}/editor/", "local.brainsos.ai/editor/"])
print(json.dumps({"key_aliases": aliases}))
' "${alias}" "${BRAINSOS_DOMAIN:-local.brainsos.ai}")

      curl -s -o /dev/null -X POST "${litellm_url}/key/delete" \
        -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
        -H "Content-Type: application/json" \
        -d "${del_keys_payload}" || true
      curl -s -o /dev/null -X POST "${litellm_url}/key/delete" \
        -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
        -H "Content-Type: application/json" \
        -d "${del_aliases_payload}" || true

      log_info "Registering LiteLLM virtual key '${alias}' in database..."
      local key_owner="${BRAINSOS_SUPERUSER_USERNAME:-admin}"
      local payload
      payload=$("${py_bin}" -c '
import json, sys
k, alias, owner, budget = sys.argv[1:5]
body = {"key": k, "key_alias": alias, "user_id": owner, "models": []}
if budget:
    body["max_budget"] = float(budget)
print(json.dumps(body))
' "${key}" "${alias}" "${key_owner}" "${budget}")

      local res
      res=$(curl -s -w "\nHTTP_STATUS:%{http_code}" \
        -X POST "${litellm_url}/key/generate" \
        -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
        -H "Content-Type: application/json" \
        -d "${payload}" || echo "HTTP_STATUS:000")
      if echo "${res}" | grep -q "HTTP_STATUS:200"; then
        log_success "LiteLLM virtual key '${alias}' initialized in database."
      else
        log_warn "Failed to register LiteLLM virtual key '${alias}': $(echo "${res}" | head -n 1)"
      fi
    }

    OPERATOR_KEY_ALIAS="brainsOs.console"
    DEFAULT_VKEY_BUDGET="${LITELLM_DEFAULT_MAX_BUDGET:-25.0}"
    provision_vkey "${OPERATOR_LITELLM_KEY}" "${OPERATOR_KEY_ALIAS}" "${DEFAULT_VKEY_BUDGET}"
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qE '^brainsos-(app-)?code-server$'; then
      docker compose up -d code-server >/dev/null 2>&1 || true
    fi
    provision_vkey "${TERRASTELLA_LITELLM_KEY}" "brainsos-terrastella" "${DEFAULT_VKEY_BUDGET}"
    provision_vkey "${MARVIN_LITELLM_KEY}" "brainsos-marvin" "${DEFAULT_VKEY_BUDGET}"
    provision_vkey "${BAWTFORD_LITELLM_KEY}" "brainsos-bawtford" "${DEFAULT_VKEY_BUDGET}"
    provision_vkey "${HERMES_LITELLM_KEY}" "hermes-agent" "${DEFAULT_VKEY_BUDGET}"
  fi

  # 4c. Ensure segregated OpenBao secret manager & egress AppRole are ready (#387)
  if [ -x "${REPO_ROOT}/scripts/setup/setup-secrets.sh" ]; then
    "${REPO_ROOT}/scripts/setup/setup-secrets.sh" || log_warn "Could not initialize OpenBao secret manager (Docker may be inactive)."
  fi

  # 5. Start Shared Stateless Hermes Agent Runner container
  log_info "Ensuring shared stateless Hermes runner (runner-hermes) is running..."
  docker compose up -d runner-hermes 2>/dev/null || log_warn "Could not start runner-hermes container (Docker may be inactive)."

  # 6. Start Unified Asynchronous Queue Worker & Mail Ingress
  if [ "$(uname -s)" = "Linux" ] && command -v ip >/dev/null 2>&1; then
    if ! ip link show "${BRAINSOS_MAIL_BRIDGE:-br-mail}" >/dev/null 2>&1; then
      docker compose up --no-start mail-server >/dev/null 2>&1 || true
    fi
  fi

  local mail_ingress_host
  mail_ingress_host="$(PYTHONPATH="${REPO_ROOT}/packages/brainsOS-mail:${REPO_ROOT}/packages/brainsOS-queue:${REPO_ROOT}/packages/brainsOS-agent:${REPO_ROOT}/packages/brainsOS-telemetry:${PYTHONPATH:-}" "${VENV_PYTHON}" -c "from brainsos_agent.worker import get_default_ingress_host; print(get_default_ingress_host())" 2>/dev/null || echo "127.0.0.1")"
  if [ -z "${mail_ingress_host}" ] || [ "${mail_ingress_host}" = "0.0.0.0" ] || [ "${mail_ingress_host}" = "::" ]; then
    mail_ingress_host="127.0.0.1"
  fi

  CURRENT_WORKER_PID=""
  if [ -f "${QUEUE_WORKER_PID_FILE}" ] && kill -0 "$(cat "${QUEUE_WORKER_PID_FILE}")" 2>/dev/null; then
    CURRENT_WORKER_PID="$(cat "${QUEUE_WORKER_PID_FILE}")"
  fi

  ALL_WORKER_PIDS="$(pgrep -f "[b]rainsos_agent.worker" 2>/dev/null || true)"

  if [ -n "${CURRENT_WORKER_PID}" ] && [ "${ALL_WORKER_PIDS}" = "${CURRENT_WORKER_PID}" ] && { curl -s "http://${mail_ingress_host}:${BRAINSOS_INGRESS_PORT}/health/liveness" >/dev/null 2>&1 || curl -s "http://127.0.0.1:${BRAINSOS_INGRESS_PORT}/health/liveness" >/dev/null 2>&1; }; then
    log_info "Unified Queue Worker is already running and healthy (PID: ${CURRENT_WORKER_PID}, http://${mail_ingress_host}:${BRAINSOS_INGRESS_PORT})."
  else
    if [ -n "${ALL_WORKER_PIDS}" ]; then
      log_warn "Sweeping stale or duplicate queue worker process(es): ${ALL_WORKER_PIDS}..."
      for p in ${ALL_WORKER_PIDS}; do
        kill "${p}" 2>/dev/null || true
      done
      sleep 1
      for p in ${ALL_WORKER_PIDS}; do
        if kill -0 "${p}" 2>/dev/null; then
          kill -9 "${p}" 2>/dev/null || true
        fi
      done
    fi
    rm -f "${QUEUE_WORKER_PID_FILE}"
    rm -f "${QUEUE_WORKER_LOCK_FILE}"

    if command -v lsof >/dev/null 2>&1; then
      INGRESS_PIDS=$(lsof -ti :"${BRAINSOS_INGRESS_PORT}" 2>/dev/null || true)
      if [ -n "${INGRESS_PIDS}" ]; then
        for p in ${INGRESS_PIDS}; do kill -9 "${p}" 2>/dev/null || true; done
      fi
    fi

    log_info "Starting Unified Asynchronous Queue Worker & Mail Ingress (${mail_ingress_host}:${BRAINSOS_INGRESS_PORT})..."
    BRAINSOS_INGRESS_HOST="${mail_ingress_host}" \
    BRAINSOS_INGRESS_PORT="${BRAINSOS_INGRESS_PORT}" \
    BRAINSOS_QUEUE_LOCK_FILE="${QUEUE_WORKER_LOCK_FILE}" \
    PYTHONPATH="${REPO_ROOT}/packages/brainsOS-mail:${REPO_ROOT}/packages/brainsOS-queue:${REPO_ROOT}/packages/brainsOS-agent:${REPO_ROOT}/packages/brainsOS-telemetry:${PYTHONPATH:-}" \
    nohup ${SETSID_CMD} "${VENV_PYTHON}" -m brainsos_agent.worker </dev/null >"${PID_DIR}/queue_worker.log" 2>&1 &
    QUEUE_WORKER_PID=$!
    disown "${QUEUE_WORKER_PID}" 2>/dev/null || true
    echo "${QUEUE_WORKER_PID}" > "${QUEUE_WORKER_PID_FILE}"

    # Wait for Ingress HTTP readiness
    READY=false
    for _ in {1..30}; do
      if curl -s "http://${mail_ingress_host}:${BRAINSOS_INGRESS_PORT}/health/liveness" >/dev/null 2>&1 || curl -s "http://127.0.0.1:${BRAINSOS_INGRESS_PORT}/health/liveness" >/dev/null 2>&1; then
        READY=true
        break
      fi
      sleep 0.5
    done
    if [ "${READY}" = true ]; then
      log_success "Unified Queue Worker & Mail Ingress started (PID: ${QUEUE_WORKER_PID}, http://${mail_ingress_host}:${BRAINSOS_INGRESS_PORT})."
    else
      log_warn "Queue Worker started (PID: ${QUEUE_WORKER_PID}), ingress endpoint still pending."
      [ -f "${PID_DIR}/queue_worker.log" ] && tail -n 20 "${PID_DIR}/queue_worker.log" >&2 || true
    fi
  fi


  # 6b. Start DGX Telemetry Reverse Proxy Bridge (ASUS GX10 appliance profile only)
  if is_gx10_hardware && curl -s "http://127.0.0.1:11000" >/dev/null 2>&1; then
    BRIDGE_BIND="${DGX_BRIDGE_BIND:-$(get_docker_gateway)}"
    if curl -s "http://${BRIDGE_BIND}:${DGX_BRIDGE_PORT}" >/dev/null 2>&1; then
      log_info "DGX Telemetry bridge is already running on ${BRIDGE_BIND}:${DGX_BRIDGE_PORT}."
    else
      if command -v socat >/dev/null 2>&1; then
        log_info "Starting DGX Telemetry reverse proxy bridge on ${BRIDGE_BIND}:${DGX_BRIDGE_PORT}..."
        nohup ${SETSID_CMD} socat "TCP-LISTEN:${DGX_BRIDGE_PORT},fork,reuseaddr,bind=${BRIDGE_BIND}" "TCP:127.0.0.1:11000" \
          </dev/null >"${PID_DIR}/dgx_bridge.log" 2>&1 &
        DGX_BRIDGE_PID=$!
        disown "${DGX_BRIDGE_PID}" 2>/dev/null || true
        echo "${DGX_BRIDGE_PID}" > "${DGX_BRIDGE_PID_FILE}"
        log_success "DGX Telemetry bridge started (PID: ${DGX_BRIDGE_PID}, bound to ${BRIDGE_BIND})."
      else
        log_warn "socat is not installed; DGX Telemetry bridge cannot be started."
      fi
    fi
  fi

  # 7. Start Host System Management & Telemetry API (port 8010)
  start_system_api

  status_services
}

case "${1:-start}" in
  start)
    start_services
    ;;
  stop)
    stop_services
    ;;
  status)
    status_services
    ;;
  restart)
    stop_services
    sleep 2
    start_services
    ;;
  *)
    echo "Usage: $0 {start|stop|status|restart}"
    exit 1
    ;;
esac
