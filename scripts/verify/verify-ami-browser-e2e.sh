#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Tier 3 Authenticated Browser E2E + Reboot Verification Wrapper
# Ticket #431
#
# Executes headless Chrome CDP sign-in via Authentik, verifies all 8 Portal tabs
# (Mail, LiteLLM, Langfuse, OpenBao, Egress, Editor, GitLeaf, Lens), checks
# OpenBao dark theme CSS & computed styles, simulates browser restart cookie
# persistence (days=7), and optionally reboots the EC2 instance + re-verifies.
#
# Usage:
#   ./scripts/verify/verify-ami-browser-e2e.sh (--url <https://...> | --instance-id <i-...>) [OPTIONS]
#
# Options:
#   --url URL               Target appliance URL
#   --instance-id ID        EC2 instance ID (required with --reboot)
#   --region REGION         AWS region (Default: us-east-1 or $AWS_REGION)
#   --username USER         Operator/superuser username (Default: admin)
#   --password PASS         Operator/superuser password (or BRAINSOS_VERIFY_PASSWORD)
#   --password-file FILE    Read password from file
#   --reboot                Reboot EC2 instance, verify SSM + OpenBao unsealed, re-run E2E
#   --chromium-bin PATH     Explicit Chrome/Chromium binary path
#   --screenshot-dir DIR    Save per-tab PNG screenshots
#   --timeout SEC           Per-stage timeout seconds (Default: 45)
#   --skip-restart-test     Skip browser restart persistent-cookie sub-test
#   --json                  Emit structured JSON summary to stdout
#   --dry-run               Validate args & browser discovery without network/EC2/browser launch
#   -h, --help              Show this help message
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export REPO_ROOT

JSON_OUTPUT=false

# Source shared AMI verification helpers (which also load scripts/lib/common.sh).
_AMI_COMMON="${SCRIPT_DIR}/helpers/ami_common.sh"
if [ -f "${_AMI_COMMON}" ]; then
  # shellcheck source=helpers/ami_common.sh
  source "${_AMI_COMMON}"
  PYTHON_BIN="$(ami_resolve_python_bin)"
else
  BLUE='\033[0;34m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
  log_info()    { if [ "${JSON_OUTPUT}" = true ]; then echo -e "${BLUE}[INFO]${NC} $*" >&2; else echo -e "${BLUE}[INFO]${NC} $*"; fi; }
  log_success() { if [ "${JSON_OUTPUT}" = true ]; then echo -e "${GREEN}[SUCCESS]${NC} $*" >&2; else echo -e "${GREEN}[SUCCESS]${NC} $*"; fi; }
  log_warn()    { if [ "${JSON_OUTPUT}" = true ]; then echo -e "${YELLOW}[WARN]${NC} $*" >&2; else echo -e "${YELLOW}[WARN]${NC} $*"; fi; }
  log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  ami_require_arg_value() {
    local flag="$1" val="${2:-}"
    if [ -z "${val}" ] || [[ "${val}" == --* ]]; then
      LAST_ERROR="Option ${flag} requires a value."
      log_error "${LAST_ERROR}"
      exit 1
    fi
  }
  if [ -x "${REPO_ROOT}/.venv/bin/python" ]; then PYTHON_BIN="${REPO_ROOT}/.venv/bin/python"; else PYTHON_BIN="$(command -v python3 || true)"; fi
fi

TARGET_URL=""
INSTANCE_ID=""
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
USERNAME="admin"
PASSWORD="${BRAINSOS_VERIFY_PASSWORD:-}"
PASSWORD_FILE=""
DO_REBOOT=false
CHROMIUM_BIN=""
SCREENSHOT_DIR=""
TIMEOUT="45"
SKIP_RESTART_TEST=false
DRY_RUN=false

