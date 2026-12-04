#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Tier 2 Automated Cold-Boot & First-Boot Wizard AMI Verification Suite
# Ticket #431 (extending #320, #421)
#
# Boots a clean EC2 ARM64 instance from a candidate AMI (or inspects an existing
# instance via --existing-instance), verifies pre-wizard 503->200/302 (zero 404),
# bare-IP 302 redirect, drives the First-Boot Wizard API to completion, verifies
# external Authentik SSO redirect, and runs a comprehensive SSM subsystem audit.
#
# Usage:
#   ./scripts/verify/verify-ami-coldboot.sh --ami <ami-id> [OPTIONS]
#   ./scripts/verify/verify-ami-coldboot.sh --existing-instance <i-id> [OPTIONS]
#
# Options:
#   --ami AMI_ID                   Target AMI ID to boot and verify
#   --existing-instance INST_ID    Inspect an existing EC2 instance instead of launching
#   --region REGION                AWS Region (Default: us-east-1 or $AWS_REGION)
#   --instance-type TYPE           EC2 instance type (Default: c7g.xlarge)
#   --domain FQDN                  Local appliance domain (Default: <user>.aws.cloud.brainsos.ai)
#   --local-domain FQDN            Alias for --domain
#   --unit-name NAME               Appliance unit name (Default: Coldboot Verify Box)
#   --tls-mode MODE                TLS mode: internal | acme | route53 (Default: internal)
#   --superuser-username USER      Operator username (Default: verifyops; never admin/akadmin)
#   --superuser-password PASS      Operator password (Default: auto-generated; never logged)
#   --skip-wizard                  Skip First-Boot Wizard API flow (debug/pre-configured)
#   --keep-instance                Leave newly launched verification instance running after pass
#   --json                         Emit structured JSON report to stdout (logs go to stderr)
#   --dry-run                      Validate arguments & print plan without AWS calls
#   -h, --help                     Show this help message
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
export REPO_ROOT

JSON_OUTPUT=false

# Source shared AMI verification helpers (which also load scripts/lib/common.sh).
# Why: Centralizing logging, argument checks, Base64 portability, and SSM
# polling keeps Tier 2-4 wrappers DRY while keeping remote <<'SSM_EOF' payloads
# 100% self-contained on the target EC2 host.
_AMI_COMMON="${SCRIPT_DIR}/helpers/ami_common.sh"
if [ -f "${_AMI_COMMON}" ]; then
  # shellcheck source=helpers/ami_common.sh
  source "${_AMI_COMMON}"
  PYTHON_BIN="$(ami_resolve_python_bin)"
else
  GREEN='\033[0;32m'; BLUE='\033[0;34m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
  log_info()    { if [ "${JSON_OUTPUT}" = true ]; then echo -e "${BLUE}[INFO]${NC} $*" >&2; else echo -e "${BLUE}[INFO]${NC} $*"; fi; }
  log_success() { if [ "${JSON_OUTPUT}" = true ]; then echo -e "${GREEN}[SUCCESS]${NC} $*" >&2; else echo -e "${GREEN}[SUCCESS]${NC} $*"; fi; }
  log_warn()    { if [ "${JSON_OUTPUT}" = true ]; then echo -e "${YELLOW}[WARN]${NC} $*" >&2; else echo -e "${YELLOW}[WARN]${NC} $*"; fi; }
  log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  ami_require_arg_value() {
    local flag="$1" val="${2:-}"
    if [ -z "${val}" ] || [[ "${val}" == --* ]]; then log_error "Option ${flag} requires a value."; exit 1; fi
  }
  if [ -x "${REPO_ROOT}/.venv/bin/python" ]; then PYTHON_BIN="${REPO_ROOT}/.venv/bin/python"; else PYTHON_BIN="$(command -v python3 || true)"; fi
fi

AMI_ID=""
EXISTING_INSTANCE=""
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
INSTANCE_TYPE="c7g.xlarge"
SUPERUSER_USERNAME="verifyops"
SUPERUSER_PASSWORD="${BRAINSOS_VERIFY_PASSWORD:-}"
LOCAL_DOMAIN=""
UNIT_NAME="Coldboot Verify Box"
TLS_MODE="internal"
SKIP_WIZARD=false
KEEP_INSTANCE=false
DRY_RUN=false
IAM_PROFILE="${BRAINSOS_IAM_PROFILE:-brainsos-appliance}"

usage() {
  cat <<EOF
brainsOS Tier 2 Automated Cold-Boot & First-Boot Wizard AMI Verification Suite

Usage:
  ./scripts/verify/verify-ami-coldboot.sh --ami <ami-id> [OPTIONS]
  ./scripts/verify/verify-ami-coldboot.sh --existing-instance <i-id> [OPTIONS]

Options:
  --ami AMI_ID                   Target AMI ID to boot and verify
  --existing-instance INST_ID    Inspect an existing EC2 instance instead of launching
  --region REGION                AWS Region (Default: ${AWS_REGION})
  --instance-type TYPE           EC2 instance type (Default: ${INSTANCE_TYPE})
  --domain FQDN                  Local appliance domain (Default: <user>.aws.cloud.brainsos.ai)
  --local-domain FQDN            Alias for --domain
  --unit-name NAME               Appliance unit name (Default: ${UNIT_NAME})
  --tls-mode MODE                TLS mode: internal | acme | route53 (Default: ${TLS_MODE})
  --superuser-username USER      Operator username (Default: ${SUPERUSER_USERNAME})
  --superuser-password PASS      Operator password (Default: auto-generated; never printed)
  --skip-wizard                  Skip First-Boot Wizard execution
  --keep-instance                Leave newly launched verification instance running after pass
  --json                         Emit structured JSON summary to stdout
  --dry-run                      Validate arguments without launching EC2 resources
  -h, --help                     Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --ami)                 ami_require_arg_value "$1" "${2:-}"; AMI_ID="$2"; shift 2 ;;
    --existing-instance)   ami_require_arg_value "$1" "${2:-}"; EXISTING_INSTANCE="$2"; shift 2 ;;
    --region)              ami_require_arg_value "$1" "${2:-}"; AWS_REGION="$2"; shift 2 ;;
    --instance-type)       ami_require_arg_value "$1" "${2:-}"; INSTANCE_TYPE="$2"; shift 2 ;;
    --domain|--local-domain) ami_require_arg_value "$1" "${2:-}"; LOCAL_DOMAIN="$2"; shift 2 ;;
    --unit-name)           ami_require_arg_value "$1" "${2:-}"; UNIT_NAME="$2"; shift 2 ;;
    --tls-mode)            ami_require_arg_value "$1" "${2:-}"; TLS_MODE="$2"; shift 2 ;;
    --superuser-username)  ami_require_arg_value "$1" "${2:-}"; SUPERUSER_USERNAME="$2"; shift 2 ;;
    --superuser-password)  ami_require_arg_value "$1" "${2:-}"; SUPERUSER_PASSWORD="$2"; shift 2 ;;
    --skip-wizard)         SKIP_WIZARD=true; shift ;;
    --keep-instance)       KEEP_INSTANCE=true; shift ;;
    --json)                JSON_OUTPUT=true; shift ;;
    --dry-run)             DRY_RUN=true; shift ;;
    -h|--help)             usage; exit 0 ;;
    *)                     log_error "Unknown option: $1"; usage >&2; exit 1 ;;
  esac
done

if [ -z "${PYTHON_BIN}" ]; then
  log_error "python3 is required for Tier 2 cold-boot verification."
  exit 1
fi

if [ -z "${AMI_ID}" ] && [ -z "${EXISTING_INSTANCE}" ]; then
  log_error "Either --ami <ami-id> or --existing-instance <i-id> is required."
  usage >&2
  exit 1
fi

if [ -n "${AMI_ID}" ] && [[ ! "${AMI_ID}" =~ ^ami-[0-9a-f]{8,17}$ ]]; then
  log_error "Invalid --ami format: ${AMI_ID} (expected ^ami-[0-9a-f]{8,17}$)"
  exit 1
fi

