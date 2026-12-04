#!/usr/bin/env bash
# ==============================================================================
# scripts/rollback-cindypawford-com.sh
# Deterministic rollback tool for Cindy Pawford's production canvas
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
if [ -f "${REPO_ROOT}/scripts/lib/common.sh" ]; then
  # shellcheck source=../../lib/common.sh
  . "${REPO_ROOT}/scripts/lib/common.sh"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
fi
if [ ! -f "${REPO_ROOT}/config/default_settings/agents.yaml" ] && [ ! -d "${REPO_ROOT}/.git" ]; then
  REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
fi
ROOT_DIR="${REPO_ROOT}"
DATA_ROOT="${BRAINSOS_DATA_DIR:-${ROOT_DIR}/data}"

CINDY_ROOT="${DATA_ROOT}/agents/bawtford/apps/cindypawford"
if [ ! -d "${CINDY_ROOT}" ]; then
  if [ -d "${ROOT_DIR}/data/agents/bawtford/apps/cindypawford" ]; then
    CINDY_ROOT="${ROOT_DIR}/data/agents/bawtford/apps/cindypawford"
  elif [ -d "${DATA_ROOT}/agent_apps/cindypawford" ]; then
    CINDY_ROOT="${DATA_ROOT}/agent_apps/cindypawford"
  elif [ -d "${ROOT_DIR}/config/default_agents/bawtford/apps/cindypawford" ]; then
    CINDY_ROOT="${ROOT_DIR}/config/default_agents/bawtford/apps/cindypawford"
  fi
fi
SITE_DIR="${CINDY_ROOT}/site"

COMMIT_OR_TAG="HEAD~1"
DRY_RUN=false
POSITIONAL_SET=false

# Parse flags independently from positional ref so `--dry-run` works even when
# passed as `$1` (`./rollback-cindypawford-com.sh --dry-run`).
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      echo "Usage: $(basename "$0") [--dry-run] [COMMIT_OR_TAG]"
      exit 0
      ;;
    -*)
      echo "[ERROR] Unknown option: $1" >&2
      exit 1
      ;;
    *)
      if [ "${POSITIONAL_SET}" = false ]; then
        COMMIT_OR_TAG="$1"
        POSITIONAL_SET=true
      else
        echo "[ERROR] Unexpected extra argument: $1" >&2
        exit 1
      fi
      shift
      ;;
  esac
done

echo "=== [Cindy Pawford Deterministic Rollback Tool] ==="
echo "Target Site Dir: ${SITE_DIR}"
echo "Rollback Target: ${COMMIT_OR_TAG}"
echo "Dry Run: ${DRY_RUN}"

if [ ! -d "${SITE_DIR}/.git" ]; then
  echo "Error: ${SITE_DIR} is not a git repository."
  exit 1
fi

echo "--> Checking git log in site repository..."
(cd "${SITE_DIR}" && git log -n 3 --oneline)

if [ "${DRY_RUN}" = true ]; then
  echo "--> [DRY RUN] Would checkout ${COMMIT_OR_TAG} in ${SITE_DIR} and redeploy."
  exit 0
fi

echo "--> Reverting site canvas to: ${COMMIT_OR_TAG}..."
(cd "${SITE_DIR}" && git checkout "${COMMIT_OR_TAG}" -- index.html styles.css app.js 2>/dev/null || git checkout "${COMMIT_OR_TAG}")

echo "--> Re-deploying restored canvas via deploy-cindypawford-com.sh..."
"${SCRIPT_DIR}/deploy-cindypawford-com.sh"

echo "=== [Rollback Successfully Completed] ==="