usage() {
  cat <<EOF
brainsOS Tier 3 Authenticated Browser E2E + Reboot Verification

Usage:
  ./scripts/verify/verify-ami-browser-e2e.sh (--url <url> | --instance-id <id>) [OPTIONS]

Options:
  --url URL               Target appliance URL (https://...)
  --instance-id ID        EC2 instance ID (i-...)
  --region REGION         AWS Region (Default: ${AWS_REGION})
  --username USER         Operator username (Default: ${USERNAME})
  --password PASS         Operator password (or BRAINSOS_VERIFY_PASSWORD)
  --password-file FILE    Read password from file
  --reboot                Reboot EC2 instance and re-verify Portal + OpenBao unsealed
  --chromium-bin PATH     Override Chrome/Chromium binary path
  --screenshot-dir DIR    Save per-tab PNG screenshots
  --timeout SEC           Per-stage timeout seconds (Default: ${TIMEOUT})
  --skip-restart-test     Skip browser restart cookie persistence check
  --json                  Emit structured JSON summary to stdout
  --dry-run               Validate arguments without network/EC2/browser launch
  -h, --help              Show this help message
EOF
}

WORK_DIR=""
EMITTED_JSON=false
LAST_ERROR=""

fail_with() {
  LAST_ERROR="$1"
  log_error "${LAST_ERROR}"
  exit 1
}

cleanup() {
  local rc=$?
  if [ -n "${WORK_DIR}" ]; then
    rm -rf "${WORK_DIR}" >/dev/null 2>&1 || true
  fi
  # Ensure callers using --json always receive a machine-readable JSON failure
  # envelope on stdout if CLI validation, dry-run, or any live stage aborts early.
  if [ "${rc}" -ne 0 ] && [ "${JSON_OUTPUT}" = true ] && [ "${EMITTED_JSON}" = false ]; then
    local err_msg="${LAST_ERROR:-Tier 3 browser E2E verification failed (exit=${rc})}"
    if [ -n "${PYTHON_BIN}" ]; then
      INSTANCE_ID="${INSTANCE_ID}" \
      AWS_REGION="${AWS_REGION}" \
      LAST_ERROR="${err_msg}" \
      "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({
    "tier": "tier3-browser-e2e",
    "instance_id": os.environ["INSTANCE_ID"] or None,
    "region": os.environ["AWS_REGION"],
    "passed": False,
    "error": os.environ["LAST_ERROR"],
}, indent=2))
PYEOF
    else
      local safe_inst="null"
      if [ -n "${INSTANCE_ID}" ]; then
        safe_inst="${INSTANCE_ID//\\/\\\\}"
        safe_inst="\"${safe_inst//\"/\\\"}\""
      fi
      local safe_region="${AWS_REGION//\\/\\\\}"
      safe_region="${safe_region//\"/\\\"}"
      local safe_err="${err_msg//\\/\\\\}"
      safe_err="${safe_err//\"/\\\"}"
      printf '{"tier":"tier3-browser-e2e","instance_id":%s,"region":"%s","passed":false,"error":"%s"}\n' \
        "${safe_inst}" "${safe_region}" "${safe_err}"
    fi
  fi
}
trap cleanup EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    --url)               ami_require_arg_value "$1" "${2:-}"; TARGET_URL="$2"; shift 2 ;;
    --instance-id)       ami_require_arg_value "$1" "${2:-}"; INSTANCE_ID="$2"; shift 2 ;;
    --region)            ami_require_arg_value "$1" "${2:-}"; AWS_REGION="$2"; shift 2 ;;
    --username)          ami_require_arg_value "$1" "${2:-}"; USERNAME="$2"; shift 2 ;;
    --password)          ami_require_arg_value "$1" "${2:-}"; PASSWORD="$2"; shift 2 ;;
    --password-file)     ami_require_arg_value "$1" "${2:-}"; PASSWORD_FILE="$2"; shift 2 ;;
    --reboot)            DO_REBOOT=true; shift ;;
    --chromium-bin)      ami_require_arg_value "$1" "${2:-}"; CHROMIUM_BIN="$2"; shift 2 ;;
    --screenshot-dir)    ami_require_arg_value "$1" "${2:-}"; SCREENSHOT_DIR="$2"; shift 2 ;;
    --timeout)           ami_require_arg_value "$1" "${2:-}"; TIMEOUT="$2"; shift 2 ;;
    --skip-restart-test) SKIP_RESTART_TEST=true; shift ;;
    --json)              JSON_OUTPUT=true; shift ;;
    --dry-run)           DRY_RUN=true; shift ;;
    -h|--help)           usage; exit 0 ;;
    *)                   LAST_ERROR="Unknown option: $1"; log_error "${LAST_ERROR}"; usage >&2; exit 1 ;;
  esac