if [ -n "${EXISTING_INSTANCE}" ] && [[ ! "${EXISTING_INSTANCE}" =~ ^i-[0-9a-f]{8,17}$ ]]; then
  log_error "Invalid --existing-instance format: ${EXISTING_INSTANCE} (expected ^i-[0-9a-f]{8,17}$)"
  exit 1
fi

if [[ ! "${SUPERUSER_USERNAME}" =~ ^[a-zA-Z0-9._-]{2,64}$ ]]; then
  log_error "Invalid --superuser-username: ${SUPERUSER_USERNAME}"
  exit 1
fi

LOWER_USER="$(printf '%s' "${SUPERUSER_USERNAME}" | tr '[:upper:]' '[:lower:]')"
if [ "${LOWER_USER}" = "admin" ] || [ "${LOWER_USER}" = "akadmin" ]; then
  log_error "--superuser-username cannot be '${SUPERUSER_USERNAME}' (reserved by First-Boot Wizard)."
  exit 1
fi

case "${TLS_MODE}" in
  internal|acme|route53) ;;
  *)
    log_error "Invalid --tls-mode: ${TLS_MODE} (must be internal, acme, or route53)"
    exit 1
    ;;
esac

if [ -z "${LOCAL_DOMAIN}" ]; then
  LOCAL_DOMAIN="${SUPERUSER_USERNAME}.aws.cloud.brainsos.ai"
fi

if [ -z "${SUPERUSER_PASSWORD}" ]; then
  SUPERUSER_PASSWORD="$("${PYTHON_BIN}" - <<'PYEOF'
import secrets
print(f"BrA1n!{secrets.token_hex(6)}Zz9")
PYEOF
)"
fi

PASS_CHECK="$("${PYTHON_BIN}" - "${SUPERUSER_USERNAME}" "${SUPERUSER_PASSWORD}" <<'PYEOF'
import sys
user, pw = sys.argv[1], sys.argv[2]
errs = []
if len(pw) < 8:
    errs.append("must be at least 8 characters")
if not any(c.isupper() for c in pw):
    errs.append("must include an uppercase letter")
if not any(c.islower() for c in pw):
    errs.append("must include a lowercase letter")
if not any(c.isdigit() for c in pw):
    errs.append("must include a digit")
if not any(not c.isalnum() for c in pw):
    errs.append("must include a special character")
if pw.lower() == user.lower():
    errs.append("must not equal superuser username")
if errs:
    print("; ".join(errs))
    sys.exit(1)
PYEOF
)" || {
  log_error "Invalid --superuser-password: ${PASS_CHECK}"
  exit 1
}

if [ "${DRY_RUN}" = true ]; then
  if [ "${JSON_OUTPUT}" = true ]; then
    AMI_ID="${AMI_ID}" \
    EXISTING_INSTANCE="${EXISTING_INSTANCE}" \
    AWS_REGION="${AWS_REGION}" \
    INSTANCE_TYPE="${INSTANCE_TYPE}" \
    LOCAL_DOMAIN="${LOCAL_DOMAIN}" \
    TLS_MODE="${TLS_MODE}" \
    SUPERUSER_USERNAME="${SUPERUSER_USERNAME}" \
    SKIP_WIZARD="${SKIP_WIZARD}" \
    KEEP_INSTANCE="${KEEP_INSTANCE}" \
    "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({
    "tier": "tier2-coldboot",
    "dry_run": True,
    "ami_id": os.environ["AMI_ID"] or None,
    "existing_instance": os.environ["EXISTING_INSTANCE"] or None,
    "region": os.environ["AWS_REGION"],
    "instance_type": os.environ["INSTANCE_TYPE"],
    "local_domain": os.environ["LOCAL_DOMAIN"],
    "tls_mode": os.environ["TLS_MODE"],
    "superuser_username": os.environ["SUPERUSER_USERNAME"],
    "skip_wizard": os.environ["SKIP_WIZARD"] == "true",
    "keep_instance": os.environ["KEEP_INSTANCE"] == "true",
    "planned_checks": [
        "prewizard_http",
        "bare_ip_redirect",
        "wizard_api",
        "authentik_redirect_ok",
        "containers_healthy",
        "openbao",
        "authentik_config",
        "sandbox_gateway",
        "gitea",
        "clickhouse",
        "fleet_and_mail",
    ],
    "passed": True,
}, indent=2))
PYEOF
  else
    if [ -n "${EXISTING_INSTANCE}" ]; then
      log_info "[DRY-RUN] Would inspect existing instance ${EXISTING_INSTANCE} in ${AWS_REGION}"
    else
      log_info "[DRY-RUN] Would boot ${INSTANCE_TYPE} from ${AMI_ID} in ${AWS_REGION}"
    fi
    log_info "[DRY-RUN] Domain=${LOCAL_DOMAIN} TLS=${TLS_MODE} Operator=${SUPERUSER_USERNAME} SkipWizard=${SKIP_WIZARD}"
    log_info "[DRY-RUN] Would verify pre-wizard 503->200/302 (zero 404), bare-IP 302, First-Boot Wizard completion, Authentik 302, and SSM subsystem audit"
    log_success "[DRY-RUN] Tier 2 cold-boot verification dry-run passed."
  fi
  exit 0
fi

WORK_DIR="$(mktemp -d)"
INST_ID=""
PUBLIC_DNS=""
PUBLIC_IP=""
SG_ID=""
CREATED_SG=false
OWNS_INSTANCE=false
WIZARD_COMPLETED=false
WIZARD_JOB_ID=""

CHK_PREWIZARD="pending"
CHK_BARE_IP="pending"
CHK_WIZARD_API="pending"
CHK_AUTHENTIK_REDIRECT="pending"
CHK_CONTAINERS="pending"
CHK_OPENBAO="pending"
CHK_AUTHENTIK_CFG="pending"
CHK_SANDBOX_GW="pending"
CHK_GITEA="pending"
CHK_CLICKHOUSE="pending"
CHK_FLEET_MAIL="pending"

emit_json_summary() {
  local passed="$1"
  [ "${JSON_OUTPUT}" = true ] || return 0
  AMI_ID="${AMI_ID}" \
  INST_ID="${INST_ID}" \
  AWS_REGION="${AWS_REGION}" \
  INSTANCE_TYPE="${INSTANCE_TYPE}" \
  PUBLIC_DNS="${PUBLIC_DNS}" \
  WIZARD_COMPLETED="${WIZARD_COMPLETED}" \
  WIZARD_JOB_ID="${WIZARD_JOB_ID}" \
  CHK_PREWIZARD="${CHK_PREWIZARD}" \
  CHK_BARE_IP="${CHK_BARE_IP}" \
  CHK_WIZARD_API="${CHK_WIZARD_API}" \
  CHK_AUTHENTIK_REDIRECT="${CHK_AUTHENTIK_REDIRECT}" \
  CHK_CONTAINERS="${CHK_CONTAINERS}" \
  CHK_OPENBAO="${CHK_OPENBAO}" \
  CHK_AUTHENTIK_CFG="${CHK_AUTHENTIK_CFG}" \
  CHK_SANDBOX_GW="${CHK_SANDBOX_GW}" \
  CHK_GITEA="${CHK_GITEA}" \
  CHK_CLICKHOUSE="${CHK_CLICKHOUSE}" \
  CHK_FLEET_MAIL="${CHK_FLEET_MAIL}" \
  PASSED="${passed}" \
  "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({
    "tier": "tier2-coldboot",
    "ami_id": os.environ["AMI_ID"] or None,
    "instance_id": os.environ["INST_ID"] or None,
    "region": os.environ["AWS_REGION"],
    "instance_type": os.environ["INSTANCE_TYPE"],
    "public_dns": os.environ["PUBLIC_DNS"] or None,
    "wizard_completed": os.environ["WIZARD_COMPLETED"] == "true",
    "wizard_job_id": os.environ["WIZARD_JOB_ID"] or None,
    "checks": {
        "prewizard_http": os.environ["CHK_PREWIZARD"],
        "bare_ip_redirect": os.environ["CHK_BARE_IP"],
        "wizard_api": os.environ["CHK_WIZARD_API"],
        "authentik_redirect_ok": os.environ["CHK_AUTHENTIK_REDIRECT"],
        "containers_healthy": os.environ["CHK_CONTAINERS"],
        "openbao": os.environ["CHK_OPENBAO"],
        "authentik_config": os.environ["CHK_AUTHENTIK_CFG"],
        "sandbox_gateway": os.environ["CHK_SANDBOX_GW"],
        "gitea": os.environ["CHK_GITEA"],
        "clickhouse": os.environ["CHK_CLICKHOUSE"],
        "fleet_and_mail": os.environ["CHK_FLEET_MAIL"],
    },
    "passed": os.environ["PASSED"] == "true",
}, indent=2))
PYEOF
}

