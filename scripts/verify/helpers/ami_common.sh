# ==============================================================================
# brainsOS: Shared Helper Library for Tier 2-4 AMI Verification Scripts
#
# Regular file (mode 0644, zero symlinks per AGENTS.md Rule 8) compatible with
# both macOS Bash 3.2 and Ubuntu/DGX OS Bash 5.x.
#
# Note: Remote SSM payloads (<<'SSM_EOF', <<'PROBE_EOF') run on the target EC2
# instance where local repository helpers do not exist; those remote heredocs
# must remain 100% self-contained and must NOT source this file.
# ==============================================================================

# Double-source guard so sourcing ami_common.sh multiple times stays idempotent.
[ -n "${_BRAINSOS_AMI_COMMON_LOADED:-}" ] && return 0
_BRAINSOS_AMI_COMMON_LOADED=1

# Resolve REPO_ROOT if the caller has not already initialized it.
if [ -z "${REPO_ROOT:-}" ]; then
  _AMI_HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  REPO_ROOT="$(cd "${_AMI_HELPER_DIR}/../../.." && pwd)"
  export REPO_ROOT
fi

# Source the shared repository Bash library when present; fall back inline so
# standalone test fixtures remain self-contained.
_AMI_COMMON_LIB="${REPO_ROOT}/scripts/lib/common.sh"
if [ -f "${_AMI_COMMON_LIB}" ]; then
  # shellcheck source=../../lib/common.sh
  source "${_AMI_COMMON_LIB}"
else
  GREEN='\033[0;32m'
  BLUE='\033[0;34m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  NC='\033[0m'
  log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  # Mirror scripts/lib/common.sh so partial-tree copies (helpers/ami_common.sh
  # without scripts/lib/common.sh) still provide brainsos_load_env for --local.
  brainsos_load_env() {
    local env_file="${1:?brainsos_load_env requires env_file}"
    if [ -f "${env_file}" ]; then
      set -a
      # shellcheck disable=SC1090
      . "${env_file}"
      set +a
    fi
  }
fi

# Resolve the preferred Python interpreter (.venv first, then system python3).
ami_resolve_python_bin() {
  if [ -x "${REPO_ROOT}/.venv/bin/python" ]; then
    printf '%s\n' "${REPO_ROOT}/.venv/bin/python"
  else
    command -v python3 || true
  fi
}

# Why: When --json is active, stdout is reserved exclusively for a single
# machine-readable JSON document. Routing informational/success/warning logs to
# stderr (>&2) keeps JSON consumers (jq, pytest, CI) from choking on ANSI text.
JSON_OUTPUT="${JSON_OUTPUT:-false}"
log_info() {
  if [ "${JSON_OUTPUT}" = true ]; then
    echo -e "${BLUE}[INFO]${NC} $*" >&2
  else
    echo -e "${BLUE}[INFO]${NC} $*"
  fi
}
log_success() {
  if [ "${JSON_OUTPUT}" = true ]; then
    echo -e "${GREEN}[SUCCESS]${NC} $*" >&2
  else
    echo -e "${GREEN}[SUCCESS]${NC} $*"
  fi
}
log_warn() {
  if [ "${JSON_OUTPUT}" = true ]; then
    echo -e "${YELLOW}[WARN]${NC} $*" >&2
  else
    echo -e "${YELLOW}[WARN]${NC} $*"
  fi
}

# Validate that a CLI option requiring an argument actually received a value
# and did not accidentally swallow the next `--flag`.
ami_require_arg_value() {
  local flag="$1"
  local val="${2:-}"
  if [ -z "${val}" ] || [[ "${val}" == --* ]]; then
    LAST_ERROR="Option ${flag} requires a value."
    log_error "${LAST_ERROR}"
    exit 1
  fi
}

# Portable Base64 encoder across GNU coreutils (`base64 -w0`) and BSD/macOS
# (`base64` wraps lines at 76 chars by default, so strip newlines via `tr`).
ami_b64_encode_file() {
  local file_path="$1"
  base64 -w0 "${file_path}" 2>/dev/null || base64 "${file_path}" | tr -d '\n'
}

ami_b64_encode_str() {
  local raw_str="$1"
  printf '%s\n' "${raw_str}" | base64 -w0 2>/dev/null || printf '%s\n' "${raw_str}" | base64 | tr -d '\n'
}

# Verify that the AWS Systems Manager (SSM) agent on an EC2 instance is Online.
# Why: We never open SSH port 22 or bake SSH keys into AMIs; SSM Run-Command
# executes over the outbound IAM-authenticated agent channel with full audit logs.
ami_ssm_is_online() {
  local region="$1"
  local instance_id="$2"
  aws ssm describe-instance-information --region "${region}" \
    --filters "Key=InstanceIds,Values=${instance_id}" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null | grep -q "Online"
}

# Execute a base64-encoded shell payload on an EC2 instance via AWS SSM
# Run-Command, poll until completion, and populate AMI_SSM_STATUS / AMI_SSM_OUTPUT.
# Mechanism:
#   - Base64-encoding the payload before JSON wrapping prevents nested-quote
#     escaping bugs across Bash -> JSON -> AWS SSM -> remote `sudo bash`.
#   - `shlex.quote` safely escapes positional args when `args_mode == "args"`.
#   - Callers inspect AMI_SSM_STATUS and AMI_SSM_OUTPUT directly so partial check
#     markers can still be recorded even when the remote script exits non-zero.
AMI_SSM_STATUS=""
AMI_SSM_OUTPUT=""
ami_ssm_send_and_wait() {
  local region="$1"
  local instance_id="$2"
  local python_bin="$3"
  local b64_payload="$4"
  local max_polls="${5:-90}"
  local args_mode="${6:-pipe}"
  local query_fields="${7:-[StandardOutputContent,StandardErrorContent]}"
  shift 7 || true

  local params
  params="$(
    AMI_B64="${b64_payload}" \
    AMI_ARGS_MODE="${args_mode}" \
    "${python_bin}" - "$@" <<'PYEOF'
import json, os, shlex, sys

b64_val = os.environ["AMI_B64"]
mode = os.environ["AMI_ARGS_MODE"]
if mode == "args":
    quoted_args = " ".join(shlex.quote(arg) for arg in sys.argv[1:])
    cmd = f"echo {shlex.quote(b64_val)} | base64 -d | sudo bash -s -- {quoted_args}"
else:
    cmd = f"echo {shlex.quote(b64_val)} | base64 -d | sudo bash"
print(json.dumps({"commands": [cmd]}))
PYEOF
  )"

  local cmd_id
  cmd_id="$(aws ssm send-command --region "${region}" \
    --instance-ids "${instance_id}" \
    --document-name "AWS-RunShellScript" \
    --parameters "${params}" \
    --query 'Command.CommandId' --output text)"

  local status="InProgress"
  local _
  for _ in $(seq 1 "${max_polls}"); do
    status="$(aws ssm get-command-invocation --region "${region}" \
      --command-id "${cmd_id}" --instance-id "${instance_id}" \
      --query 'Status' --output text 2>/dev/null || echo "InProgress")"
    case "${status}" in
      Success|Failed|Cancelled|TimedOut) break ;;
    esac
    sleep 3
  done

  AMI_SSM_STATUS="${status}"
  AMI_SSM_OUTPUT="$(aws ssm get-command-invocation --region "${region}" \
    --command-id "${cmd_id}" --instance-id "${instance_id}" \
    --query "${query_fields}" --output text 2>/dev/null || true)"
}
