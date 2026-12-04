# ==============================================================================
# brainsOS: Shared Bash Helper Library (scripts/lib/common.sh)
#
# Regular file (mode 0644, zero symlinks per AGENTS.md Rule 8) compatible with
# both macOS Bash 3.2 and Ubuntu/DGX OS Bash 5.x.
#
# Standalone Test Invariant:
#   Several pytest suites copy individual scripts into a temporary directory via
#   shutil.copy2() WITHOUT copying scripts/lib/. Every script that sources this
#   file MUST guard the source with an inline fallback when common.sh is absent.
# ==============================================================================

# Double-source guard: if another sourced file already loaded common.sh in the
# same shell process, return immediately so readonly/function definitions stay
# idempotent.
[ -n "${_BRAINSOS_LIB_COMMON_LOADED:-}" ] && return 0
_BRAINSOS_LIB_COMMON_LOADED=1

# ANSI terminal color escapes for structured operator output.
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
# Errors go to stderr (>&2) so callers capturing stdout (e.g. JSON or file paths)
# never mix diagnostic errors with structured output.
log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
fail_check()  { log_error "$*"; exit 1; }

# Resolve the repository root from a caller's SCRIPT_DIR.
# Walking parent directories for marker files handles tmp_path test sandboxes
# where .git may not exist.
brainsos_resolve_repo_root() {
  local script_dir="${1:?brainsos_resolve_repo_root requires script_dir}"
  if [ -n "${BRAINSOS_REPO_ROOT:-}" ]; then
    printf '%s\n' "${BRAINSOS_REPO_ROOT}"
    return 0
  fi

  local git_root=""
  git_root="$(git -C "${script_dir}" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -n "${git_root}" ]; then
    printf '%s\n' "${git_root}"
    return 0
  fi

  local check_dir="${script_dir}"
  while [ "${check_dir}" != "/" ] && [ -n "${check_dir}" ]; do
    if [ -f "${check_dir}/config/default_settings/agents.yaml" ] \
      || [ -f "${check_dir}/config/agents.yaml" ] \
      || [ -f "${check_dir}/docker-compose.yml" ] \
      || [ -d "${check_dir}/.git" ]; then
      printf '%s\n' "${check_dir}"
      return 0
    fi
    check_dir="$(dirname "${check_dir}")"
  done

  (cd "${script_dir}/../.." && pwd)
}

# Source an .env file with auto-export enabled (`set -a`).
# Plain `.` only populates shell-local variables; `set -a` marks every newly
# assigned variable for export so child processes (docker compose, python3)
# inherit them automatically.
brainsos_load_env() {
  local env_file="${1:?brainsos_load_env requires env_file}"
  if [ -f "${env_file}" ]; then
    set -a
    # shellcheck disable=SC1090
    . "${env_file}"
    set +a
  fi
}

# Convert a potentially relative or tilde-prefixed path into an absolute path
# anchored at repo_root without requiring the directory to exist yet.
brainsos_abspath() {
  local raw_path="${1:-}"
  local repo_root="${2:-.}"
  if [ -z "${raw_path}" ]; then
    return 0
  fi
  case "${raw_path}" in
    "~")
      raw_path="${HOME}"
      ;;
    "~/"*)
      raw_path="${HOME}/${raw_path#\~/}"
      ;;
  esac
  if [ "${raw_path#/}" = "${raw_path}" ]; then
    raw_path="${repo_root%/}/${raw_path#./}"
  fi
  printf '%s\n' "${raw_path}"
}

# Detect whether we are running on an ASUS Ascent GX10 / NVIDIA DGX OS appliance.
# Matches env_utils.py: either product_name contains GX10, or BOTH sys_vendor
# contains ASUS AND board_name contains GX10 (preventing non-GX10 ASUS false positives).
brainsos_is_gx10() {
  if [ -d "/opt/nvidia/dgx-dashboard-service" ]; then
    return 0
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
  if uname -r 2>/dev/null | grep -qi "nvidia"; then
    return 0
  fi
  return 1
}

# Re-execute the calling script inside the `docker` group using `sg docker`.
# Arguments are individually shell-escaped (`@Q` on Bash 4.4+, `printf '%q '` on
# older Bash 3.2) so paths or flags containing spaces/metacharacters cannot break
# or inject commands into `sg -c`.
brainsos_reexec_sg_docker() {
  local script_path="${1:?brainsos_reexec_sg_docker requires script_path}"
  shift
  local reexec_cmd=""
  if [ "${BASH_VERSINFO[0]:-0}" -gt 4 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -ge 4 ]; }; then
    reexec_cmd="${script_path@Q}"
    local arg
    for arg in "$@"; do
      reexec_cmd+=" ${arg@Q}"
    done
  else
    reexec_cmd="$(printf '%q ' "${script_path}" ${1+"$@"})"
    reexec_cmd="${reexec_cmd% }"
  fi
  exec sg docker -c "${reexec_cmd}"
}

# Enforce a keep-N retention limit on timestamped files matching glob_pattern.
# Uses `while IFS= read -r` instead of `xargs` so paths with spaces are safe on
# both macOS BSD and GNU userlands.
brainsos_prune_retention() {
  local target_dir="${1:?brainsos_prune_retention requires target_dir}"
  local pattern="${2:?brainsos_prune_retention requires glob pattern}"
  local keep_count="${3:-14}"

  [ -d "${target_dir}" ] || return 0

  local total
  total="$(find "${target_dir}" -maxdepth 1 -name "${pattern}" -type f | wc -l | tr -d ' ')"
  if [ "${total}" -gt "${keep_count}" ]; then
    local excess=$((total - keep_count))
    log_info "Pruning ${excess} oldest file(s) matching ${pattern} (limit: ${keep_count})..."
    find "${target_dir}" -maxdepth 1 -name "${pattern}" -type f | sort | head -n "${excess}" | while IFS= read -r old_file; do
      [ -n "${old_file}" ] || continue
      rm -f "${old_file}"
      log_info "  Pruned: $(basename "${old_file}")"
    done
  fi
}

# Invoke the atomic env-upsert helper if available.
brainsos_env_upsert() {
  local repo_root="${1:?brainsos_env_upsert requires repo_root}"
  local env_file="${2:?brainsos_env_upsert requires env_file}"
  shift 2
  local helper="${repo_root}/scripts/control/env-upsert.sh"
  if [ -x "${helper}" ] || [ -f "${helper}" ]; then
    bash "${helper}" --file "${env_file}" "$@"
  else
    log_error "Missing env-upsert helper at ${helper}"
    return 1
  fi
}
