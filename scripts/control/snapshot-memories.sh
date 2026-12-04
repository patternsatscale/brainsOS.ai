#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Memories Snapshot & Rollback Manager
# Backs up the pure OKF Markdown knowledge plane and manages retention
# ==============================================================================

# -e: abort on failure, -u: forbid unset variables, -o pipefail: catch pipeline errors.
set -euo pipefail
# umask 077 ensures memory snapshots are owner-readable only (0600).
umask 077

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

show_help() {
  echo "Usage: $(basename "$0") [--restore <path-to-snapshot.tar.gz>] [-h|--help]"
  echo ""
  echo "Creates a compressed snapshot of pure OKF Markdown memories (and Git snapshot"
  echo "if data/ is a Git repository), or restores from a snapshot archive."
}

ACTION="snapshot"
SNAPSHOT_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --restore)
      ACTION="restore"
      SNAPSHOT_ARG="${2:-}"
      if [ -z "${SNAPSHOT_ARG}" ]; then
        log_error "Usage: $0 --restore <path-to-snapshot.tar.gz>"
        exit 1
      fi
      shift 2
      ;;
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

# Read data dir from .env if available (set -a exports keys).
cd "${REPO_ROOT}"
_EXPLICIT_DATA_DIR="${BRAINSOS_DATA_DIR:-}"
if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi
if [ -n "${_EXPLICIT_DATA_DIR}" ]; then
  BRAINSOS_DATA_DIR="${_EXPLICIT_DATA_DIR}"
fi