cleanup() {
  local rc=$?
  rm -rf "${WORK_DIR}" >/dev/null 2>&1 || true
  if [ "${OWNS_INSTANCE}" = true ] && [ -n "${INST_ID}" ]; then
    if [ "${KEEP_INSTANCE}" = true ]; then
      log_info "Keeping verification instance running (--keep-instance): ${INST_ID}"
    else
      log_info "Terminating verification instance ${INST_ID}..."
      aws ec2 terminate-instances --region "${AWS_REGION}" --instance-ids "${INST_ID}" >/dev/null 2>&1 || true
      aws ec2 wait instance-terminated --region "${AWS_REGION}" --instance-ids "${INST_ID}" 2>/dev/null || true
      if [ "${CREATED_SG}" = true ] && [ -n "${SG_ID}" ]; then
        aws ec2 delete-security-group --region "${AWS_REGION}" --group-id "${SG_ID}" >/dev/null 2>&1 || true
      fi
    fi
  fi
  if [ "${rc}" -ne 0 ]; then
    emit_json_summary "false"
  fi
}
trap cleanup EXIT

# ==============================================================================
# Phase 0: Instance Acquisition
# ==============================================================================
if [ -n "${EXISTING_INSTANCE}" ]; then
  INST_ID="${EXISTING_INSTANCE}"
  OWNS_INSTANCE=false
  KEEP_INSTANCE=true
  log_info "Using existing instance ${INST_ID} in ${AWS_REGION}..."
  INST_STATE="$(aws ec2 describe-instances --region "${AWS_REGION}" --instance-ids "${INST_ID}" \
    --query 'Reservations[0].Instances[0].State.Name' --output text)"
  if [ "${INST_STATE}" != "running" ]; then
    log_error "Existing instance ${INST_ID} is not running (state=${INST_STATE})."
    exit 1
  fi
  PUBLIC_DNS="$(aws ec2 describe-instances --region "${AWS_REGION}" --instance-ids "${INST_ID}" \
    --query 'Reservations[0].Instances[0].PublicDnsName' --output text)"
  PUBLIC_IP="$(aws ec2 describe-instances --region "${AWS_REGION}" --instance-ids "${INST_ID}" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
else
  OWNS_INSTANCE=true
  log_info "Preparing Tier 2 cold-boot verification for AMI ${AMI_ID} in ${AWS_REGION}..."
  SG_ID="$(aws ec2 describe-security-groups --region "${AWS_REGION}" \
    --filters "Name=group-name,Values=brainsos-rehearsal-320" \
    --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)"
  if [ -z "${SG_ID}" ] || [ "${SG_ID}" = "None" ]; then
    SG_ID="$(aws ec2 create-security-group --region "${AWS_REGION}" \
      --group-name "brainsos-rehearsal-320" \
      --description "brainsOS Cold-Boot Verification" \
      --query 'GroupId' --output text)"
    CREATED_SG=true
    aws ec2 authorize-security-group-ingress --region "${AWS_REGION}" --group-id "${SG_ID}" --protocol tcp --port 80 --cidr 0.0.0.0/0 >/dev/null
    aws ec2 authorize-security-group-ingress --region "${AWS_REGION}" --group-id "${SG_ID}" --protocol tcp --port 443 --cidr 0.0.0.0/0 >/dev/null
  fi

  PROFILE_ARG=()
  if aws iam get-instance-profile --instance-profile-name "${IAM_PROFILE}" >/dev/null 2>&1; then
    PROFILE_ARG=(--iam-instance-profile "Name=${IAM_PROFILE}")
  fi

  INST_ID="$(aws ec2 run-instances --region "${AWS_REGION}" \
    --image-id "${AMI_ID}" \
    --instance-type "${INSTANCE_TYPE}" \
    --security-group-ids "${SG_ID}" \
    ${PROFILE_ARG[@]+"${PROFILE_ARG[@]}"} \
    --metadata-options "HttpTokens=required,HttpPutResponseHopLimit=2,HttpEndpoint=enabled" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=brainsos-coldboot-verify}]" \
    --query 'Instances[0].InstanceId' --output text)"

  log_info "Launched cold-boot instance: ${INST_ID}. Waiting for running state..."
  aws ec2 wait instance-running --region "${AWS_REGION}" --instance-ids "${INST_ID}"

  PUBLIC_DNS="$(aws ec2 describe-instances --region "${AWS_REGION}" --instance-ids "${INST_ID}" \
    --query 'Reservations[0].Instances[0].PublicDnsName' --output text)"
  PUBLIC_IP="$(aws ec2 describe-instances --region "${AWS_REGION}" --instance-ids "${INST_ID}" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
fi

if [ -z "${PUBLIC_DNS}" ] || [ "${PUBLIC_DNS}" = "None" ]; then
  log_error "Could not resolve PublicDnsName for ${INST_ID}."
  exit 1
fi
if [ -z "${PUBLIC_IP}" ] || [ "${PUBLIC_IP}" = "None" ]; then
  log_error "Could not resolve PublicIpAddress for ${INST_ID}."
  exit 1
fi

if [ "${SUPERUSER_PASSWORD}" = "${INST_ID}" ]; then
  log_error "Operator password must not match instance ID ${INST_ID}."
  exit 1
fi

log_info "Instance running at https://${PUBLIC_DNS}/ (IP: ${PUBLIC_IP})"

# ==============================================================================
# Phase 1: Pre-Wizard Readiness & Negative 404 Gate (503 -> 200/302)
# ==============================================================================
log_info "Polling https://${PUBLIC_DNS}/ (expecting 503 splash -> 200 pre-wizard or 302 SSO, zero 404)..."

READY=false
SAW_404=false
PREWIZARD_HTTP="000"
POLL_HDRS="${WORK_DIR}/poll.hdrs"
for attempt in $(seq 1 120); do
  # Capture response headers via -D in the same request so 302 Inspection
  # never triggers a second HTTP round-trip during startup transitions.
  HTTP_CODE="$(curl -sk -D "${POLL_HDRS}" -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 5 "https://${PUBLIC_DNS}/" 2>/dev/null || true)"
  [ -z "${HTTP_CODE}" ] && HTTP_CODE="000"
  if [ "${HTTP_CODE}" = "404" ]; then
    log_warn "[Attempt ${attempt}] Received HTTP 404 (Authentik Outpost Not Found)!"
    SAW_404=true
  elif [ "${HTTP_CODE}" = "302" ]; then
    LOCATION="$(grep -i '^location:' "${POLL_HDRS}" 2>/dev/null | tr -d '\r' | head -n 1 || true)"
    if printf '%s\n' "${LOCATION}" | grep -q "/application/o/authorize/"; then
      log_success "[Attempt ${attempt}] HTTPS endpoint returned HTTP 302 redirect to Authentik SSO."
      PREWIZARD_HTTP="302"
      READY=true
      break
    fi
  elif [ "${HTTP_CODE}" = "200" ]; then
    EDITOR_CODE="$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 5 "https://${PUBLIC_DNS}/editor/" 2>/dev/null || true)"
    if [ "${EDITOR_CODE}" = "302" ]; then
      log_success "[Attempt ${attempt}] HTTPS endpoint returned HTTP 200 (Pre-Sign-In First-Boot Wizard) and /editor/ returned HTTP 302."
      PREWIZARD_HTTP="200"
      READY=true
      break
    fi
  else
    log_info "[Attempt ${attempt}] HTTP status: ${HTTP_CODE} (waiting for cold-boot initialization...)"
  fi
  sleep 5
done

