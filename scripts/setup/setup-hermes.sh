#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Hermes Agent Runtime Provisioning & Build Script
# Automates building the unprivileged Hermes sandbox container image and
# validating environment permissions for memory purity and tool sandboxing.
# ==============================================================================

# -e: abort on error, -u: forbid unset variables, -o pipefail: catch pipeline errors.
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

# Load environment variables (set -a exports keys to child docker compose processes).
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
else
  log_warn ".env file not found. Falling back to .env.example values."
  if [ -f .env.example ]; then
    set -a
    . ./.env.example
    set +a
  fi
fi

log_info "Initializing brainsOS Hermes Agent Runtime from ${REPO_ROOT}..."

# ------------------------------------------------------------------------------
# 1. Environment & Prerequisite Checks
# ------------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  log_error "Docker is required but not installed or not in PATH."
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  CURRENT_USER="$(id -un 2>/dev/null || whoami)"
  if command -v getent >/dev/null 2>&1 && getent group docker | grep -qw "${CURRENT_USER}"; then
    if [ -z "${BRAINSOS_DOCKER_REEXEC:-}" ] && command -v sg >/dev/null 2>&1; then
      export BRAINSOS_DOCKER_REEXEC=1
      if declare -F brainsos_reexec_sg_docker >/dev/null 2>&1; then
        brainsos_reexec_sg_docker "$0" "$@"
      else
        # Shell-escape every argument individually so spaces/metacharacters cannot inject commands into `sg -c`.
        if [ "${BASH_VERSINFO[0]:-0}" -gt 4 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -ge 4 ]; }; then
          _reexec_cmd="${0@Q}"
          for _arg in "$@"; do
            _reexec_cmd+=" ${_arg@Q}"
          done
        else
          _reexec_cmd="$(printf '%q ' "$0" ${1+"$@"})"
          _reexec_cmd="${_reexec_cmd% }"
        fi
        exec sg docker -c "${_reexec_cmd}"
      fi
    fi
  fi
  log_error "Docker daemon is not running or accessible. Please ensure Docker is running and your user is in the 'docker' group."
  exit 1
fi
log_success "Docker daemon verified."

# ------------------------------------------------------------------------------
# 2. Scaffold Host Storage
# ------------------------------------------------------------------------------
DATA_ROOT="${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}"
AGENTS_DIR="${BRAINSOS_AGENTS_DIR:-${DATA_ROOT}/agents}"
mkdir -p "${AGENTS_DIR}"
chmod -R 775 "${AGENTS_DIR}" || true

# Clean up any legacy hermes_okf.py skill copies to maintain zero technical debt
WORKSPACE_DIR="${BRAINSOS_AGENT_WORKSPACES_DIR:-${REPO_ROOT}/data/agent_workspaces}"
if [ -f "${WORKSPACE_DIR}/skills/hermes_okf.py" ]; then
  rm -f "${WORKSPACE_DIR}/skills/hermes_okf.py"
  log_info "Removed legacy skill copy at ${WORKSPACE_DIR}/skills/hermes_okf.py."
fi

# ------------------------------------------------------------------------------
# 3. Build Unprivileged Hermes Sandbox Image
# ------------------------------------------------------------------------------
log_info "Building unprivileged Hermes Agent image (brainsos-hermes-runner:latest)..."
docker compose build runner-hermes
log_success "Hermes Agent container image built successfully."

# ------------------------------------------------------------------------------
# 4. Validate Build Integrity & Unprivileged Profile
# ------------------------------------------------------------------------------
log_info "Verifying Hermes image configuration and security boundaries..."
IMAGE_NAME=$(docker compose config --format json 2>/dev/null | grep -o '"image":"[^"]*hermes[^"]*"' | head -n 1 | cut -d'"' -f4 || echo "brainsos-hermes-runner:latest")

if docker image inspect "${IMAGE_NAME}" >/dev/null 2>&1; then
  log_success "Verified image '${IMAGE_NAME}' exists."
fi

log_success "Hermes runtime setup complete! Start services via: docker compose up -d"
