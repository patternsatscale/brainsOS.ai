#!/usr/bin/env bash
# Regular-file wrapper (no symlinks per Rule 8) delegating EBS volume release via `exec`.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
exec "${REPO_ROOT}/packages/brainsOS-appliance/scripts/release-user-volume.sh" "$@"