if [ "${READY}" != true ]; then
  CHK_PREWIZARD="failed"
  log_error "Cold-boot verification timed out waiting for HTTP 200/302 readiness on https://${PUBLIC_DNS}/"
  exit 1
fi
if [ "${SAW_404}" = true ]; then
  CHK_PREWIZARD="failed"
  log_error "Cold-boot verification detected an Authentik HTTP 404 Not Found window during startup!"
  exit 1
fi
CHK_PREWIZARD="passed"

# Bare-IP HTTPS redirect check
IP_CODE="$(curl -sk -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 5 "https://${PUBLIC_IP}/" 2>/dev/null || true)"
[ -z "${IP_CODE}" ] && IP_CODE="000"
if [ "${IP_CODE}" = "302" ]; then
  CHK_BARE_IP="passed"
  log_success "Bare-IP HTTPS request (https://${PUBLIC_IP}/) cleanly returned HTTP 302 redirect."
else
  CHK_BARE_IP="failed"
  log_error "Bare-IP HTTPS request returned HTTP ${IP_CODE} (expected 302)."
  exit 1
fi

# ==============================================================================
# Phase 2: Drive First-Boot Wizard to Completion
# ==============================================================================
COOKIE_JAR="${WORK_DIR}/wizard.cookies"
if [ "${SKIP_WIZARD}" = true ]; then
  log_warn "Skipping First-Boot Wizard API flow (--skip-wizard)."
  CHK_WIZARD_API="skipped"
else
  IDENT_JSON="$(curl -sk --connect-timeout 5 --max-time 10 "https://${PUBLIC_DNS}/api/v1/system/identity" 2>/dev/null || true)"
  IDENT_OK="$(IDENT_JSON="${IDENT_JSON}" "${PYTHON_BIN}" - <<'PYEOF'
import json, os, sys
try:
    data = json.loads(os.environ.get("IDENT_JSON", "{}"))
except (json.JSONDecodeError, TypeError, ValueError) as exc:
    print(f"invalid identity JSON: {exc}")
    sys.exit(1)
if data.get("firstboot_wizard_completed") is not False:
    print(f"expected firstboot_wizard_completed == false, got {data.get('firstboot_wizard_completed')!r}")
    sys.exit(1)
print("OK")
PYEOF
)" || {
    CHK_WIZARD_API="failed"
    log_error "Pre-wizard /api/v1/system/identity assertion failed: ${IDENT_OK}"
    exit 1
  }
  log_success "Confirmed pre-wizard identity: firstboot_wizard_completed=false (HTTP ${PREWIZARD_HTTP})."

  # Step 2a: Fetch CSRF token
  CSRF_RESP="${WORK_DIR}/csrf.json"
  CSRF_CODE="$(curl -sk -c "${COOKIE_JAR}" -b "${COOKIE_JAR}" \
    -o "${CSRF_RESP}" -w "%{http_code}" \
    "https://${PUBLIC_DNS}/api/v1/system/csrf" 2>/dev/null || true)"
  if [ "${CSRF_CODE}" != "200" ]; then
    CHK_WIZARD_API="failed"
    log_error "GET /api/v1/system/csrf failed with HTTP ${CSRF_CODE}"
    exit 1
  fi
  CSRF_TOKEN="$("${PYTHON_BIN}" - "${CSRF_RESP}" "${COOKIE_JAR}" <<'PYEOF'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
tok = (data.get("csrf_token") or "").strip()
with open(sys.argv[2], encoding="utf-8") as fh:
    jar = fh.read()
if not tok:
    raise SystemExit("csrf_token missing in JSON")
if "brainsos_csrf_token" not in jar:
    raise SystemExit("brainsos_csrf_token missing in cookie jar")
print(tok)
PYEOF
)" || {
    CHK_WIZARD_API="failed"
    log_error "Failed to extract CSRF token or cookie."
    exit 1
  }

  # Step 2b: Create First-Boot Wizard Session
  SESSION_RESP="${WORK_DIR}/session.json"
  SESSION_PAYLOAD="$(INST_ID="${INST_ID}" "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({"bootstrap_token": os.environ["INST_ID"]}))
PYEOF
)"
  SESSION_CODE="$(curl -sk -c "${COOKIE_JAR}" -b "${COOKIE_JAR}" \
    -o "${SESSION_RESP}" -w "%{http_code}" \
    -X POST "https://${PUBLIC_DNS}/api/v1/system/firstboot/session" \
    -H "Content-Type: application/json" \
    -H "Origin: https://${PUBLIC_DNS}" \
    -H "X-CSRF-Token: ${CSRF_TOKEN}" \
    -d "${SESSION_PAYLOAD}" 2>/dev/null || true)"
  if [ "${SESSION_CODE}" != "200" ]; then
    CHK_WIZARD_API="failed"
    log_error "POST /api/v1/system/firstboot/session failed with HTTP ${SESSION_CODE}"
    exit 1
  fi
  "${PYTHON_BIN}" - "${SESSION_RESP}" "${COOKIE_JAR}" <<'PYEOF'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
with open(sys.argv[2], encoding="utf-8") as fh:
    jar = fh.read()
if data.get("authenticated") is not True or data.get("wizard_session") is not True:
    raise SystemExit(f"unexpected session payload: {data}")
if "brainsos_wizard_session" not in jar:
    raise SystemExit("brainsos_wizard_session missing in cookie jar")
PYEOF
  log_success "First-Boot Wizard session authenticated."

  # Step 2c: Submit /api/v1/system/setup
  SETUP_PAYLOAD="${WORK_DIR}/setup_payload.json"
  INST_ID="${INST_ID}" \
  UNIT_NAME="${UNIT_NAME}" \
  LOCAL_DOMAIN="${LOCAL_DOMAIN}" \
  SUPERUSER_USERNAME="${SUPERUSER_USERNAME}" \
  SUPERUSER_PASSWORD="${SUPERUSER_PASSWORD}" \
  PUBLIC_DNS="${PUBLIC_DNS}" \
  TLS_MODE="${TLS_MODE}" \
  "${PYTHON_BIN}" - "${SETUP_PAYLOAD}" <<'PYEOF'
import json, os, sys
payload = {
    "bootstrap_token": os.environ["INST_ID"],
    "unit_name": os.environ["UNIT_NAME"],
    "local_domain": os.environ["LOCAL_DOMAIN"],
    "superuser_name": "Coldboot Verify Operator",
    "superuser_username": os.environ["SUPERUSER_USERNAME"],
    "superuser_password": os.environ["SUPERUSER_PASSWORD"],
    "admin_username": os.environ["SUPERUSER_USERNAME"],
    "admin_password": os.environ["SUPERUSER_PASSWORD"],
    "url": os.environ["PUBLIC_DNS"],
    "tls_mode": os.environ["TLS_MODE"],
    "mark_wizard_completed": True,
    "force": True,
}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(payload, fh)
PYEOF

  SETUP_HDRS="${WORK_DIR}/setup.hdrs"
  SETUP_BODY="${WORK_DIR}/setup.body"
  log_info "Submitting First-Boot Wizard /api/v1/system/setup for operator '${SUPERUSER_USERNAME}' (${LOCAL_DOMAIN})..."
  curl -sk -D "${SETUP_HDRS}" -o "${SETUP_BODY}" \
    -b "${COOKIE_JAR}" -c "${COOKIE_JAR}" \
    -X POST "https://${PUBLIC_DNS}/api/v1/system/setup" \
    -H "Content-Type: application/json" \
    -H "Origin: https://${PUBLIC_DNS}" \
    -H "X-CSRF-Token: ${CSRF_TOKEN}" \
    --max-time 30 \
    --data-binary "@${SETUP_PAYLOAD}" || true
  rm -f "${SETUP_PAYLOAD}"

  SETUP_STATUS_LINE="$(grep -E '^HTTP/' "${SETUP_HDRS}" 2>/dev/null | tail -n 1 | tr -d '\r' || true)"
  WIZARD_JOB_ID="$(grep -i '^x-job-id:' "${SETUP_HDRS}" 2>/dev/null | awk '{print $2}' | tr -d '\r' | head -n 1 || true)"
  if [[ ! "${WIZARD_JOB_ID}" =~ ^job- ]]; then
    CHK_WIZARD_API="failed"
    SETUP_ERR_SNIPPET="$(head -c 240 "${SETUP_BODY}" 2>/dev/null | tr '\r\n' ' ' || true)"
    log_error "POST /api/v1/system/setup did not return a valid X-Job-ID header (http_status='${SETUP_STATUS_LINE:-none}', got '${WIZARD_JOB_ID}', body='${SETUP_ERR_SNIPPET}')."
    exit 1
  fi
  log_info "First-Boot Wizard job started: ${WIZARD_JOB_ID}. Polling until completion..."

  # Step 2d: Poll /api/v1/system/jobs/<id> and /api/v1/system/identity
  JOB_SEEN_SUCCESS=false
  for attempt in $(seq 1 120); do
    JOB_BODY="${WORK_DIR}/job.json"
    JOB_CODE="$(curl -sk -b "${COOKIE_JAR}" -o "${JOB_BODY}" -w "%{http_code}" \
      --connect-timeout 3 --max-time 5 \
      "https://${PUBLIC_DNS}/api/v1/system/jobs/${WIZARD_JOB_ID}" 2>/dev/null || true)"
    if [ "${JOB_CODE}" = "200" ]; then
      JOB_CHECK="$("${PYTHON_BIN}" - "${JOB_BODY}" <<'PYEOF'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.load(fh)
