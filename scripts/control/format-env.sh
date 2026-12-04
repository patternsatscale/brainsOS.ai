#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Environment File Organizer & Formatter (format-env.sh)
#
# Formats and organizes .env to mirror the canonical structure, section
# headings, and comments of .env.example while preserving all secret values,
# creating a safety backup, and appending any unmapped variables safely at the end.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}/scripts/lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  source "${_COMMON_LIB}"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  GREEN="\033[0;32m"
  BLUE="\033[0;34m"
  RED="\033[0;31m"
  NC="\033[0m"
  log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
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

show_help() {
  echo "Usage: $0 [-h|--help]"
  echo ""
  echo "Formats .env to match .env.example section headings and comments while"
  echo "preserving all existing secret values and appending unmapped overrides."
  echo "Respects BRAINSOS_ENV_FILE if set (default: <repo>/.env)."
}

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      log_error "Unknown option: $1"
      show_help >&2
      exit 1
      ;;
  esac
done

ENV_FILE="${BRAINSOS_ENV_FILE:-${REPO_ROOT}/.env}"
EXAMPLE_FILE="${REPO_ROOT}/.env.example"

if [ ! -f "${ENV_FILE}" ]; then
  log_error ".env file not found at ${ENV_FILE}."
  exit 1
fi

if [ ! -f "${EXAMPLE_FILE}" ]; then
  log_error ".env.example template not found at ${EXAMPLE_FILE}."
  exit 1
fi

# Create timestamped safety backup with 0600 permissions so secrets never leak.
BACKUP_FILE="${ENV_FILE}.bak-$(date +%Y%m%d%H%M%S)"
(
  umask 077
  cp "${ENV_FILE}" "${BACKUP_FILE}"
  cp "${ENV_FILE}" "${ENV_FILE}.bak"
)
chmod 600 "${BACKUP_FILE}" "${ENV_FILE}.bak"
log_info "Created backup of current .env at ${BACKUP_FILE}"

# Format .env using python3 (single-quoted 'EOF' prevents Bash $-expansion).
python3 - "${ENV_FILE}" "${EXAMPLE_FILE}" << 'EOF'
import os
import sys
import tempfile

# Resolve symlinks so os.replace updates the backing file in place rather than clobbering a symlink.
env_file = os.path.realpath(sys.argv[1])
example_file = sys.argv[2]

current_vars = {}
with open(env_file, "r", encoding="utf-8") as f:
    for line in f:
        line_s = line.strip()
        if not line_s or line_s.startswith("#"):
            continue
        if "=" in line:
            k, v = line.split("=", 1)
            current_vars[k.strip()] = v.rstrip("\r\n")

formatted_lines = []
handled_keys = set()

with open(example_file, "r", encoding="utf-8") as f:
    for line in f:
        line_rstrip = line.rstrip("\r\n")
        line_s = line_rstrip.strip()
        if not line_s or line_s.startswith("#"):
            formatted_lines.append(line_rstrip)
            continue
        if "=" in line_s:
            k, default_v = line_rstrip.split("=", 1)
            k = k.strip()
            handled_keys.add(k)
            if k in current_vars:
                formatted_lines.append(f"{k}={current_vars[k]}")
            else:
                formatted_lines.append(f"{k}={default_v}")
        else:
            formatted_lines.append(line_rstrip)

unmapped_keys = [k for k in current_vars if k not in handled_keys]
if unmapped_keys:
    formatted_lines.append("")
    formatted_lines.append("# ==============================================================================")
    formatted_lines.append("# Custom & Unmapped Overrides")
    formatted_lines.append("# ==============================================================================")
    for k in sorted(unmapped_keys):
        formatted_lines.append(f"{k}={current_vars[k]}")

formatted_content = "\n".join(formatted_lines) + "\n"

# Write to a 0600 temp file on the same directory/filesystem before atomic os.replace.
env_dir = os.path.dirname(os.path.abspath(env_file))
fd, temp_file = tempfile.mkstemp(prefix=".env.fmt.", dir=env_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(formatted_content)
    os.chmod(temp_file, 0o600)
    os.replace(temp_file, env_file)
except Exception:
    if os.path.exists(temp_file):
        os.unlink(temp_file)
    raise
EOF

chmod 600 "${ENV_FILE}"
log_success "Successfully organized .env to match .env.example architecture."
