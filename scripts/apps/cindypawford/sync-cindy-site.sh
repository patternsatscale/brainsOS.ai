#!/usr/bin/env bash
# ==============================================================================
# scripts/apps/cindypawford/sync-cindy-site.sh
# Synchronizes Cindy Pawford site canvas with upstream CindyPawford-Online repo
# and injects the latest master platform shell and runtime configuration.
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

DATA_ROOT="${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}"

CINDY_ROOT="${DATA_ROOT}/agents/bawtford/apps/cindypawford"
if [ ! -d "${CINDY_ROOT}" ]; then
  if [ -d "${REPO_ROOT}/data/agents/bawtford/apps/cindypawford" ]; then
    CINDY_ROOT="${REPO_ROOT}/data/agents/bawtford/apps/cindypawford"
  elif [ -d "${DATA_ROOT}/agent_apps/cindypawford" ]; then
    CINDY_ROOT="${DATA_ROOT}/agent_apps/cindypawford"
  elif [ -d "${REPO_ROOT}/config/default_agents/bawtford/apps/cindypawford" ]; then
    CINDY_ROOT="${REPO_ROOT}/config/default_agents/bawtford/apps/cindypawford"
  fi
fi

SITE_DIR="${CINDY_ROOT}/site"

echo "=== [Cindy Pawford Canvas Synchronization] ==="
echo "Repo Root: ${REPO_ROOT}"
echo "Site Dir:  ${SITE_DIR}"

# 1. Clone or Pull Latest from CindyPawford-Online
if [ ! -d "${SITE_DIR}/.git" ]; then
  echo "--> Cloning patternsatscale/CindyPawford-Online into ${SITE_DIR}..."
  mkdir -p "${SITE_DIR}"
  git clone https://github.com/patternsatscale/CindyPawford-Online.git "${SITE_DIR}"
else
  if git -C "${SITE_DIR}" diff --quiet 2>/dev/null && git -C "${SITE_DIR}" diff --cached --quiet 2>/dev/null; then
    echo "--> Pulling latest canvas from patternsatscale/CindyPawford-Online..."
    git -C "${SITE_DIR}" pull origin main --rebase 2>/dev/null || true
  else
    echo "--> Canvas has local modifications; using active working tree state."
  fi
fi

# 2. Validate Site Syntax
if [ -f "${SITE_DIR}/app.js" ]; then
  echo "--> Validating app.js syntax..."
  node -c "${SITE_DIR}/app.js"
fi

echo "=== [Canvas Synchronization Successfully Completed] ==="