except (OSError, json.JSONDecodeError, ValueError):
    print("unknown")
    sys.exit(0)
st = d.get("status", "running")
if st == "failed":
    tail = "\n".join((d.get("logs") or [])[-10:])
    print(f"failed: exit_code={d.get('exit_code')}\n{tail}")
    sys.exit(2)
print(st)
PYEOF
)" || {
        CHK_WIZARD_API="failed"
        log_error "First-Boot Wizard job ${WIZARD_JOB_ID} failed: ${JOB_CHECK}"
        exit 1
      }
      if [ "${JOB_CHECK}" = "success" ]; then
        JOB_SEEN_SUCCESS=true
      fi
    fi

    POST_IDENT="${WORK_DIR}/post_ident.json"
    POST_CODE="$(curl -sk -o "${POST_IDENT}" -w "%{http_code}" --connect-timeout 3 --max-time 5 \
      "https://${PUBLIC_DNS}/api/v1/system/identity" 2>/dev/null || true)"
    if [ "${POST_CODE}" = "200" ]; then
      IS_DONE="$("${PYTHON_BIN}" - "${POST_IDENT}" <<'PYEOF'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.load(fh)
    print("true" if d.get("firstboot_wizard_completed") is True else "false")
except (OSError, json.JSONDecodeError, ValueError):
    print("false")
PYEOF
)"
      if [ "${IS_DONE}" = "true" ]; then
        ROOT_CODE="$(curl -sk -D "${POLL_HDRS}" -o /dev/null -w "%{http_code}" --connect-timeout 3 --max-time 5 "https://${PUBLIC_DNS}/" 2>/dev/null || true)"
        ROOT_LOC="$(grep -i '^location:' "${POLL_HDRS}" 2>/dev/null | tr -d '\r' | head -n 1 || true)"
        if [ "${ROOT_CODE}" = "302" ] && printf '%s\n' "${ROOT_LOC}" | grep -q "/application/o/authorize/"; then
          WIZARD_COMPLETED=true
          log_success "[Attempt ${attempt}] First-Boot Wizard completed (job=${WIZARD_JOB_ID}, job_success=${JOB_SEEN_SUCCESS}) and https://${PUBLIC_DNS}/ redirects 302 -> /application/o/authorize/."
          break
        fi
      fi
    fi
    sleep 5
  done

  if [ "${WIZARD_COMPLETED}" != true ]; then
    CHK_WIZARD_API="failed"
    log_error "Timed out waiting for First-Boot Wizard job ${WIZARD_JOB_ID} to complete."
    exit 1
  fi
  CHK_WIZARD_API="passed"
fi

# ==============================================================================
# Phase 3: External Authentik 302 -> /application/o/authorize/ Check (C4 Guard)
# ==============================================================================
log_info "Verifying external Authentik SSO redirect chain (C4 guard)..."
AUTH_HDRS="${WORK_DIR}/auth_root.hdrs"
curl -sk -D "${AUTH_HDRS}" -o /dev/null --connect-timeout 5 --max-time 10 "https://${PUBLIC_DNS}/" || true
ROOT_STATUS="$(awk 'NR==1 {print $2}' "${AUTH_HDRS}" 2>/dev/null || true)"
ROOT_LOC="$(grep -i '^location:' "${AUTH_HDRS}" 2>/dev/null | tr -d '\r' | head -n 1 || true)"

if [ "${ROOT_STATUS}" != "302" ] || ! printf '%s\n' "${ROOT_LOC}" | grep -q "/application/o/authorize/"; then
  CHK_AUTHENTIK_REDIRECT="failed"
  log_error "Expected 302 -> /application/o/authorize/ on https://${PUBLIC_DNS}/, got status='${ROOT_STATUS}' location='${ROOT_LOC}'"
  exit 1
fi

AUTH_FOLLOW_HDRS="${WORK_DIR}/auth_follow.hdrs"
AUTH_FOLLOW_BODY="${WORK_DIR}/auth_follow.body"
FOLLOW_CODE="$(curl -sk -L --max-redirs 5 -D "${AUTH_FOLLOW_HDRS}" -o "${AUTH_FOLLOW_BODY}" -w "%{http_code}" \
  --connect-timeout 5 --max-time 15 "https://${PUBLIC_DNS}/" 2>/dev/null || true)"

if [ "${FOLLOW_CODE}" = "400" ] || [ "${FOLLOW_CODE}" = "000" ] || [ "${FOLLOW_CODE}" -ge 500 ] 2>/dev/null; then
  CHK_AUTHENTIK_REDIRECT="failed"
  log_error "Following Authentik authorize redirect failed with HTTP ${FOLLOW_CODE}."
  exit 1
fi

if grep -qi "Redirect URI Error" "${AUTH_FOLLOW_BODY}" 2>/dev/null; then
  CHK_AUTHENTIK_REDIRECT="failed"
  log_error "Authentik returned 'Redirect URI Error' (C4 regression)!"
  exit 1
fi
CHK_AUTHENTIK_REDIRECT="passed"
log_success "External Authentik redirect chain clean (302 -> /application/o/authorize/ -> HTTP ${FOLLOW_CODE}, zero Redirect URI Error)."

# ==============================================================================
# Phase 4: Comprehensive SSM Subsystem Audit
# ==============================================================================
# Why: We verify the appliance via AWS SSM Run-Command instead of SSH port 22 so
# production AMIs need no inbound SSH ports or baked SSH keys, and every check
# runs with IAM authorization and CloudTrail auditability.
if ! ami_ssm_is_online "${AWS_REGION}" "${INST_ID}"; then
  log_error "SSM agent is not Online on ${INST_ID}; cannot execute Tier 2 subsystem audit."
  exit 1
fi

log_info "Running comprehensive Tier 2 SSM subsystem audit on ${INST_ID}..."

SSM_AUDIT_SCRIPT="${WORK_DIR}/ssm_audit.sh"
cat > "${SSM_AUDIT_SCRIPT}" <<'SSM_EOF'
#!/usr/bin/env bash
set -euo pipefail

SUPERUSER_USERNAME="${1:?superuser_username required}"
LOCAL_DOMAIN="${2:?local_domain required}"
PUBLIC_DNS="${3:?public_dns required}"
WIZARD_JOB_ID="${4:-}"

# 1. Systemd + System API + Setup Job
for _ in $(seq 1 30); do
  systemctl is-active --quiet brainsos.service && break
  sleep 3
done
systemctl is-active --quiet brainsos.service

for _ in $(seq 1 30); do
  curl -sf http://127.0.0.1:8000/health/liveness >/dev/null && break
  sleep 2
done
curl -sf http://127.0.0.1:8000/health/liveness >/dev/null

if [ -n "${WIZARD_JOB_ID}" ]; then
  WIZARD_JOB_ID="${WIZARD_JOB_ID}" python3 - <<'PYEOF'