done

if [ -z "${PYTHON_BIN}" ]; then
  fail_with "python3 is required."
fi

TIMEOUT_ERR="$("${PYTHON_BIN}" - "${TIMEOUT}" <<'PYEOF'
import math, sys
raw = sys.argv[1]
try:
    val = float(raw)
    if not (math.isfinite(val) and val > 0.0):
        print(f"--timeout must be > 0 (got {raw})")
        sys.exit(1)
except ValueError:
    print(f"invalid --timeout value: {raw}")
    sys.exit(1)
PYEOF
)" || fail_with "${TIMEOUT_ERR:-invalid --timeout value: ${TIMEOUT}}"

if [ -z "${TARGET_URL}" ] && [ -z "${INSTANCE_ID}" ]; then
  LAST_ERROR="Either --url <https://...> or --instance-id <i-...> is required."
  log_error "${LAST_ERROR}"
  usage >&2
  exit 1
fi

if [ -n "${TARGET_URL}" ] && [[ ! "${TARGET_URL}" =~ ^https?:// ]]; then
  fail_with "Invalid --url: ${TARGET_URL} (must start with http:// or https://)"
fi

if [ -n "${INSTANCE_ID}" ] && [[ ! "${INSTANCE_ID}" =~ ^i-[0-9a-f]{8,17}$ ]]; then
  fail_with "Invalid --instance-id: ${INSTANCE_ID} (expected ^i-[0-9a-f]{8,17}$)"
fi

if [ "${DO_REBOOT}" = true ] && [ -z "${INSTANCE_ID}" ]; then
  fail_with "--reboot requires --instance-id <i-...>."
fi

if [ "${DRY_RUN}" = true ]; then
  DRY_ARGS=(
    "${PYTHON_BIN}" "${SCRIPT_DIR}/helpers/browser_e2e.py"
    --dry-run
    --url "${TARGET_URL:-https://${INSTANCE_ID}.example.invalid}"
    --username "${USERNAME}"
    --timeout "${TIMEOUT}"
  )
  if [ -n "${CHROMIUM_BIN}" ]; then
    DRY_ARGS+=(--chromium-bin "${CHROMIUM_BIN}")
  fi
  if [ "${SKIP_RESTART_TEST}" = true ]; then
    DRY_ARGS+=(--skip-restart-test)
  fi

  # Capture DRY_RC explicitly under `set -e` so invalid --chromium-bin still
  # forwards browser_e2e.py's structured JSON error to stdout when --json is set.
  DRY_RC=0
  HELPER_JSON="$("${DRY_ARGS[@]}" --json)" || DRY_RC=$?
  if [ "${DRY_RC}" -ne 0 ]; then
    if [ "${JSON_OUTPUT}" = true ] && [ -n "${HELPER_JSON}" ]; then
      EMITTED_JSON=true
      printf '%s\n' "${HELPER_JSON}"
    else
      LAST_ERROR="Tier 3 browser E2E dry-run failed (exit=${DRY_RC})"
    fi
    exit "${DRY_RC}"
  fi
  if [ "${JSON_OUTPUT}" = true ]; then
    EMITTED_JSON=true
    HELPER_JSON="${HELPER_JSON}" \
    INSTANCE_ID="${INSTANCE_ID}" \
    AWS_REGION="${AWS_REGION}" \
    DO_REBOOT="${DO_REBOOT}" \
    "${PYTHON_BIN}" - <<'PYEOF'
import json, os
data = json.loads(os.environ["HELPER_JSON"])
data["instance_id"] = os.environ["INSTANCE_ID"] or None
data["region"] = os.environ["AWS_REGION"]
data["reboot"] = os.environ["DO_REBOOT"] == "true"
print(json.dumps(data, indent=2))
PYEOF
  else
    log_info "[DRY-RUN] Tier 3 browser E2E plan validated (url=${TARGET_URL:-derived}, instance=${INSTANCE_ID:-none}, reboot=${DO_REBOOT})."
    log_success "[DRY-RUN] Tier 3 browser E2E dry-run passed."
  fi
  exit 0
fi


# Live validation preconditions
if [ -n "${PASSWORD_FILE}" ]; then
  if [ ! -f "${PASSWORD_FILE}" ]; then
    fail_with "Password file not found: ${PASSWORD_FILE}"
  fi
  PASSWORD="$(tr -d '\r\n' < "${PASSWORD_FILE}")"
fi

if [ -z "${PASSWORD}" ]; then
  fail_with "Password required via --password, --password-file, or BRAINSOS_VERIFY_PASSWORD."
fi

if [ -z "${CHROMIUM_BIN}" ]; then
  CHROMIUM_BIN="$("${PYTHON_BIN}" "${SCRIPT_DIR}/helpers/browser_e2e.py" --check-browser 2>/dev/null || true)"
elif [ -z "${BRAINSOS_TEST_BROWSER_RUNNER:-}" ] && { [ ! -f "${CHROMIUM_BIN}" ] || [ ! -x "${CHROMIUM_BIN}" ]; }; then
  fail_with "Explicit --chromium-bin does not exist or is not executable: ${CHROMIUM_BIN}"
fi
if [ -z "${CHROMIUM_BIN}" ] && [ -z "${BRAINSOS_TEST_BROWSER_RUNNER:-}" ]; then
  fail_with "Chrome/Chromium binary not found; install google-chrome or pass --chromium-bin."
fi

if [ -z "${TARGET_URL}" ] && [ -n "${INSTANCE_ID}" ]; then
  PUBLIC_DNS="$(aws ec2 describe-instances --region "${AWS_REGION}" --instance-ids "${INSTANCE_ID}" \
    --query 'Reservations[0].Instances[0].PublicDnsName' --output text)"
  if [ -z "${PUBLIC_DNS}" ] || [ "${PUBLIC_DNS}" = "None" ]; then
    fail_with "Could not resolve PublicDnsName for ${INSTANCE_ID}."
  fi
  TARGET_URL="https://${PUBLIC_DNS}"
fi

WORK_DIR="$(mktemp -d)"

PASS_FILE="${WORK_DIR}/pass.secret"
printf '%s' "${PASSWORD}" > "${PASS_FILE}"
chmod 600 "${PASS_FILE}"

run_browser_pass() {
  local pass_name="$1"
  local out_file="$2"
  local runner_bin="${BRAINSOS_TEST_BROWSER_RUNNER:-}"
  local cmd=()
  if [ -n "${runner_bin}" ]; then
    cmd=("${runner_bin}")
  else
    cmd=("${PYTHON_BIN}" "${SCRIPT_DIR}/helpers/browser_e2e.py")
  fi
  cmd+=(
    --url "${TARGET_URL}"
    --username "${USERNAME}"
    --password-file "${PASS_FILE}"
    --timeout "${TIMEOUT}"
    --json
  )
  if [ -n "${CHROMIUM_BIN}" ]; then
    cmd+=(--chromium-bin "${CHROMIUM_BIN}")
  fi
  if [ -n "${SCREENSHOT_DIR}" ]; then
    cmd+=(--screenshot-dir "${SCREENSHOT_DIR}/${pass_name}")
  fi
  if [ "${SKIP_RESTART_TEST}" = true ]; then
    cmd+=(--skip-restart-test)
  fi

  log_info "Executing Tier 3 browser E2E (${pass_name}) against ${TARGET_URL}..."
  if ! "${cmd[@]}" > "${out_file}"; then
    LAST_ERROR="Tier 3 browser E2E (${pass_name}) failed"
    log_error "${LAST_ERROR}:"
    cat "${out_file}" >&2 || true
    return 1
  fi
  log_success "Tier 3 browser E2E (${pass_name}) passed!"
}

run_ssm_command() {
  local script_b64="$1"
  ami_ssm_send_and_wait "${AWS_REGION}" "${INSTANCE_ID}" "${PYTHON_BIN}" "${script_b64}" 90 "pipe" \
    '[StandardOutputContent,StandardErrorContent]'
  if [ "${AMI_SSM_STATUS}" != "Success" ]; then
    LAST_ERROR="SSM command failed on ${INSTANCE_ID} (status=${AMI_SSM_STATUS})"
    log_error "${LAST_ERROR}:"
    printf '%s\n' "${AMI_SSM_OUTPUT}" >&2
    return 1
  fi
  printf '%s\n' "${AMI_SSM_OUTPUT}"
}

PASS1_JSON="${WORK_DIR}/pass1.json"
run_browser_pass "initial" "${PASS1_JSON}"

REBOOT_JSON="null"
PASS2_JSON=""

if [ "${DO_REBOOT}" = true ]; then
  log_info "Recording pre-reboot boot timestamp on ${INSTANCE_ID} via SSM..."
  PRE_B64="$(ami_b64_encode_str 'uptime -s')"
  PRE_UPTIME="$(run_ssm_command "${PRE_B64}" | head -n 1 | tr -d '\r')"

  log_info "Rebooting EC2 instance ${INSTANCE_ID} in ${AWS_REGION}..."
  aws ec2 reboot-instances --region "${AWS_REGION}" --instance-ids "${INSTANCE_ID}" >/dev/null
  sleep 15

  log_info "Waiting for instance-status-ok on ${INSTANCE_ID}..."
  aws ec2 wait instance-status-ok --region "${AWS_REGION}" --instance-ids "${INSTANCE_ID}"

  log_info "Waiting for SSM PingStatus == Online on ${INSTANCE_ID}..."
  SSM_ONLINE=false
  for _ in $(seq 1 60); do
    if ami_ssm_is_online "${AWS_REGION}" "${INSTANCE_ID}"; then
      SSM_ONLINE=true
      break
    fi
    sleep 5
  done
  if [ "${SSM_ONLINE}" != true ]; then
    fail_with "SSM did not return Online after reboot of ${INSTANCE_ID}."
  fi

  log_info "Waiting for HTTPS readiness at ${TARGET_URL}/..."
  HTTPS_READY=false
  for _ in $(seq 1 90); do
    CODE="$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 5 "${TARGET_URL}/" 2>/dev/null || true)"
    if [ "${CODE}" = "200" ] || [ "${CODE}" = "302" ]; then
      HTTPS_READY=true
      break
    fi
    sleep 4
  done
  if [ "${HTTPS_READY}" != true ]; then
    fail_with "HTTPS endpoint ${TARGET_URL}/ did not recover after reboot."
  fi

  POST_REBOOT_SCRIPT="${WORK_DIR}/post_reboot.sh"
  # Self-contained remote check executed via SSM after reboot (no local helpers available).
  cat > "${POST_REBOOT_SCRIPT}" <<'SSM_EOF'
#!/usr/bin/env bash
set -euo pipefail
for _ in $(seq 1 120); do
  systemctl is-active --quiet brainsos.service && break
  sleep 5
done
systemctl is-active --quiet brainsos.service
uptime -s
python3 - <<'PYEOF'
import json, subprocess
ps = subprocess.run(
    ["docker", "ps", "-a", "--format", "{{.Names}}\t{{.State}}\t{{.Status}}"],
    capture_output=True, text=True, check=True,
)
bad = []
for line in ps.stdout.splitlines():
    if not line.strip():
        continue
    parts = line.split("\t", 2)
    if len(parts) < 3:
        bad.append(f"malformed ps line: {line!r}")
        continue
    name, state, status = parts
    if not name.startswith("brainsos-"):
        continue
    if state.lower() != "running" or "unhealthy" in status.lower():
        bad.append(line)
assert not bad, f"Unhealthy/non-running containers after reboot: {bad}"

bao_raw = subprocess.run(
    [
        "docker", "exec", "brainsos-control-secrets", "sh", "-c",
        "BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt bao status -format=json",
    ],
    capture_output=True, text=True, check=True,
).stdout
bao = json.loads(bao_raw)
assert bao.get("initialized") is True and bao.get("sealed") is False, f"OpenBao sealed/uninitialized after reboot: {bao}"
print("POST_REBOOT_SSM_OK")
PYEOF
SSM_EOF
  POST_B64="$(ami_b64_encode_file "${POST_REBOOT_SCRIPT}")"
  POST_OUT="$(run_ssm_command "${POST_B64}")"
  if ! printf '%s\n' "${POST_OUT}" | grep -q "POST_REBOOT_SSM_OK"; then
    fail_with "Post-reboot SSM verification failed."
  fi
  POST_UPTIME="$(printf '%s\n' "${POST_OUT}" | head -n 1 | tr -d '\r')"
  if [ -n "${PRE_UPTIME}" ] && [ "${PRE_UPTIME}" = "${POST_UPTIME}" ]; then
    fail_with "uptime -s did not advance across reboot (${PRE_UPTIME})."
  fi
  log_success "Post-reboot SSM verification passed (containers healthy, OpenBao unsealed, uptime ${PRE_UPTIME} -> ${POST_UPTIME})."

  PASS2_JSON="${WORK_DIR}/pass2.json"
  run_browser_pass "post-reboot" "${PASS2_JSON}"
  REBOOT_JSON="$(PRE_UPTIME="${PRE_UPTIME}" POST_UPTIME="${POST_UPTIME}" "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({
    "rebooted": True,
    "pre_uptime": os.environ["PRE_UPTIME"],
    "post_uptime": os.environ["POST_UPTIME"],
    "ssm_ok": True,
}))
PYEOF
)"
fi