DATA_ROOT="${BRAINSOS_DATA_DIR:-./data}"
if [[ "$DATA_ROOT" != /* ]]; then
  DATA_ROOT="${REPO_ROOT}/${DATA_ROOT#./}"
fi

EXPLICIT_MEMORIES_DIR=false
if [ -n "${BRAINSOS_MEMORIES_DIR:-}" ]; then
  EXPLICIT_MEMORIES_DIR=true
fi
DATA_DIR="${BRAINSOS_MEMORIES_DIR:-${BRAINSOS_AGENTS_DIR:-${DATA_ROOT}/agents}}"
if [[ "$DATA_DIR" != /* ]]; then
  MEMORIES_DIR="${REPO_ROOT}/${DATA_DIR#./}"
else
  MEMORIES_DIR="${DATA_DIR}"
fi

BACKUP_DIR="${DATA_ROOT}/backups"
mkdir -p "${BACKUP_DIR}"

# ------------------------------------------------------------------------------
# Handle Restore Mode (MUST run before Git snapshot so restore never pushes old state)
# ------------------------------------------------------------------------------
if [ "${ACTION}" = "restore" ]; then
  if [ ! -f "${SNAPSHOT_ARG}" ]; then
    log_error "Snapshot file not found: ${SNAPSHOT_ARG}"
    exit 1
  fi
  if ! tar -tzf "${SNAPSHOT_ARG}" >/dev/null 2>&1; then
    log_error "Snapshot file is corrupt or not a valid gzip tarball: ${SNAPSHOT_ARG}"
    exit 1
  fi
  log_warn "Restoring memories from: ${SNAPSHOT_ARG}"
  log_warn "Target directory: ${MEMORIES_DIR}"
  read -p "Are you sure you want to overwrite current memories? (y/N): " -r CONFIRM
  if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
    mkdir -p "${MEMORIES_DIR}"
    # --no-same-owner prevents tar from preserving untrusted numeric UID/GID ownership.
    tar --no-same-owner -xzf "${SNAPSHOT_ARG}" -C "${MEMORIES_DIR}"
    log_success "Memories successfully restored from ${SNAPSHOT_ARG}."
    exit 0
  else
    log_info "Restore cancelled."
    exit 0
  fi
fi

# ------------------------------------------------------------------------------
# Git-Backed Private Repository Snapshot Routine
# ------------------------------------------------------------------------------
if [ -d "${DATA_ROOT}/.git" ]; then
  log_info "Detected Git repository in ${DATA_ROOT}. Creating automated Git snapshot..."
  (
    cd "${DATA_ROOT}"
    git add agents/ settings/ skills/ runners/ 2>/dev/null || git add .
    if ! git diff-index --quiet HEAD -- 2>/dev/null; then
      TIMESTAMP_UTC="$(date -u +'%Y-%m-%d %H:%M:%SZ')"
      git commit -m "chore(snapshot): automated fleet memory & soul snapshot [${TIMESTAMP_UTC}]"
      log_success "Created Git commit snapshot in ${DATA_ROOT}."
      if git remote 2>/dev/null | grep -q "origin"; then
        CURRENT_BRANCH="$(git branch --show-current 2>/dev/null || echo "main")"
        log_info "Pushing snapshot to remote origin/${CURRENT_BRANCH}..."
        git push origin "${CURRENT_BRANCH}" || log_warn "Git push failed or remote was unreachable."
      fi
    else
      log_info "No changes detected in fleet state."
    fi
  )
fi

# ------------------------------------------------------------------------------
# Snapshot Creation
# ------------------------------------------------------------------------------
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
SNAPSHOT_NAME="brainsos_memories_${TIMESTAMP}.tar.gz"
SNAPSHOT_PATH="${BACKUP_DIR}/${SNAPSHOT_NAME}"

if [ ! -d "${MEMORIES_DIR}" ]; then
  log_error "Memories directory does not exist: ${MEMORIES_DIR}"
  exit 1
fi

log_info "Creating snapshot of OKF memories from ${MEMORIES_DIR}..."

# When defaulting to ${DATA_ROOT}/agents, strictly include only index.md,
# */SOUL.md, */memories, and */subagents so workspace/ and apps/ are excluded (Rule 1).
# Use find -print0 into a Bash 3.2 array + tar -C (instead of BSD-only `tar --include`
# or unexpanded shell globs), with a Python tarfile fallback if no targets exist.
if [ "${EXPLICIT_MEMORIES_DIR}" = true ]; then
  tar -czf "${SNAPSHOT_PATH}" -C "${MEMORIES_DIR}" .
else
  _snapshot_targets=()
  while IFS= read -r -d '' _entry; do
    _snapshot_targets+=("${_entry#./}")
  done < <(
    cd "${MEMORIES_DIR}" && find . -mindepth 1 -maxdepth 2 \
      \( -path './index.md' -type f -o -path './*/SOUL.md' -type f -o -path './*/memories' -type d -o -path './*/subagents' -type d \) -print0
  )
  if [ "${#_snapshot_targets[@]}" -gt 0 ]; then
    tar -czf "${SNAPSHOT_PATH}" -C "${MEMORIES_DIR}" "${_snapshot_targets[@]}"
  else
    python3 -c 'import sys, tarfile; tarfile.open(sys.argv[1], "w:gz").close()' "${SNAPSHOT_PATH}"
  fi
fi

SNAPSHOT_SIZE=$(du -h "${SNAPSHOT_PATH}" | cut -f1)
log_success "Snapshot created: ${SNAPSHOT_NAME} (${SNAPSHOT_SIZE})"

# ------------------------------------------------------------------------------
# Snapshot Retention (Keep last 14 snapshots)
# ------------------------------------------------------------------------------
MAX_SNAPSHOTS=14
if declare -F brainsos_prune_retention >/dev/null 2>&1; then
  brainsos_prune_retention "${BACKUP_DIR}" "brainsos_memories_*.tar.gz" "${MAX_SNAPSHOTS}"
else
  TOTAL_SNAPSHOTS=$(find "${BACKUP_DIR}" -maxdepth 1 -name "brainsos_memories_*.tar.gz" -type f | wc -l | tr -d ' ')
  if [ "${TOTAL_SNAPSHOTS}" -gt "${MAX_SNAPSHOTS}" ]; then
    EXCESS=$((TOTAL_SNAPSHOTS - MAX_SNAPSHOTS))
    log_info "Pruning ${EXCESS} older snapshot(s) to maintain retention limit of ${MAX_SNAPSHOTS}..."
    find "${BACKUP_DIR}" -maxdepth 1 -name "brainsos_memories_*.tar.gz" -type f | sort | head -n "${EXCESS}" | while IFS= read -r old_snap; do
      [ -n "${old_snap}" ] || continue
      rm -f "${old_snap}"
    done
    log_success "Old snapshots pruned."
  fi
fi