import json, os
job_path = f"/opt/brainsos/data/system_jobs/{os.environ['WIZARD_JOB_ID']}.json"
with open(job_path, encoding="utf-8") as fh:
    job = json.load(fh)
assert job.get("status") == "success", f"job status={job.get('status')}"
assert job.get("exit_code") == 0, f"job exit_code={job.get('exit_code')}"
print(f"JOB_VERIFIED: {os.environ['WIZARD_JOB_ID']}")
PYEOF
fi

# 2. All 25 Core Containers Running, Healthy, RestartCount == 0
python3 - <<'PYEOF'
import json, subprocess, time

EXPECTED = [
    "brainsos-ingress-caddy",
    "brainsos-control-litellm-db",
    "brainsos-control-litellm",
    "brainsos-sandbox-gateway",
    "brainsos-control-secrets",
    "brainsos-app-code-server",
    "brainsos-app-sogo-db",
    "brainsos-app-sogo",
    "brainsos-app-mail-server",
    "brainsos-app-auth-db",
    "brainsos-app-auth-redis",
    "brainsos-app-auth-server",
    "brainsos-app-auth-worker",
    "brainsos-app-git",
    "brainsos-agent-runner-hermes",
    "brainsos-agent-runner-openai",
    "brainsos-agent-runner-claude",
    "brainsos-agent-egress-proxy",
    "brainsos-telemetry-langfuse-web",
    "brainsos-telemetry-langfuse-worker",
    "brainsos-telemetry-clickhouse",
    "brainsos-telemetry-lens",
    "brainsos-telemetry-redis",
    "brainsos-telemetry-minio",
    "brainsos-telemetry-langfuse-db",
]

deadline = time.time() + 90
last_err = None
while time.time() < deadline:
    proc = subprocess.run(["docker", "inspect", *EXPECTED], capture_output=True, text=True)
    if proc.returncode != 0:
        last_err = proc.stderr.strip()
        time.sleep(3)
        continue
    items = json.loads(proc.stdout)
    problems = []
    for item in items:
        name = item["Name"].lstrip("/")
        state = item["State"]
        if state.get("Status") != "running" or not state.get("Running") or state.get("Restarting"):
            problems.append(f"{name}: status={state.get('Status')}")
        if item.get("RestartCount", 0) != 0:
            problems.append(f"{name}: RestartCount={item.get('RestartCount')}")
        health = state.get("Health")
        if health is not None and health.get("Status") != "healthy":
            problems.append(f"{name}: health={health.get('Status')}")
    if not problems:
        ps = subprocess.run(
            ["docker", "ps", "-a", "--format", "{{.Names}}\t{{.State}}"],
            capture_output=True, text=True, check=True,
        )
        bad_states = [
            line for line in ps.stdout.splitlines()
            if line.strip() and line.split("\t", 1)[1].lower() in ("created", "exited", "paused", "dead", "restarting")
        ]
        if bad_states:
            raise SystemExit(f"Non-running containers detected: {bad_states}")
        print(f"CONTAINERS_HEALTHY: {len(EXPECTED)}/{len(EXPECTED)}")
        break
    last_err = "; ".join(problems)
    if any("RestartCount=" in p for p in problems):
        raise SystemExit(last_err)
    time.sleep(3)
else:
    raise SystemExit(f"Container health timeout: {last_err}")
PYEOF

# 3. OpenBao Initialized, Unsealed, Tokens, KV, OIDC & AppRole Active (C1 Guard)
python3 - <<'PYEOF'
import json, os, stat, subprocess

seal_path = "/etc/brainsos/openbao-seal.json"
for p in (
    seal_path,
    "/etc/brainsos/openbao-system-api.token",
    "/etc/brainsos/openbao-oidc-sync.token",
    "/opt/brainsos/data/control_plane/openbao_approle/egress-approle.env",
):
    st = os.stat(p)
    assert stat.S_IMODE(st.st_mode) == 0o600, f"{p} mode={oct(stat.S_IMODE(st.st_mode))}"
    assert st.st_size > 0, f"{p} is empty"

with open(seal_path, encoding="utf-8") as fh:
    seal_data = json.load(fh)
assert "unseal_key" in seal_data and seal_data["unseal_key"], "unseal_key missing"
assert "root_token" not in seal_data, "root_token must not reside in openbao-seal.json"

status_proc = subprocess.run(
    [
        "docker", "exec", "brainsos-control-secrets", "sh", "-c",
        "BAO_ADDR=https://127.0.0.1:8200 BAO_CACERT=/openbao/tls/ca.crt bao status -format=json",
    ],
    capture_output=True, text=True, check=True,
)
bao_status = json.loads(status_proc.stdout)
assert bao_status.get("initialized") is True, f"OpenBao not initialized: {bao_status}"
assert bao_status.get("sealed") is False, f"OpenBao is sealed: {bao_status}"

with open("/etc/brainsos/openbao-system-api.token", encoding="utf-8") as fh:
    sys_tok = fh.read().strip()
with open("/etc/brainsos/openbao-oidc-sync.token", encoding="utf-8") as fh:
    oidc_tok = fh.read().strip()

def bao_exec(token, args):
    # Pass BAO_TOKEN via stdin (read by `IFS= read -r`) instead of container env
    # flags so secrets never appear in host process args (`ps aux` / `/proc/pid/cmdline`).
    return subprocess.run(
        [
            "docker", "exec", "-i",
            "brainsos-control-secrets", "sh", "-c",
            'umask 077; IFS= read -r BAO_TOKEN || exit 1; export BAO_TOKEN BAO_ADDR="https://127.0.0.1:8200" BAO_CACERT="/openbao/tls/ca.crt"; exec bao "$@"',
            "_",
            *args,
        ],
        input=f"{token}\n",
        capture_output=True, text=True,
    )

kv_res = bao_exec(sys_tok, ["kv", "get", "-format=json", "secret/tools"])
assert kv_res.returncode == 0, f"kv get secret/tools failed: {kv_res.stderr}"

unauth_mounts_proc = subprocess.run(
    [
        "docker", "exec", "brainsos-control-secrets", "sh", "-c",
        "SSL_CERT_FILE=/openbao/tls/ca.crt wget -q -O - https://127.0.0.1:8200/v1/sys/internal/ui/mounts",
    ],
    capture_output=True, text=True, check=True,
)
unauth_mounts = json.loads(unauth_mounts_proc.stdout).get("data", {})
assert "oidc/" in (unauth_mounts.get("auth") or {}), f"unauth oidc/ UI mount missing: {unauth_mounts.get('auth')}"

auth_mounts_proc = bao_exec(sys_tok, ["read", "-format=json", "sys/internal/ui/mounts"])
assert auth_mounts_proc.returncode == 0, f"sys/internal/ui/mounts failed: {auth_mounts_proc.stderr}"
mounts = json.loads(auth_mounts_proc.stdout).get("data", {})
assert "oidc/" in (mounts.get("auth") or {}), f"oidc/ mount missing: {mounts.get('auth')}"
assert "secret/" in (mounts.get("secret") or {}), f"secret/ mount missing: {mounts.get('secret')}"

oidc_cfg_res = bao_exec(oidc_tok, ["read", "-format=json", "auth/oidc/config"])
assert oidc_cfg_res.returncode == 0, f"read auth/oidc/config failed: {oidc_cfg_res.stderr}"
oidc_cfg = json.loads(oidc_cfg_res.stdout)
assert oidc_cfg["data"]["oidc_client_id"] == "openbao-vault"
assert oidc_cfg["data"]["default_role"] == "admin"
assert "/application/o/openbao-vault/" in oidc_cfg["data"]["oidc_discovery_url"]

oidc_role_res = bao_exec(oidc_tok, ["read", "-format=json", "auth/oidc/role/admin"])
assert oidc_role_res.returncode == 0, f"read auth/oidc/role/admin failed: {oidc_role_res.stderr}"
oidc_role = json.loads(oidc_role_res.stdout)
assert "openbao-admin" in (oidc_role["data"].get("token_policies") or [])

