#!/usr/bin/env bash
# ==============================================================================
# scripts/apps/cindypawford/preview-cindy-sites.sh
# Start local preview server for all Cindy Pawford web surfaces
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${1:-8088}"

# `exec` replaces the shell process with Python so SIGINT/SIGTERM reaches the HTTP server directly
exec python3 "${SCRIPT_DIR}/preview-server.py" "${PORT}"