if [ "${JSON_OUTPUT}" = true ]; then
  EMITTED_JSON=true
  PASS1_JSON="${PASS1_JSON}" \
  PASS2_JSON="${PASS2_JSON}" \
  REBOOT_JSON="${REBOOT_JSON}" \
  INSTANCE_ID="${INSTANCE_ID}" \
  AWS_REGION="${AWS_REGION}" \
  "${PYTHON_BIN}" - <<'PYEOF'
import json, os
with open(os.environ["PASS1_JSON"], encoding="utf-8") as fh:
    p1 = json.load(fh)
p2_path = os.environ.get("PASS2_JSON", "")
p2 = None
if p2_path and os.path.isfile(p2_path):
    with open(p2_path, encoding="utf-8") as fh:
        p2 = json.load(fh)
reb = json.loads(os.environ.get("REBOOT_JSON", "null"))
passed = bool(p1.get("passed")) and (p2 is None or bool(p2.get("passed")))
out = {
    "tier": "tier3-browser-e2e",
    "instance_id": os.environ["INSTANCE_ID"] or None,
    "region": os.environ["AWS_REGION"],
    "initial_pass": p1,
    "reboot": reb,
    "post_reboot_pass": p2,
    "passed": passed,
}
print(json.dumps(out, indent=2))
PYEOF
else
  log_success "Tier 3 Authenticated Browser E2E verification PASSED for ${TARGET_URL}!"
fi