approle_env = {}
with open("/opt/brainsos/data/control_plane/openbao_approle/egress-approle.env", encoding="utf-8") as fh:
    for line in fh:
        if "=" in line and not line.strip().startswith("#"):
            k, v = line.strip().split("=", 1)
            approle_env[k] = v.strip('"').strip("'")
role_id = approle_env["OPENBAO_ROLE_ID"]
secret_id = approle_env["OPENBAO_SECRET_ID"]
assert role_id and secret_id

login_payload = json.dumps({"role_id": role_id, "secret_id": secret_id})
login_proc = subprocess.run(
    [
        "docker", "exec", "-i",
        "brainsos-control-secrets", "sh", "-c",
        'BAO_ADDR="https://127.0.0.1:8200" BAO_CACERT="/openbao/tls/ca.crt" exec bao write -format=json auth/approle/login -',
    ],
    input=f"{login_payload}\n",
    capture_output=True, text=True, check=True,
)
approle_tok = json.loads(login_proc.stdout)["auth"]["client_token"]
try:
    ar_kv = bao_exec(approle_tok, ["kv", "get", "-format=json", "secret/tools"])
    assert ar_kv.returncode == 0, f"AppRole kv get failed: {ar_kv.stderr}"
finally:
    bao_exec(approle_tok, ["token", "revoke", "-self"])

print("OPENBAO_VERIFIED")
PYEOF

# 4. Authentik ProxyProvider redirect_uris Escaped (C4) & session_duration == "days=7" (C5)
docker exec -i brainsos-app-auth-server ak shell -c '
import re
from authentik.providers.proxy.models import ProxyProvider
from authentik.stages.user_login.models import UserLoginStage

providers = list(ProxyProvider.objects.all())
assert providers, "No Authentik ProxyProviders found"
for p in providers:
    uris = [u.strip() for u in (p.redirect_uris or "").splitlines() if u.strip()]
    assert uris, f"ProxyProvider {p.name} has empty redirect_uris"
    for u in uris:
        assert re.search(r"(?<!\\)\?", u) is None, f"Unescaped ? in {p.name}: {u}"

stage = UserLoginStage.objects.filter(name="default-authentication-login").first()
assert stage is not None, "default-authentication-login stage not found"
assert stage.session_duration == "days=7", f"Unexpected session_duration: {stage.session_duration!r}"
print(f"AUTHENTIK_CONFIG_VERIFIED: providers={len(providers)}, session_duration={stage.session_duration}")
'

# 5. LiteLLM /v1/models 200 & sandbox-gateway 403 Admin Route Enforcement
python3 - <<'PYEOF'
import json, subprocess

env_map = {}
with open("/opt/brainsos/.env", encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env_map[k] = v.strip().strip('"').strip("'")

op_key = (
    env_map.get("OPERATOR_LITELLM_KEY")
    or env_map.get("HERMES_LITELLM_KEY")
    or env_map.get("TERRASTELLA_LITELLM_KEY")
    or ""
)
assert op_key, "No operator/agent LiteLLM virtual key found in /opt/brainsos/.env"

probe_code = """
import json, sys, urllib.error, urllib.request
key = sys.argv[1]
def call(method, url, headers=None):
    req = urllib.request.Request(url, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=8) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", errors="replace")

st, body = call("GET", "http://litellm:4000/v1/models", {"Authorization": f"Bearer {key}"})
assert st == 200, f"/v1/models returned {st}: {body[:200]}"
parsed = json.loads(body)
assert isinstance(parsed.get("data"), list), f"unexpected /v1/models payload: {parsed}"

for method, url in [
    ("GET", "http://litellm:4000/health/liveness"),
    ("GET", "http://litellm:4000/ui/"),
    ("POST", "http://litellm:4000/key/generate"),
    ("GET", "http://litellm:4000/v1/keys"),
    ("GET", "http://litellm:4000/config/list"),
    ("GET", "http://lens:4318/api/v1/traces"),
]:
    c, b = call(method, url, {"Authorization": f"Bearer {key}"})
    assert c == 403, f"Expected 403 on {method} {url}, got {c}: {b[:160]}"
print("SANDBOX_GATEWAY_VERIFIED")
"""
proc = subprocess.run(
    [
        "docker", "run", "--rm", "--network", "brainsos-sandbox-net",
        "-e", f"OP_KEY={op_key}",
        "brainsos-runner-base:latest",
        "sh", "-c", 'python3 -c "$1" "$OP_KEY"', "_", probe_code,
    ],
    capture_output=True, text=True,
)
assert proc.returncode == 0, f"sandbox-gateway check failed: {proc.stdout}\n{proc.stderr}"
print(proc.stdout.strip())
PYEOF

# 6. Gitea Default Repo (<superuser>/agent-box) & /opt/brainsos/data/.git
SUPERUSER_USERNAME="${SUPERUSER_USERNAME}" python3 - <<'PYEOF'
import json, os, stat, subprocess, urllib.parse

user = os.environ["SUPERUSER_USERNAME"]
subprocess.run(
    ["git", "-c", "safe.directory=/opt/brainsos/data", "-C", "/opt/brainsos/data", "rev-parse", "--verify", "HEAD"],
    check=True, capture_output=True, text=True,
)
remote = subprocess.run(
    ["git", "-c", "safe.directory=/opt/brainsos/data", "-C", "/opt/brainsos/data", "config", "--get", "remote.origin.url"],
    check=True, capture_output=True, text=True,
).stdout.strip()
expected_suffix = f"/{user}/agent-box.git"
assert remote.endswith(expected_suffix), f"Unexpected remote.origin.url: {remote}"

cred_path = "/opt/brainsos/data/.git/credentials"
assert stat.S_IMODE(os.stat(cred_path).st_mode) == 0o600
with open(cred_path, encoding="utf-8") as fh:
    cred_line = fh.read().strip().splitlines()[0]
parsed = urllib.parse.urlparse(cred_line)
tok = urllib.parse.unquote(parsed.password or "")
assert tok, "Gitea token missing in .git/credentials"

health_proc = subprocess.run(
    [
        "docker", "exec", "brainsos-app-git",
        "curl", "-sS", "--max-time", "5", "-o", "/dev/null", "-w", "%{http_code}",
        "http://127.0.0.1:3000/api/healthz",
    ],
    capture_output=True, text=True,
)
assert health_proc.returncode == 0, f"Gitea /api/healthz curl failed: {health_proc.stderr}"
assert health_proc.stdout.strip() == "200", f"Gitea /api/healthz returned HTTP {health_proc.stdout.strip()}"

user_enc = urllib.parse.quote(user, safe="")
assert "\n" not in tok and "\r" not in tok, "Gitea token contains invalid newline characters"
tok_escaped = tok.replace("\\", "\\\\").replace('"', '\\"')
# Pass Authorization header via curl `-K -` stdin config so the Gitea token
# stays out of container argv/process listings.
repo_proc = subprocess.run(
    [
        "docker", "exec", "-i", "brainsos-app-git",
        "curl", "-sS", "--max-time", "5", "-w", "\n%{http_code}", "-K", "-",
        f"http://127.0.0.1:3000/api/v1/repos/{user_enc}/agent-box",
    ],
    input=f'header = "Authorization: token {tok_escaped}"\n',
    capture_output=True, text=True,
)
assert repo_proc.returncode == 0, f"Gitea repo API curl failed: {repo_proc.stderr}"
repo_body, _, repo_status = repo_proc.stdout.rstrip("\r\n").rpartition("\n")
assert repo_status.strip() == "200", f"Gitea repo API returned HTTP {repo_status.strip()}: {repo_body[:200]}"
data = json.loads(repo_body)
assert data.get("name") == "agent-box", f"Unexpected Gitea repo payload: {data}"
print("GITEA_VERIFIED")
PYEOF

# 7. ClickHouse low-memory.xml / low-memory-users.xml, Disabled Logs Absent & RSS < 50%
# Why: Disabling all 18 system.*_log MergeTree tables and enforcing the ascending
# memory ladder (256 MiB spill < 768 MiB per-query < 1.5 GiB server < 1792 MiB
# container limit) keeps ClickHouse telemetry RSS well under 50% without OOMs.
docker exec brainsos-telemetry-clickhouse test -f /etc/clickhouse-server/config.d/low-memory.xml
docker exec brainsos-telemetry-clickhouse test -f /etc/clickhouse-server/users.d/low-memory-users.xml
python3 - <<'PYEOF'
import math, subprocess

def parse_pct(pct_str):
    # Fail closed on "--", "N/A", "", NaN/Inf, or negative strings: returning 0.0
    # here would falsely satisfy `mem_perc < 50.0` when `docker stats` had no data.
    cleaned = str(pct_str or "").strip().rstrip("%").strip()
    if not cleaned or cleaned.lower() in ("--", "n/a", "na", "-"):
        return None
    try:
        val = float(cleaned)
    except ValueError:
        return None
    return val if (math.isfinite(val) and val >= 0.0) else None

disabled_tables = (
    "trace_log|text_log|metric_log|latency_log|error_log|asynchronous_metric_log|"
    "query_thread_log|query_views_log|query_metric_log|part_log|session_log|"
    "processors_profile_log|opentelemetry_span_log|asynchronous_insert_log|"
    "backup_log|s3queue_log|blob_storage_log|background_schedule_pool_log"
)
sql = (
    "SELECT name FROM system.tables WHERE database = 'system' "
    f"AND match(name, '^({disabled_tables})(_[0-9]+)?$') FORMAT TabSeparated"
)
tbl_proc = subprocess.run(
    [
        "docker", "exec", "brainsos-telemetry-clickhouse", "sh", "-c",
        'clickhouse-client --user "${CLICKHOUSE_USER:-default}" --password "${CLICKHOUSE_PASSWORD:-}" --query "$1"',
        "_", sql,
    ],
    capture_output=True, text=True, check=True,
)
present = [ln.strip() for ln in tbl_proc.stdout.splitlines() if ln.strip()]
assert not present, f"Disabled ClickHouse diagnostic tables still present: {present}"

mem_lim = int(subprocess.run(
    ["docker", "inspect", "-f", "{{.HostConfig.Memory}}", "brainsos-telemetry-clickhouse"],
    capture_output=True, text=True, check=True,
).stdout.strip())
assert mem_lim > 0, f"ClickHouse HostConfig.Memory not set: {mem_lim}"

mem_perc_raw = subprocess.run(
    ["docker", "stats", "--no-stream", "--format", "{{.MemPerc}}", "brainsos-telemetry-clickhouse"],
    capture_output=True, text=True, check=True,
).stdout.strip()
mem_perc = parse_pct(mem_perc_raw)
assert mem_perc is not None, f"Unavailable ClickHouse MemPerc from docker stats: {mem_perc_raw!r}"
assert mem_perc < 50.0, f"ClickHouse RSS percentage too high: {mem_perc}%"
print(f"CLICKHOUSE_VERIFIED: mem_limit={mem_lim}, mem_perc={mem_perc:.2f}%")
PYEOF

# 8. Preserved Fleet, SOULs & Mail Ingress + doveadm user
test -f /opt/brainsos/data/settings/agents.yaml
test -f /opt/brainsos/data/settings/runners.yaml
test -f /opt/brainsos/data/agents/terrastella/SOUL.md
test -f /opt/brainsos/data/agents/ping/SOUL.md
test -f /opt/brainsos/data/runners/hermes/config.yaml

docker exec brainsos-app-mail-server doveadm user "${SUPERUSER_USERNAME}@${LOCAL_DOMAIN}" >/dev/null

MSG_ID="<coldboot-verify-$(date +%s)@brainsos.local>"
WEBHOOK_SECRET="$(grep -E '^MAIL_WEBHOOK_SECRET=' /opt/brainsos/.env 2>/dev/null | cut -d= -f2- | tr -d "\"'\r" || true)"
RESP="$(printf "From: admin@brainsos.local\r\nTo: ping@brainsos.local\r\nSubject: Coldboot Ping Test\r\nMessage-ID: %s\r\n\r\nping\r\n" "${MSG_ID}" \
  | curl -sf -X POST http://127.0.0.1:8000/api/v1/mail/inbound \
    -H "Content-Type: message/rfc822" \
    -H "X-Mail-Webhook-Secret: ${WEBHOOK_SECRET}" \
    --data-binary @-)"
printf '%s\n' "${RESP}" | grep -q "enqueued"
MAIL_REPLY_OK=false
for _ in $(seq 1 20); do
  if docker exec brainsos-app-mail-server sh -c '
    for f in /var/mail/vmail/admin/Maildir/new/* /var/mail/vmail/admin/Maildir/cur/*; do
      [ -f "$f" ] || continue
      if grep -qF "$1" "$f" && grep -qF "Re: Coldboot Ping Test" "$f"; then
        exit 0
      fi
    done
    exit 1
  ' _ "${MSG_ID}"; then
    MAIL_REPLY_OK=true
    break
  fi
  sleep 1
done
[ "${MAIL_REPLY_OK}" = true ]
echo "COLD_BOOT_FLEET_AND_MAIL_OK"
echo "TIER2_ALL_SSM_CHECKS_OK"
SSM_EOF

AUDIT_B64="$(ami_b64_encode_file "${SSM_AUDIT_SCRIPT}")"
ami_ssm_send_and_wait "${AWS_REGION}" "${INST_ID}" "${PYTHON_BIN}" "${AUDIT_B64}" 90 "args" \
  '[StandardOutputContent,StandardErrorContent]' \
  "${SUPERUSER_USERNAME}" "${LOCAL_DOMAIN}" "${PUBLIC_DNS}" "${WIZARD_JOB_ID}"
SSM_STATUS="${AMI_SSM_STATUS}"
SSM_OUT="${AMI_SSM_OUTPUT}"

printf '%s\n' "${SSM_OUT}" | grep -q "CONTAINERS_HEALTHY:" && CHK_CONTAINERS="passed" || CHK_CONTAINERS="failed"
printf '%s\n' "${SSM_OUT}" | grep -q "OPENBAO_VERIFIED" && CHK_OPENBAO="passed" || CHK_OPENBAO="failed"
printf '%s\n' "${SSM_OUT}" | grep -q "AUTHENTIK_CONFIG_VERIFIED:" && CHK_AUTHENTIK_CFG="passed" || CHK_AUTHENTIK_CFG="failed"
printf '%s\n' "${SSM_OUT}" | grep -q "SANDBOX_GATEWAY_VERIFIED" && CHK_SANDBOX_GW="passed" || CHK_SANDBOX_GW="failed"
printf '%s\n' "${SSM_OUT}" | grep -q "GITEA_VERIFIED" && CHK_GITEA="passed" || CHK_GITEA="failed"
printf '%s\n' "${SSM_OUT}" | grep -q "CLICKHOUSE_VERIFIED:" && CHK_CLICKHOUSE="passed" || CHK_CLICKHOUSE="failed"
printf '%s\n' "${SSM_OUT}" | grep -q "COLD_BOOT_FLEET_AND_MAIL_OK" && CHK_FLEET_MAIL="passed" || CHK_FLEET_MAIL="failed"

if [ "${SSM_STATUS}" != "Success" ] || ! printf '%s\n' "${SSM_OUT}" | grep -q "TIER2_ALL_SSM_CHECKS_OK"; then
  log_error "Tier 2 SSM subsystem audit failed on ${INST_ID} (status=${SSM_STATUS}):"
  printf '%s\n' "${SSM_OUT}" >&2
  exit 1
fi

log_success "All Tier 2 SSM subsystem checks passed (25/25 containers, OpenBao, Authentik, sandbox-gateway, Gitea, ClickHouse, fleet & mail)!"
emit_json_summary "true"

log_success "=============================================================================="
log_success "Tier 2 Cold-Boot AMI Verification PASSED!"
log_success "  AMI ID:            ${AMI_ID:-existing}"
log_success "  Instance ID:       ${INST_ID}"
log_success "  URL:               https://${PUBLIC_DNS}/"
log_success "  Operator Username: ${SUPERUSER_USERNAME}"
log_success "  Local Domain:      ${LOCAL_DOMAIN}"
log_success "  Wizard Job ID:     ${WIZARD_JOB_ID:-skipped}"
log_success "=============================================================================="
