#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Appliance First-Boot Provisioner & IMDSv2 Cloud-Init Engine
# Ticket #313 / #322 (Epic #309)
#
# Runs once on initial VM startup (before brainsos.service):
#   1. Queries AWS IMDSv2 for instance-id, hostname, IPs and region
#   2. Delegates secret generation to scripts/control/generate-env.sh (single
#      source of truth) so every secret is unique per instance
#   3. Applies appliance overrides: operator password = instance-id (AWS
#      Marketplace convention), independent service passwords, compose overlay,
#      Bedrock LiteLLM catalog, region, inference mode
#   4. Seeds the data/ tree and validates .venv via scripts/control/bootstrap-env.sh
#   5. Rebuilds the portal bundle for the real hostname (offline)
#   6. Marks the appliance initialized
# ==============================================================================

set -euo pipefail

# Visual styling
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

DRY_RUN=false
CHECK_MODE=false
SKIP_IMDS="${BRAINSOS_FIRSTBOOT_SKIP_IMDS:-false}"
SKIP_PORTAL="${BRAINSOS_FIRSTBOOT_SKIP_PORTAL:-false}"
MOUNT_ROOT="${BRAINSOS_MOUNT_ROOT:-}"
CLAIM_ACTIVE="${BRAINSOS_CLAIM_ACTIVE:-false}"
CLAIM_DOMAIN="${BRAINSOS_CLAIM_DOMAIN:-}"
USER_SUB_VAL="${BRAINSOS_USER_SUB:-}"
ORIGINAL_ARGS=("$@")

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --check)
      CHECK_MODE=true
      shift
      ;;
    --skip-imds)
      SKIP_IMDS=true
      shift
      ;;
    --skip-portal)
      SKIP_PORTAL=true
      shift
      ;;
    --mount-root)
      MOUNT_ROOT="${2:?--mount-root requires a path}"
      shift 2
      ;;
    --claim)
      CLAIM_ACTIVE=true
      shift
      ;;
    --domain)
      CLAIM_DOMAIN="${2:?--domain requires an FQDN}"
      shift 2
      ;;
    --user-sub)
      USER_SUB_VAL="${2:?--user-sub requires a value}"
      shift 2
      ;;
    -h|--help)
      cat <<EOF
brainsOS Appliance First-Boot Provisioner (Tickets #313 / #322 / #382)

Usage:
  ./packages/brainsOS-appliance/scripts/firstboot.sh [OPTIONS]

Options:
  --dry-run             Simulate first-boot execution without writing .env or disabling service
  --check               Verify if first-boot initialization has been performed
  --skip-imds           Do not query EC2 instance metadata (baremetal / tests)
  --skip-portal         Do not rebuild the portal bundle
  --mount-root <path>   Mount root for persistent user EBS volume (e.g. /mnt/brainsos-data)
  --claim               Claim mode (invoked by claim-user-volume.sh; overrides warm-standby marker)
  --domain <fqdn>       Explicit domain override (takes precedence over IMDS/user-data)
  --user-sub <sub>      External user/tenant subject identifier (stored as BRAINSOS_USER_SUB)
  -h, --help            Show this help message

Environment:
  BRAINSOS_REPO_ROOT                 Override repository root (tests)
  BRAINSOS_MOUNT_ROOT                Same as --mount-root
  BRAINSOS_WARM_STANDBY              Exit 0 before generating .env or starting services
  BRAINSOS_CLAIM_ACTIVE              Same as --claim
  BRAINSOS_CLAIM_DOMAIN              Same as --domain
  BRAINSOS_USER_SUB                  Same as --user-sub
  BRAINSOS_FIRSTBOOT_SKIP_IMDS       Same as --skip-imds
  BRAINSOS_FIRSTBOOT_SKIP_PORTAL     Same as --skip-portal
  BRAINSOS_FIRSTBOOT_SKIP_BOOTSTRAP  Skip data/ + .venv seeding (tests only)
EOF
      exit 0
      ;;
    *)
      # Ignore unrecognized cloud-init/caller flags instead of aborting boot on a fresh EC2 instance.
      shift
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${BRAINSOS_REPO_ROOT:-}"
if [ -z "${REPO_ROOT}" ]; then
  REPO_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)"
fi
if [ -z "${REPO_ROOT}" ]; then
  REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
fi

# Self-contained Python + CSPRNG helper (defined inline rather than sourcing scripts/lib/ so
# standalone unit-test harnesses copying firstboot.sh with shutil.copy2 work unmodified).
PYTHON_BIN="${REPO_ROOT}/.venv/bin/python"
[ ! -x "${PYTHON_BIN}" ] && PYTHON_BIN="$(command -v python3 || echo python3)"
gen_hex() {
  local bytes="${1:-32}"
  "${PYTHON_BIN}" -c "import secrets, sys; print(secrets.token_hex(int(sys.argv[1])))" "${bytes}" 2>/dev/null \
    || openssl rand -hex "${bytes}"
}

MOUNT_ROOT="${MOUNT_ROOT%/}"
if [ -n "${MOUNT_ROOT}" ]; then
  TARGET_ENV="${MOUNT_ROOT}/.env"
  INIT_FLAG="${MOUNT_ROOT}/.brainsos-initialized"
  TARGET_DATA_DIR="${BRAINSOS_DATA_DIR:-${MOUNT_ROOT}/data}"
else
  TARGET_ENV="${REPO_ROOT}/.env"
  INIT_FLAG="${REPO_ROOT}/.brainsos-initialized"
  TARGET_DATA_DIR="${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}"
fi
GENERATE_ENV="${REPO_ROOT}/scripts/control/generate-env.sh"

if [ "${CHECK_MODE}" = true ]; then
  if [ -f "${INIT_FLAG}" ] || [ -f "${REPO_ROOT}/.brainsos-initialized" ]; then
    log_success "Appliance is initialized (${INIT_FLAG} present)."
    exit 0
  else
    log_info "Appliance has not been initialized yet (${INIT_FLAG} not found)."
    exit 1
  fi
fi

if [ -f "${INIT_FLAG}" ] && [ "${DRY_RUN}" = false ]; then
  if [ -n "${MOUNT_ROOT}" ]; then
    [ -f "${TARGET_ENV}" ] && ln -sfn "${TARGET_ENV}" "${REPO_ROOT}/.env"
    ln -sfn "${INIT_FLAG}" "${REPO_ROOT}/.brainsos-initialized"
  fi
  log_info "Appliance already initialized at $(cat "${INIT_FLAG}"). Exiting."
  exit 0
fi

log_info "Starting brainsOS first-boot cloud-init sequence..."

# ------------------------------------------------------------------------------
# 1. AWS EC2 IMDSv2 Metadata Query
# ------------------------------------------------------------------------------
IMDS_TOKEN=""
INSTANCE_ID=""
PUBLIC_HOSTNAME=""
LOCAL_IPV4=""
PUBLIC_IPV4=""
AWS_REGION_DETECTED=""

imds_get() {
  curl -s -f -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" \
    "http://169.254.169.254/latest/meta-data/$1" --connect-timeout 2 --max-time 3 2>/dev/null || true
}

if [ "${SKIP_IMDS}" != true ] && command -v curl >/dev/null 2>&1; then
  log_info "Querying instance metadata via token-based IMDSv2..."
  IMDS_TOKEN="$(curl -s -f -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 21600" \
    --connect-timeout 2 --max-time 3 2>/dev/null || true)"
fi

INSTANCE_NAME_TAG=""
if [ -n "${IMDS_TOKEN}" ]; then
  log_success "Acquired IMDSv2 session token from AWS EC2 metadata service."
  INSTANCE_ID="$(imds_get instance-id)"
  PUBLIC_HOSTNAME="$(imds_get public-hostname)"
  LOCAL_IPV4="$(imds_get local-ipv4)"
  PUBLIC_IPV4="$(imds_get public-ipv4)"
  AWS_REGION_DETECTED="$(imds_get placement/region)"
  INSTANCE_NAME_TAG="$(imds_get tags/instance/Name)"
  USER_DATA="$(curl -s -f -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" \
    "http://169.254.169.254/latest/user-data" --connect-timeout 2 --max-time 3 2>/dev/null || true)"
else
  log_info "IMDSv2 not available (baremetal, offline, local virtualization or --skip-imds)."
  USER_DATA=""
fi

# Test hooks / non-EC2 overrides
[ -n "${BRAINSOS_FIRSTBOOT_INSTANCE_ID:-}" ] && INSTANCE_ID="${BRAINSOS_FIRSTBOOT_INSTANCE_ID}"
[ -n "${BRAINSOS_FIRSTBOOT_PUBLIC_IPV4:-}" ] && PUBLIC_IPV4="${BRAINSOS_FIRSTBOOT_PUBLIC_IPV4}"
[ -n "${BRAINSOS_FIRSTBOOT_NAME_TAG:-}" ] && INSTANCE_NAME_TAG="${BRAINSOS_FIRSTBOOT_NAME_TAG}"
if [ -n "${BRAINSOS_FIRSTBOOT_USER_DATA_FILE:-}" ] && [ -f "${BRAINSOS_FIRSTBOOT_USER_DATA_FILE}" ]; then
  USER_DATA="$(cat "${BRAINSOS_FIRSTBOOT_USER_DATA_FILE}")"
fi

if [ -n "${USER_DATA}" ] && printf '%s\n' "${USER_DATA}" | grep -qE "BRAINSOS_PACKER_BUILD[=:][[:space:]]*true"; then
  log_info "Packer build marker (BRAINSOS_PACKER_BUILD=true) detected in User Data — skipping firstboot.sh."
  exit 0
fi

# ------------------------------------------------------------------------------
# 1b. Optional bring-your-own-domain settings from EC2 user-data (#323)
#     Only these KEY=VALUE lines are honoured; everything else (cloud-config,
#     scripts) is ignored. Example user-data:
#       BRAINSOS_DOMAIN=brainsos.example.com
#       ACME_EMAIL=ops@example.com
#       BRAINSOS_TLS_MODE=acme        # or route53
# ------------------------------------------------------------------------------
strip_value() { local v="${1%%#*}"; printf '%s' "${v}" | tr -d "\"' \r"; }
normalize_url_host() {
  local raw="$1"
  raw="${raw#http://}"
  raw="${raw#https://}"
  raw="${raw%%/*}"
  raw="${raw%%:*}"
  printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d ' '
}

UD_DOMAIN=""
UD_URL=""
UD_LOCAL_DOMAIN=""
UD_BASE_DOMAIN=""
UD_ROUTE53_ZONE_ID=""
UD_ROUTE53_FORCE="false"
UD_ADMIN_USERNAME=""
UD_ACME_EMAIL=""
UD_TLS_MODE=""
UD_AUTO_PULL=""
UD_GIT_BRANCH=""
UD_WARM_STANDBY="$(printf '%s' "${BRAINSOS_WARM_STANDBY:-}" | tr '[:upper:]' '[:lower:]')"
if [ -n "${USER_DATA}" ]; then
  while IFS= read -r ud_line; do
    ud_trimmed="${ud_line#"${ud_line%%[![:space:]]*}"}"
    case "${ud_trimmed}" in
      BRAINSOS_WARM_STANDBY=*|BRAINSOS_WARM_STANDBY:*)
        val="${ud_trimmed#BRAINSOS_WARM_STANDBY[=:]}"
        UD_WARM_STANDBY="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      warm_standby:*)
        val="${ud_trimmed#warm_standby:}"
        UD_WARM_STANDBY="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      BRAINSOS_URL=*|BRAINSOS_URL:*)
        val="${ud_trimmed#BRAINSOS_URL[=:]}"
        UD_URL="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      url:*)
        val="${ud_trimmed#url:}"
        UD_URL="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      BRAINSOS_LOCAL_DOMAIN=*|BRAINSOS_LOCAL_DOMAIN:*)
        val="${ud_trimmed#BRAINSOS_LOCAL_DOMAIN[=:]}"
        UD_LOCAL_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      local_domain:*)
        val="${ud_trimmed#local_domain:}"
        UD_LOCAL_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      BRAINSOS_ADMIN_USERNAME=*|BRAINSOS_ADMIN_USERNAME:*)
        val="${ud_trimmed#BRAINSOS_ADMIN_USERNAME[=:]}"
        UD_ADMIN_USERNAME="$(strip_value "${val}")"
        ;;
      admin_username:*)
        val="${ud_trimmed#admin_username:}"
        UD_ADMIN_USERNAME="$(strip_value "${val}")"
        ;;
      BRAINSOS_DOMAIN=*|BRAINSOS_DOMAIN:*)
        val="${ud_trimmed#BRAINSOS_DOMAIN[=:]}"
        UD_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      domain:*)
        val="${ud_trimmed#domain:}"
        UD_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      ACME_EMAIL=*|ACME_EMAIL:*)
        val="${ud_trimmed#ACME_EMAIL[=:]}"
        UD_ACME_EMAIL="$(strip_value "${val}")"
        ;;
      email:*)
        val="${ud_trimmed#email:}"
        UD_ACME_EMAIL="$(strip_value "${val}")"
        ;;
      BRAINSOS_TLS_MODE=*|BRAINSOS_TLS_MODE:*)
        val="${ud_trimmed#BRAINSOS_TLS_MODE[=:]}"
        UD_TLS_MODE="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      tls_mode:*)
        val="${ud_trimmed#tls_mode:}"
        UD_TLS_MODE="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      BRAINSOS_AUTO_PULL=*|BRAINSOS_AUTO_PULL:*)
        val="${ud_trimmed#BRAINSOS_AUTO_PULL[=:]}"
        UD_AUTO_PULL="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      auto_pull:*)
        val="${ud_trimmed#auto_pull:}"
        UD_AUTO_PULL="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      BRAINSOS_GIT_BRANCH=*|BRAINSOS_GIT_BRANCH:*)
        val="${ud_trimmed#BRAINSOS_GIT_BRANCH[=:]}"
        UD_GIT_BRANCH="$(strip_value "${val}")"
        ;;
      git_branch:*)
        val="${ud_trimmed#git_branch:}"
        UD_GIT_BRANCH="$(strip_value "${val}")"
        ;;
      RECORD_NAME=*|RECORD_NAME:*)
        val="${ud_trimmed#RECORD_NAME[=:]}"
        UD_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      BRAINSOS_BASE_DOMAIN=*|BRAINSOS_BASE_DOMAIN:*)
        val="${ud_trimmed#BRAINSOS_BASE_DOMAIN[=:]}"
        UD_BASE_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      base_domain:*)
        val="${ud_trimmed#base_domain:}"
        UD_BASE_DOMAIN="$(normalize_url_host "$(strip_value "${val}")")"
        ;;
      BRAINSOS_ROUTE53_ZONE_ID=*|BRAINSOS_ROUTE53_ZONE_ID:*)
        val="${ud_trimmed#BRAINSOS_ROUTE53_ZONE_ID[=:]}"
        val="$(strip_value "${val}")"
        UD_ROUTE53_ZONE_ID="${val##*hostedzone/}"
        ;;
      route53_zone_id:*)
        val="${ud_trimmed#route53_zone_id:}"
        val="$(strip_value "${val}")"
        UD_ROUTE53_ZONE_ID="${val##*hostedzone/}"
        ;;
      HOSTED_ZONE_ID=*|HOSTED_ZONE_ID:*)
        val="${ud_trimmed#HOSTED_ZONE_ID[=:]}"
        val="$(strip_value "${val}")"
        UD_ROUTE53_ZONE_ID="${val##*hostedzone/}"
        ;;
      BRAINSOS_ROUTE53_FORCE=*|BRAINSOS_ROUTE53_FORCE:*)
        val="${ud_trimmed#BRAINSOS_ROUTE53_FORCE[=:]}"
        UD_ROUTE53_FORCE="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
      route53_force:*)
        val="${ud_trimmed#route53_force:}"
        UD_ROUTE53_FORCE="$(strip_value "${val}" | tr '[:upper:]' '[:lower:]')"
        ;;
    esac
  done <<< "${USER_DATA}"
fi

# Warm-standby mode (#382): park the VM with Docker warm, zero .env, zero data/,
# and brainsos-firstboot.service still enabled until claim-user-volume.sh runs.
CLAIM_ACTIVE_LC="$(printf '%s' "${CLAIM_ACTIVE}" | tr '[:upper:]' '[:lower:]')"
if [[ "${UD_WARM_STANDBY}" =~ ^(true|1|yes)$ ]] && [[ ! "${CLAIM_ACTIVE_LC}" =~ ^(true|1|yes)$ ]]; then
  log_info "Warm standby mode (BRAINSOS_WARM_STANDBY=true) detected — skipping .env generation, data seeding, and service initialization."
  exit 0
fi

# Explicit --domain override (used by claim-user-volume.sh) takes precedence over IMDS/user-data
if [ -n "${CLAIM_DOMAIN}" ]; then
  NORM_CLAIM_DOMAIN="$(normalize_url_host "$(strip_value "${CLAIM_DOMAIN}")")"
  if [ -n "${NORM_CLAIM_DOMAIN}" ]; then
    UD_DOMAIN="${NORM_CLAIM_DOMAIN}"
    UD_URL="${NORM_CLAIM_DOMAIN}"
  fi
fi

# ------------------------------------------------------------------------------
# 1c. Offline-First Golden AMI Boot (Opt-In GitHub Auto-Pull)
#     Disabled by default on Golden AMIs so launched instances boot 100%
#     self-contained from baked source and pre-built Portal SPA assets without
#     requiring outbound internet access to GitHub. Can be opted into via
#     BRAINSOS_AUTO_PULL=true in EC2 user-data or BRAINSOS_FIRSTBOOT_FORCE_PULL=true.
# ------------------------------------------------------------------------------
AUTO_PULL="false"
if [[ "${UD_AUTO_PULL}" =~ ^(true|1|yes)$ ]] || [[ "${BRAINSOS_FIRSTBOOT_FORCE_PULL:-false}" =~ ^(true|1|yes)$ ]]; then
  AUTO_PULL="true"
fi
if [[ "${BRAINSOS_FIRSTBOOT_SKIP_GIT_PULL:-false}" =~ ^(true|1|yes)$ ]]; then
  AUTO_PULL="false"
fi

if ! CURRENT_GIT_BRANCH="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null)" || [[ -z "${CURRENT_GIT_BRANCH}" ]]; then
  CURRENT_GIT_BRANCH="main"
fi
[ "${CURRENT_GIT_BRANCH}" = "HEAD" ] && CURRENT_GIT_BRANCH="main"
TARGET_GIT_BRANCH="${UD_GIT_BRANCH:-${CURRENT_GIT_BRANCH}}"

if [ "${AUTO_PULL}" = "true" ] && [ "${DRY_RUN}" = false ] && { [ "${SKIP_IMDS}" != true ] || [ "${BRAINSOS_FIRSTBOOT_FORCE_PULL:-false}" = true ]; }; then
  if [ -d "${REPO_ROOT}/.git" ] && command -v git >/dev/null 2>&1; then
    git config --system --add safe.directory "${REPO_ROOT}" 2>/dev/null || true
    BEFORE_SHA="$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null || true)"
    log_info "Checking origin/${TARGET_GIT_BRANCH} for latest source updates (current: ${BEFORE_SHA:0:12})..."
    if timeout 20 git -C "${REPO_ROOT}" fetch --quiet origin "${TARGET_GIT_BRANCH}" 2>/dev/null; then
      REMOTE_SHA="$(git -C "${REPO_ROOT}" rev-parse FETCH_HEAD 2>/dev/null || true)"
      if [ -n "${REMOTE_SHA}" ] && [ "${REMOTE_SHA}" != "${BEFORE_SHA}" ]; then
        log_info "Updating /opt/brainsos from ${BEFORE_SHA:0:12} -> ${REMOTE_SHA:0:12} (${TARGET_GIT_BRANCH})..."
        git -C "${REPO_ROOT}" checkout --quiet -B "${TARGET_GIT_BRANCH}" FETCH_HEAD 2>/dev/null || true
        git -C "${REPO_ROOT}" reset --hard FETCH_HEAD >/dev/null 2>&1 || true
        git -C "${REPO_ROOT}" update-ref "refs/remotes/origin/${TARGET_GIT_BRANCH}" "${REMOTE_SHA}" 2>/dev/null || true
        git -C "${REPO_ROOT}" branch --quiet --set-upstream-to="origin/${TARGET_GIT_BRANCH}" "${TARGET_GIT_BRANCH}" 2>/dev/null || true
        chmod +x "${REPO_ROOT}"/scripts/*/*.sh "${REPO_ROOT}"/packages/brainsOS-appliance/scripts/*.sh "${REPO_ROOT}"/docker/*/*.sh 2>/dev/null || true
        log_success "Updated appliance source tree to ${TARGET_GIT_BRANCH}@${REMOTE_SHA:0:12}."
        if command -v systemctl >/dev/null 2>&1; then
          systemctl restart brainsos-system-api.service 2>/dev/null || true
        fi
        if [ "${BRAINSOS_FIRSTBOOT_REEXEC:-false}" != "true" ]; then
          log_info "Re-executing updated firstboot.sh from ${REMOTE_SHA:0:12}..."
          export BRAINSOS_FIRSTBOOT_REEXEC=true
          exec "${REPO_ROOT}/packages/brainsOS-appliance/scripts/firstboot.sh" "${ORIGINAL_ARGS[@]}"
        fi
      else
        log_success "Appliance source tree is already up to date (${TARGET_GIT_BRANCH}@${BEFORE_SHA:0:12})."
      fi
    else
      log_warn "Could not reach origin to fetch ${TARGET_GIT_BRANCH} (offline or air-gapped); continuing with baked source."
    fi
  fi
fi

is_fqdn() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; }
is_ipv4() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }

# Fallback values if not on AWS EC2 (cryptographically random 128-bit token persisted 0600 atomically
# via same-directory temp file + chmod + mv -f so interrupted boots never leave a readable partial file).
BOOTSTRAP_TOKEN_FILE="${TARGET_DATA_DIR}/control_plane/bootstrap-token"
if [ -z "${INSTANCE_ID}" ]; then
  if [ -f "${BOOTSTRAP_TOKEN_FILE}" ]; then
    INSTANCE_ID="$(tr -d '[:space:]' < "${BOOTSTRAP_TOKEN_FILE}" 2>/dev/null || true)"
  fi
  if [ -z "${INSTANCE_ID}" ]; then
    _RAND_HEX="$(gen_hex 16)"
    INSTANCE_ID="bt-${_RAND_HEX}"
  fi
  if [ "${DRY_RUN}" != true ]; then
    mkdir -p "${TARGET_DATA_DIR}/control_plane"
    _BT_TMP="${BOOTSTRAP_TOKEN_FILE}.tmp.$$"
    printf '%s\n' "${INSTANCE_ID}" > "${_BT_TMP}"
    chmod 600 "${_BT_TMP}"
    mv -f "${_BT_TMP}" "${BOOTSTRAP_TOKEN_FILE}"
    chmod 600 "${BOOTSTRAP_TOKEN_FILE}"
  fi
fi

if [ -z "${PUBLIC_HOSTNAME}" ]; then
  if [ -n "${PUBLIC_IPV4}" ]; then
    PUBLIC_HOSTNAME="${PUBLIC_IPV4}"
  else
    PUBLIC_HOSTNAME="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo "appliance.local")"
  fi
fi

APPLIANCE_REGION="${AWS_REGION_DETECTED:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}"

# Primary external URL hostname: BRAINSOS_URL or BRAINSOS_DOMAIN from user-data,
# else BRAINSOS_BASE_DOMAIN + EC2 Name tag / short instance-id (#373), else EC2 public DNS / IP
SHORT_INSTANCE_ID="$(printf '%s' "${INSTANCE_ID}" | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
EFFECTIVE_UD_URL="${UD_URL:-${UD_DOMAIN}}"
if [ -z "${EFFECTIVE_UD_URL}" ] && [ -n "${UD_BASE_DOMAIN}" ] && is_fqdn "${UD_BASE_DOMAIN}"; then
  NAME_SLUG="$(printf '%s' "${INSTANCE_NAME_TAG}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//' | cut -c1-32)"
  if [ "${#NAME_SLUG}" -ge 2 ] && [ "${NAME_SLUG}" != "admin" ] && [ "${NAME_SLUG}" != "akadmin" ]; then
    EFFECTIVE_UD_URL="${NAME_SLUG}.${UD_BASE_DOMAIN}"
  else
    EFFECTIVE_UD_URL="${SHORT_INSTANCE_ID}.${UD_BASE_DOMAIN}"
  fi
  UD_DOMAIN="${EFFECTIVE_UD_URL}"
fi

APPLIANCE_DOMAIN="${PUBLIC_HOSTNAME}"
USERDATA_ROUTING="false"
if [ -n "${EFFECTIVE_UD_URL}" ]; then
  if is_fqdn "${EFFECTIVE_UD_URL}" || is_ipv4 "${EFFECTIVE_UD_URL}"; then
    APPLIANCE_DOMAIN="${EFFECTIVE_UD_URL}"
    if is_fqdn "${EFFECTIVE_UD_URL}" && [[ "${EFFECTIVE_UD_URL}" != *.amazonaws.com ]]; then
      USERDATA_ROUTING="true"
    fi
  else
    log_warn "Ignoring invalid BRAINSOS_URL/BRAINSOS_DOMAIN in user-data: '${EFFECTIVE_UD_URL}'"
  fi
fi
[ -n "${UD_ROUTE53_ZONE_ID}" ] && USERDATA_ROUTING="true"

# Internal unit local domain & hostname (#332): never default to ec2-*.compute-1.amazonaws.com
APPLIANCE_LOCAL_DOMAIN="local.brainsos.ai"
if [ -n "${UD_LOCAL_DOMAIN}" ]; then
  if is_fqdn "${UD_LOCAL_DOMAIN}"; then
    APPLIANCE_LOCAL_DOMAIN="${UD_LOCAL_DOMAIN}"
  else
    log_warn "Ignoring invalid BRAINSOS_LOCAL_DOMAIN in user-data: '${UD_LOCAL_DOMAIN}'"
  fi
elif [ -n "${UD_DOMAIN}" ] && is_fqdn "${UD_DOMAIN}" && [[ "${UD_DOMAIN}" != *.amazonaws.com ]]; then
  APPLIANCE_LOCAL_DOMAIN="${UD_DOMAIN}"
elif [ -n "${EFFECTIVE_UD_URL}" ] && is_fqdn "${EFFECTIVE_UD_URL}" && [[ "${EFFECTIVE_UD_URL}" != *.amazonaws.com ]]; then
  APPLIANCE_LOCAL_DOMAIN="${EFFECTIVE_UD_URL}"
elif [ -n "${UD_ADMIN_USERNAME}" ] && [ "${UD_ADMIN_USERNAME}" != "admin" ] && [[ "${UD_ADMIN_USERNAME}" =~ ^[a-zA-Z0-9._-]{2,64}$ ]]; then
  APPLIANCE_LOCAL_DOMAIN="$(printf '%s' "${UD_ADMIN_USERNAME}" | tr '[:upper:]' '[:lower:]').aws.cloud.brainsos.ai"
elif [ -n "${IMDS_TOKEN}" ]; then
  APPLIANCE_LOCAL_DOMAIN="admin.aws.cloud.brainsos.ai"
fi

APPLIANCE_ADMIN_USERNAME="admin"
if [ -n "${UD_ADMIN_USERNAME}" ]; then
  if [[ "${UD_ADMIN_USERNAME}" =~ ^[a-zA-Z0-9._-]{2,64}$ ]]; then
    APPLIANCE_ADMIN_USERNAME="${UD_ADMIN_USERNAME}"
  else
    log_warn "Ignoring invalid BRAINSOS_ADMIN_USERNAME in user-data: '${UD_ADMIN_USERNAME}'"
  fi
fi

# TLS mode: default to acme when Route 53 + custom domain is supplied via user-data (#373),
# unless internal CA was explicitly requested.
EFFECTIVE_TLS_MODE="${UD_TLS_MODE}"
if [ -z "${EFFECTIVE_TLS_MODE}" ] && [ -n "${UD_ROUTE53_ZONE_ID}" ] && is_fqdn "${APPLIANCE_DOMAIN}" && [[ "${APPLIANCE_DOMAIN}" != *.amazonaws.com ]]; then
  EFFECTIVE_TLS_MODE="acme"
fi

APEX_DOMAIN="$(printf '%s' "${APPLIANCE_DOMAIN}" | awk -F. '{if (NF>=2) print $(NF-1)"."$NF; else print $0}')"
DEFAULT_ACME_EMAIL="ops@${APEX_DOMAIN}"

TLS_MODE="internal"
ACME_EMAIL_VALUE=""
case "${EFFECTIVE_TLS_MODE}" in
  ""|internal) ;;
  acme|route53)
    if [ "${APPLIANCE_DOMAIN}" != "${EFFECTIVE_UD_URL}" ] || [ -z "${EFFECTIVE_UD_URL}" ]; then
      log_warn "BRAINSOS_TLS_MODE=${EFFECTIVE_TLS_MODE} requires a valid BRAINSOS_URL or BRAINSOS_DOMAIN in user-data; using internal CA."
    else
      CANDIDATE_EMAIL="${UD_ACME_EMAIL:-${DEFAULT_ACME_EMAIL}}"
      if [[ ! "${CANDIDATE_EMAIL}" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
        log_warn "BRAINSOS_TLS_MODE=${EFFECTIVE_TLS_MODE} requires a valid ACME_EMAIL in user-data; using internal CA."
      else
        TLS_MODE="${EFFECTIVE_TLS_MODE}"
        ACME_EMAIL_VALUE="${CANDIDATE_EMAIL}"
      fi
    fi
    ;;
  *)
    log_warn "Unknown BRAINSOS_TLS_MODE '${EFFECTIVE_TLS_MODE}' in user-data; using internal CA."
    ;;
esac

# ------------------------------------------------------------------------------
# 1d. Route 53 Dynamic DNS Registration on First Boot (#373)
#     Runs before brainsos.service starts Caddy so TLS-ALPN-01 / HTTP-01 resolves.
# ------------------------------------------------------------------------------
SYNC_DDNS_SCRIPT="${REPO_ROOT}/scripts/control/sync-route53-ddns.py"
LAST_SYNCED_IP=""

is_hex256() {
  [[ "${1:-}" =~ ^[0-9a-fA-F]{64}$ ]]
}

# Resolve/persist BRAINSOS_DDNS_OWNER_SECRET and export it BEFORE calling sync-route53-ddns.py
# so the EC2 Route 53 TXT ownership record matches the host secret file from boot #1.
DDNS_SECRET_FILE="${TARGET_DATA_DIR}/control_plane/ddns-owner-secret"
DDNS_OWNER_SECRET=""
if [ -f "${TARGET_ENV}" ]; then
  _ENV_DDNS_SECRET="$(grep -E '^BRAINSOS_DDNS_OWNER_SECRET=' "${TARGET_ENV}" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)"
  if is_hex256 "${_ENV_DDNS_SECRET}"; then
    DDNS_OWNER_SECRET="${_ENV_DDNS_SECRET}"
  fi
fi
if [ -z "${DDNS_OWNER_SECRET}" ] && [ -f "${DDNS_SECRET_FILE}" ]; then
  _FILE_DDNS_SECRET="$(tr -d '[:space:]' < "${DDNS_SECRET_FILE}" 2>/dev/null || true)"
  if is_hex256 "${_FILE_DDNS_SECRET}"; then
    DDNS_OWNER_SECRET="${_FILE_DDNS_SECRET}"
  fi
fi
if [ -z "${DDNS_OWNER_SECRET}" ] && is_hex256 "${BRAINSOS_DDNS_OWNER_SECRET:-}"; then
  DDNS_OWNER_SECRET="${BRAINSOS_DDNS_OWNER_SECRET}"
fi
if [ -z "${DDNS_OWNER_SECRET}" ]; then
  DDNS_OWNER_SECRET="$(gen_hex 32)"
fi
if [ "${DRY_RUN}" != true ]; then
  mkdir -p "${TARGET_DATA_DIR}/control_plane"
  _DDNS_TMP="${DDNS_SECRET_FILE}.tmp.$$"
  printf '%s\n' "${DDNS_OWNER_SECRET}" > "${_DDNS_TMP}"
  chmod 600 "${_DDNS_TMP}"
  mv -f "${_DDNS_TMP}" "${DDNS_SECRET_FILE}"
  chmod 600 "${DDNS_SECRET_FILE}"
  export BRAINSOS_DDNS_OWNER_SECRET="${DDNS_OWNER_SECRET}"
fi

if [ -n "${UD_ROUTE53_ZONE_ID}" ] && is_fqdn "${APPLIANCE_DOMAIN}" && [[ "${APPLIANCE_DOMAIN}" != *.amazonaws.com ]]; then
  if [ "${DRY_RUN}" = true ]; then
    log_info "[DRY-RUN] Would sync Route 53 A record: ${APPLIANCE_DOMAIN} -> ${PUBLIC_IPV4:-<public-ipv4>} (zone=${UD_ROUTE53_ZONE_ID})"
  elif [ -n "${PUBLIC_IPV4}" ] && is_ipv4 "${PUBLIC_IPV4}" && [ -f "${SYNC_DDNS_SCRIPT}" ]; then
    log_info "Synchronizing Route 53 A record (${APPLIANCE_DOMAIN} -> ${PUBLIC_IPV4})..."
    DDNS_FORCE_ARGS=()
    [[ "${UD_ROUTE53_FORCE}" =~ ^(true|1|yes)$ ]] && DDNS_FORCE_ARGS+=("--force")
    set +e
    "${PYTHON_BIN}" "${SYNC_DDNS_SCRIPT}" \
      --domain "${APPLIANCE_DOMAIN}" \
      --ip "${PUBLIC_IPV4}" \
      --zone-id "${UD_ROUTE53_ZONE_ID}" \
      --instance-id "${INSTANCE_ID}" \
      "${DDNS_FORCE_ARGS[@]}"
    DDNS_RC=$?
    set -e
    if [ "${DDNS_RC}" -eq 0 ]; then
      LAST_SYNCED_IP="${PUBLIC_IPV4}"
      log_success "Route 53 A record active: ${APPLIANCE_DOMAIN} -> ${PUBLIC_IPV4}"
    elif [ "${DDNS_RC}" -eq 2 ]; then
      FALLBACK_BASE="${UD_BASE_DOMAIN:-${APPLIANCE_DOMAIN#*.}}"
      FALLBACK_FQDN="${SHORT_INSTANCE_ID}.${FALLBACK_BASE}"
      log_warn "Domain ${APPLIANCE_DOMAIN} is already owned by another EC2 instance; falling back to ${FALLBACK_FQDN}..."
      if is_fqdn "${FALLBACK_FQDN}" && "${PYTHON_BIN}" "${SYNC_DDNS_SCRIPT}" \
        --domain "${FALLBACK_FQDN}" \
        --ip "${PUBLIC_IPV4}" \
        --zone-id "${UD_ROUTE53_ZONE_ID}" \
        --instance-id "${INSTANCE_ID}"; then
        APPLIANCE_DOMAIN="${FALLBACK_FQDN}"
        [ "${APPLIANCE_LOCAL_DOMAIN}" = "${EFFECTIVE_UD_URL}" ] && APPLIANCE_LOCAL_DOMAIN="${FALLBACK_FQDN}"
        LAST_SYNCED_IP="${PUBLIC_IPV4}"
        log_success "Fallback Route 53 A record active: ${APPLIANCE_DOMAIN} -> ${PUBLIC_IPV4}"
      fi
    else
      log_warn "Route 53 DNS sync returned code ${DDNS_RC}; continuing first-boot sequence."
    fi
  fi
fi

# Bare-IP site addresses (internal CA), excluding the primary hostname itself
IP_SITES=""
for ip in "${PUBLIC_IPV4}" "${LOCAL_IPV4}"; do
  if [ -n "${ip}" ] && is_ipv4 "${ip}" && [ "${ip}" != "${APPLIANCE_DOMAIN}" ]; then
    case " ${IP_SITES} " in *" ${ip} "*) ;; *) IP_SITES="${IP_SITES:+${IP_SITES} }${ip}" ;; esac
  fi
done
[ -z "${IP_SITES}" ] && IP_SITES="127.0.0.1"

log_info "Instance ID:     ${INSTANCE_ID}"
log_info "Public Hostname: ${PUBLIC_HOSTNAME}"
log_info "External URL:    ${APPLIANCE_DOMAIN}"
log_info "Local Domain:    ${APPLIANCE_LOCAL_DOMAIN}"
log_info "Admin Username:  ${APPLIANCE_ADMIN_USERNAME}"
log_info "TLS Mode:        ${TLS_MODE}"
log_info "IP Sites:        ${IP_SITES}"
log_info "Local IPv4:      ${LOCAL_IPV4:-unknown}"
log_info "AWS Region:      ${APPLIANCE_REGION}"

case "${APPLIANCE_REGION}" in
  us-*) ;;
  *)
    log_warn "Region ${APPLIANCE_REGION} is outside the US: config/litellm/config.bedrock.yaml uses 'us.' cross-region"
    log_warn "inference profiles. Adjust model IDs (eu./apac./global.) per 'aws bedrock list-inference-profiles'."
    ;;
esac

if [ "${DRY_RUN}" = true ]; then
  log_info "[DRY-RUN] Would run: ${GENERATE_ENV} --non-interactive --domain ${APPLIANCE_DOMAIN} --mail-domain ${APPLIANCE_LOCAL_DOMAIN} --data-dir ${TARGET_DATA_DIR} --force-passwords --no-rebuild"
  log_info "[DRY-RUN] Would write appliance overrides to ${TARGET_ENV}:"
  log_info "[DRY-RUN] BRAINSOS_INSTANCE_ID=${INSTANCE_ID}"
  log_info "[DRY-RUN] BRAINSOS_DATA_DIR=${TARGET_DATA_DIR}"
  if [ -n "${MOUNT_ROOT}" ]; then
    log_info "[DRY-RUN] BRAINSOS_MOUNT_ROOT=${MOUNT_ROOT}"
  fi
  if [ -n "${USER_SUB_VAL}" ]; then
    log_info "[DRY-RUN] BRAINSOS_USER_SUB=${USER_SUB_VAL}"
  fi
  log_info "[DRY-RUN] BRAINSOS_BOOTSTRAP_TOKEN=${INSTANCE_ID}"
  log_info "[DRY-RUN] BRAINSOS_ADMIN_USERNAME=${APPLIANCE_ADMIN_USERNAME}"
  log_info "[DRY-RUN] BRAINSOS_ADMIN_PASSWORD=<auto-generated-192bit>"
  log_info "[DRY-RUN] AUTHENTIK_BOOTSTRAP_PASSWORD=<auto-generated-192bit>"
  log_info "[DRY-RUN] BRAINSOS_AUTO_PULL_ON_BOOT=${AUTO_PULL}"
  log_info "[DRY-RUN] BRAINSOS_URL=${APPLIANCE_DOMAIN}"
  log_info "[DRY-RUN] BRAINSOS_LOCAL_DOMAIN=${APPLIANCE_LOCAL_DOMAIN}"
  log_info "[DRY-RUN] BRAINSOS_MAIL_DOMAIN=${APPLIANCE_LOCAL_DOMAIN}"
  log_info "[DRY-RUN] BRAINSOS_DOMAIN=${APPLIANCE_DOMAIN}"
  log_info "[DRY-RUN] BRAINSOS_WIZARD_COMPLETED=false"
  log_info "[DRY-RUN] BRAINSOS_USERDATA_ROUTING=${USERDATA_ROUTING}"
  if [ -n "${UD_ROUTE53_ZONE_ID}" ]; then
    log_info "[DRY-RUN] BRAINSOS_ROUTE53_ZONE_ID=${UD_ROUTE53_ZONE_ID}"
  fi
  log_info "[DRY-RUN] BRAINSOS_DDNS_OWNER_SECRET=<auto-generated-256bit>"
  log_info "[DRY-RUN] CADDY_INGRESS_TOKEN=<auto-generated-256bit>"
  log_info "[DRY-RUN] GITEA_SECRET_KEY=<auto-generated-256bit>"
  log_info "[DRY-RUN] GITEA_INTERNAL_TOKEN=<auto-generated-256bit>"
  log_info "[DRY-RUN] TOOL_EGRESS_PROXY_SECRET=<auto-generated-256bit>"
  log_info "[DRY-RUN] CADDYFILE=Caddyfile.appliance BRAINSOS_TLS_MODE=${TLS_MODE} BRAINSOS_IP_SITES=${IP_SITES}"
  if [ -n "${ACME_EMAIL_VALUE}" ]; then
    log_info "[DRY-RUN] ACME_EMAIL=${ACME_EMAIL_VALUE}"
  fi
  log_info "[DRY-RUN] COMPOSE_FILE=${REPO_ROOT}/docker-compose.yml:${REPO_ROOT}/docker/compose/compose.appliance.yml"
  log_info "[DRY-RUN] LITELLM_CONFIG=${REPO_ROOT}/config/litellm/config.bedrock.yaml"
  log_info "[DRY-RUN] Would run: ${REPO_ROOT}/scripts/control/bootstrap-env.sh --data-dir ${TARGET_DATA_DIR} --skip-images --skip-portal --skip-models"
  log_info "[DRY-RUN] Would touch ${INIT_FLAG}"
  exit 0
fi

# ------------------------------------------------------------------------------
# 2. Canonical Secret Generation (generate-env.sh is the single source of truth)
# ------------------------------------------------------------------------------
if [ -n "${MOUNT_ROOT}" ]; then
  mkdir -p "${MOUNT_ROOT}" "${TARGET_DATA_DIR}"
fi

if [ -f "${TARGET_ENV}" ]; then
  log_info "Existing .env detected at ${TARGET_ENV}; preserving configuration (no secret regeneration)."
  _EXISTING_DDNS_SECRET="$(grep -E '^BRAINSOS_DDNS_OWNER_SECRET=' "${TARGET_ENV}" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)"
  if ! is_hex256 "${_EXISTING_DDNS_SECRET}"; then
    "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${TARGET_ENV}" \
      "BRAINSOS_DDNS_OWNER_SECRET=${DDNS_OWNER_SECRET}"
    chmod 600 "${TARGET_ENV}"
  fi
  for _sec_key in CADDY_INGRESS_TOKEN GITEA_SECRET_KEY GITEA_INTERNAL_TOKEN TOOL_EGRESS_PROXY_SECRET AUTH_OPENBAO_CLIENT_SECRET AUTH_LITELLM_CLIENT_SECRET AUTH_LANGFUSE_CLIENT_SECRET LENS_ADMIN_TOKEN LENS_GATEWAY_SECRET LITELLM_LENS_SERVICE_TOKEN; do
    _existing_val="$(grep -E "^${_sec_key}=" "${TARGET_ENV}" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)"
    if [ -z "${_existing_val}" ] || [[ "${_existing_val}" == brainsos_gitea_* ]] || [[ "${_existing_val}" == tool_egress_proxy_secret* ]] || [[ "${_existing_val}" == brainsos_openbao_secret* ]] || [[ "${_existing_val}" == brainsos_litellm_secret* ]] || [[ "${_existing_val}" == brainsos_langfuse_secret* ]] || [[ "${_existing_val}" == brainsos_lens_* ]] || [[ "${_existing_val}" == auth_*_client_secret* ]] || [[ "${_existing_val}" == *change_me* ]] || [[ "${_existing_val}" == *change-me* ]]; then
      _new_val="$(gen_hex 32)"
      "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${TARGET_ENV}" "${_sec_key}=${_new_val}"
      chmod 600 "${TARGET_ENV}"
    fi
  done
  _lens_ch_val="$(grep -E '^LENS_CLICKHOUSE_PASSWORD=' "${TARGET_ENV}" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)"
  if [ -z "${_lens_ch_val}" ] || [[ "${_lens_ch_val}" == lens_clickhouse_password* ]] || [[ "${_lens_ch_val}" == *change_me* ]] || [[ "${_lens_ch_val}" == *change-me* ]]; then
    _new_lens_ch="$(gen_hex 20)"
    "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${TARGET_ENV}" "LENS_CLICKHOUSE_PASSWORD=${_new_lens_ch}"
    chmod 600 "${TARGET_ENV}"
  fi
  _ch_val="$(grep -E '^CLICKHOUSE_PASSWORD=' "${TARGET_ENV}" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)"
  if [ -z "${_ch_val}" ] || [ "${_ch_val}" = "clickhouse" ] || [[ "${_ch_val}" == *change_me* ]]; then
    _new_ch="$(gen_hex 20)"
    "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${TARGET_ENV}" "CLICKHOUSE_PASSWORD=${_new_ch}"
    chmod 600 "${TARGET_ENV}"
  fi
  for _mail_key in ADMIN_MAIL_PASSWORD OPERATOR_MAIL_PASSWORD TERRASTELLA_MAIL_PASSWORD BAWTFORD_MAIL_PASSWORD MARVIN_MAIL_PASSWORD PING_MAIL_PASSWORD CLAUDE_MAIL_PASSWORD GPT_MAIL_PASSWORD; do
    _m_val="$(grep -E "^${_mail_key}=" "${TARGET_ENV}" | head -n 1 | cut -d'=' -f2- | tr -d '"' | tr -d "'" | tr -d '[:space:]' || true)"
    if [ -z "${_m_val}" ] || [[ "${_m_val}" == *change_me* ]] || [[ "${_m_val}" == brainsos_* ]]; then
      _new_m="$(gen_hex 16)"
      "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${TARGET_ENV}" "${_mail_key}=${_new_m}"
      chmod 600 "${TARGET_ENV}"
    fi
  done
  if [ -n "${MOUNT_ROOT}" ]; then
    ln -sfn "${TARGET_ENV}" "${REPO_ROOT}/.env"
  fi
else
  if [ ! -x "${GENERATE_ENV}" ]; then
    log_error "Canonical environment generator not found or not executable: ${GENERATE_ENV}"
    exit 1
  fi
  log_info "Generating unique per-instance secrets via scripts/control/generate-env.sh..."
  BRAINSOS_REPO_ROOT="${REPO_ROOT}" BRAINSOS_ENV_FILE="${TARGET_ENV}" "${GENERATE_ENV}" --non-interactive \
    --domain "${APPLIANCE_DOMAIN}" \
    --mail-domain "${APPLIANCE_LOCAL_DOMAIN}" \
    --data-dir "${TARGET_DATA_DIR}" \
    --force-passwords \
    --no-rebuild </dev/null

  # --------------------------------------------------------------------------
  # 3. Appliance Overrides
  # --------------------------------------------------------------------------
  gen_secret() { gen_hex "${1:-20}"; }

  ADMIN_EMAIL_DEFAULT="${APPLIANCE_ADMIN_USERNAME}@${APPLIANCE_LOCAL_DOMAIN}"
  if [[ "${ADMIN_EMAIL_DEFAULT}" == *.local ]]; then
    ADMIN_EMAIL_DEFAULT="${APPLIANCE_ADMIN_USERNAME}@brainsos.ai"
  fi

  APPLIANCE_OVERRIDES=(
    "BRAINSOS_APPLIANCE=true"
    "BRAINSOS_STAGE=aws"
    "BRAINSOS_INSTANCE_ID=${INSTANCE_ID}"
    "BRAINSOS_DATA_DIR=${TARGET_DATA_DIR}"
    # Pre-wizard one-time bootstrap token & independent random initial credentials (#405 HIGH-3)
    "BRAINSOS_BOOTSTRAP_TOKEN=${INSTANCE_ID}"
    "BRAINSOS_ADMIN_USERNAME=${APPLIANCE_ADMIN_USERNAME}"
    "BRAINSOS_ADMIN_EMAIL=${ADMIN_EMAIL_DEFAULT}"
    "BRAINSOS_ADMIN_PASSWORD=$(gen_secret 24)"
    "BRAINSOS_INSTANCE_ADMIN_PASSWORD=$(gen_secret 24)"
    "AUTHENTIK_BOOTSTRAP_PASSWORD=$(gen_secret 24)"
    "AUTHENTIK_BOOTSTRAP_EMAIL=${ADMIN_EMAIL_DEFAULT}"
    "LANGFUSE_INIT_USER_EMAIL=${ADMIN_EMAIL_DEFAULT}"
    # Independent service credentials (never derived from the instance-id)
    "CODE_SERVER_PASSWORD=$(gen_secret 16)"
    "TOOL_EGRESS_WEB_PASSWORD=$(gen_secret 16)"
    "TOOL_EGRESS_REQUIRE_PROXY_AUTH=true"
    "TOOL_EGRESS_PROXY_SECRET=$(gen_secret 32)"
    "ADMIN_MAIL_PASSWORD=$(gen_secret 16)"
    "OPERATOR_MAIL_PASSWORD=$(gen_secret 16)"
    "LANGFUSE_INIT_USER_PASSWORD=$(gen_secret 16)"
    # Secrets with hardcoded compose fallbacks that are not in .env.example
    "CLICKHOUSE_PASSWORD=$(gen_secret 20)"
    "AUTH_LITELLM_CLIENT_SECRET=$(gen_secret 32)"
    "AUTH_LANGFUSE_CLIENT_SECRET=$(gen_secret 32)"
    # Appliance topology: every 'docker compose' call inherits the lockdown overlay
    "COMPOSE_FILE=${REPO_ROOT}/docker-compose.yml:${REPO_ROOT}/docker/compose/compose.appliance.yml"
    # Ambient-IAM Bedrock catalog; no host Ollama on the appliance
    "LITELLM_CONFIG=${REPO_ROOT}/config/litellm/config.bedrock.yaml"
    "BRAINSOS_CORE_MODEL=brainsos-core"
    "OLLAMA_ENABLED=false"
    "AWS_REGION=${APPLIANCE_REGION}"
    "AWS_DEFAULT_REGION=${APPLIANCE_REGION}"
    # Ingress (#323 / #332): BRAINSOS_URL for external web access, BRAINSOS_LOCAL_DOMAIN for internal identity & mail
    "BRAINSOS_URL=${APPLIANCE_DOMAIN}"
    "BRAINSOS_LOCAL_DOMAIN=${APPLIANCE_LOCAL_DOMAIN}"
    "BRAINSOS_MAIL_DOMAIN=${APPLIANCE_LOCAL_DOMAIN}"
    "BRAINSOS_DOMAIN=${APPLIANCE_DOMAIN}"
    "BRAINSOS_WIZARD_COMPLETED=false"
    "BRAINSOS_USERDATA_ROUTING=${USERDATA_ROUTING}"
    "BRAINSOS_ROUTE53_ZONE_ID=${UD_ROUTE53_ZONE_ID}"
    "BRAINSOS_ROUTE53_FORCE=${UD_ROUTE53_FORCE}"
    "BRAINSOS_DDNS_OWNER_SECRET=${DDNS_OWNER_SECRET}"
    "BRAINSOS_LAST_SYNCED_IP=${LAST_SYNCED_IP}"
    "AUTHENTIK_COOKIE_DOMAIN="
    "CADDYFILE=Caddyfile.appliance"
    "BRAINSOS_TLS_MODE=${TLS_MODE}"
    "BRAINSOS_IP_SITES=${IP_SITES}"
    "NEXTAUTH_URL=https://${APPLIANCE_DOMAIN}"
    "BRAINSOS_SYSTEM_API_PORT=8010"
    "BRAINSOS_AUTO_PULL_ON_BOOT=${AUTO_PULL}"
    "BRAINSOS_GIT_BRANCH=${TARGET_GIT_BRANCH}"
  )
  if [ -n "${MOUNT_ROOT}" ]; then
    APPLIANCE_OVERRIDES+=("BRAINSOS_MOUNT_ROOT=${MOUNT_ROOT}")
  fi
  if [ -n "${USER_SUB_VAL}" ]; then
    APPLIANCE_OVERRIDES+=("BRAINSOS_USER_SUB=${USER_SUB_VAL}")
  fi
  if [ -n "${ACME_EMAIL_VALUE}" ]; then
    APPLIANCE_OVERRIDES+=("ACME_EMAIL=${ACME_EMAIL_VALUE}")
  fi

  "${REPO_ROOT}/scripts/control/env-upsert.sh" --file "${TARGET_ENV}" \
    --section "Appliance Overrides (written by packages/brainsOS-appliance/scripts/firstboot.sh)" \
    "${APPLIANCE_OVERRIDES[@]}"
  chmod 600 "${TARGET_ENV}"
  if [ -n "${MOUNT_ROOT}" ]; then
    ln -sfn "${TARGET_ENV}" "${REPO_ROOT}/.env"
  fi
  log_success "Wrote appliance .env with unique secrets and strict 0600 permissions."
fi

# ------------------------------------------------------------------------------
# 3b. Synchronize Host Linux OS 'admin' & Superuser Accounts (#332)
# ------------------------------------------------------------------------------
sync_linux_admin_accounts() {
  if [ "$(uname -s)" != "Linux" ] || [ "$(id -u)" -ne 0 ]; then
    return 0
  fi

  local su_user="${UD_ADMIN_USERNAME:-}"
  local su_pass="${BRAINSOS_SUPERUSER_PASSWORD:-}"

  if ! id -u admin >/dev/null 2>&1; then
    useradd -m -s /bin/bash admin 2>/dev/null || true
  fi
  usermod -aG sudo,docker admin 2>/dev/null || usermod -aG sudo admin 2>/dev/null || true
  if command -v passwd >/dev/null 2>&1; then
    # Lock local password auth for `admin` so login relies exclusively on EC2 SSH keys or AWS SSM.
    passwd -l admin 2>/dev/null || true
  fi
  if [ -d /home/admin ]; then
    grep -q "cd ${REPO_ROOT}" /home/admin/.bashrc 2>/dev/null || printf '\ncd %s 2>/dev/null || true\n' "${REPO_ROOT}" >> /home/admin/.bashrc
    chown -R admin:admin /home/admin 2>/dev/null || true
  fi

  local sudoers_file="/etc/sudoers.d/90-brainsos-admin"
  if [ -d /etc/sudoers.d ]; then
    {
      echo "# Managed by brainsOS firstboot.sh / set-domain.sh (#332)"
      echo "admin ALL=(ALL:ALL) ALL"
      if [ -n "${su_user}" ] && [ "${su_user}" != "admin" ] && [ "${su_user}" != "root" ]; then
        echo "${su_user} ALL=(ALL:ALL) ALL"
      fi
    } > "${sudoers_file}" 2>/dev/null || true
    chmod 0440 "${sudoers_file}" 2>/dev/null || true
  fi

  if [ -n "${su_user}" ] && [ "${su_user}" != "admin" ] && [ "${su_user}" != "root" ]; then
    if ! id -u "${su_user}" >/dev/null 2>&1; then
      useradd -m -s /bin/bash "${su_user}" 2>/dev/null || true
    fi
    usermod -aG sudo,docker "${su_user}" 2>/dev/null || usermod -aG sudo "${su_user}" 2>/dev/null || true
    if [ -n "${su_pass}" ] && command -v chpasswd >/dev/null 2>&1; then
      printf '%s:%s\n' "${su_user}" "${su_pass}" | chpasswd 2>/dev/null || true
    fi
    if [ -d "/home/${su_user}" ]; then
      grep -q "cd ${REPO_ROOT}" "/home/${su_user}/.bashrc" 2>/dev/null || printf '\ncd %s 2>/dev/null || true\n' "${REPO_ROOT}" >> "/home/${su_user}/.bashrc"
      chown -R "${su_user}:${su_user}" "/home/${su_user}" 2>/dev/null || true
    fi
  fi
  log_success "Locked Linux OS 'admin' password login (passwd -l admin; SSH/SSM only)."
}

sync_linux_admin_accounts

# ------------------------------------------------------------------------------
# 4. Per-Instance Data Tree & Python Environment
#    bootstrap-env.sh preserves the .env written above, scaffolds data/ and
#    seeds default settings/agents/runners/skills. Failure is fatal so that
#    brainsos.service (Requires=brainsos-firstboot.service) never starts on a
#    half-provisioned host.
# ------------------------------------------------------------------------------
BOOTSTRAP_ENV="${REPO_ROOT}/scripts/control/bootstrap-env.sh"
if [ "${BRAINSOS_FIRSTBOOT_SKIP_BOOTSTRAP:-false}" != true ]; then
  if [ ! -x "${BOOTSTRAP_ENV}" ]; then
    log_error "Bootstrap script not found or not executable: ${BOOTSTRAP_ENV}"
    exit 1
  fi
  log_info "Seeding per-instance data tree via scripts/control/bootstrap-env.sh..."
  BOOTSTRAP_ARGS=(--data-dir "${TARGET_DATA_DIR}" --skip-images --skip-portal --skip-models)
  if [ -n "${MOUNT_ROOT}" ]; then
    BOOTSTRAP_ARGS+=(--mount-root "${MOUNT_ROOT}")
  fi
  BRAINSOS_REPO_ROOT="${REPO_ROOT}" "${BOOTSTRAP_ENV}" "${BOOTSTRAP_ARGS[@]}" </dev/null
fi

# ------------------------------------------------------------------------------
# 5. Portal Bundle for the Real Hostname (node_modules cached in the AMI)
# ------------------------------------------------------------------------------
if [ "${SKIP_PORTAL}" != true ] && [ -x "${REPO_ROOT}/scripts/setup/setup-portal.sh" ]; then
  log_info "Rebuilding portal bundle for ${PUBLIC_HOSTNAME}..."
  if ! "${REPO_ROOT}/scripts/setup/setup-portal.sh"; then
    log_warn "Portal rebuild failed; the pre-built bundle from the AMI remains in place."
  fi
fi

# ------------------------------------------------------------------------------
# 5b. Seed Local Git Server (Gitea) & /data Repository (#339)
# ------------------------------------------------------------------------------
if [ "${BRAINSOS_FIRSTBOOT_SKIP_BOOTSTRAP:-false}" != true ] && [ -x "${REPO_ROOT}/scripts/setup/setup-git.sh" ]; then
  log_info "Seeding Gitea source control & /data repository..."
  BRAINSOS_DATA_DIR="${TARGET_DATA_DIR}" "${REPO_ROOT}/scripts/setup/setup-git.sh" || log_warn "Initial Gitea seeding deferred"
fi

# ------------------------------------------------------------------------------
# 6. Mark Initialized & Finalize
# ------------------------------------------------------------------------------
date -u +"%Y-%m-%dT%H:%M:%SZ" > "${INIT_FLAG}"
chmod 644 "${INIT_FLAG}"
if [ -n "${MOUNT_ROOT}" ]; then
  ln -sfn "${INIT_FLAG}" "${REPO_ROOT}/.brainsos-initialized"
fi
log_success "Appliance initialized successfully."

# Disable firstboot service so it never runs again (ConditionPathExists also guards it)
if [ "${SKIP_IMDS}" != true ] && command -v systemctl >/dev/null 2>&1; then
  systemctl disable brainsos-firstboot.service 2>/dev/null || true
fi

if [ "${TLS_MODE}" = "internal" ]; then
  TLS_NOTE="self-signed (Caddy internal CA)"
else
  TLS_NOTE="public ACME (${TLS_MODE}); falls back to self-signed until issued"
fi

# Login instructions to console/journal. The EC2 instance-id is strictly a one-time pre-wizard
# bootstrap token; OS admin password login is locked and Authentik bootstrap password is randomized.
cat <<BANNER

================================================================================
 brainsOS Appliance Initialization Complete
--------------------------------------------------------------------------------
 URL:               https://${APPLIANCE_DOMAIN}/
 Certificate:       ${TLS_NOTE}
 Root CA download:  https://${APPLIANCE_DOMAIN}/system/ca.crt  (after sign-in)
 Wizard Bootstrap:  your EC2 instance ID (one-time pre-wizard token)
 OS/SSO Passwords:  admin OS password locked (SSH/SSM); Authentik bootstrap password randomized in .env

 ACTION REQUIRED: complete the First-Boot Wizard to provision your Superuser.
 Use your own domain (public certificate):
   sudo /opt/brainsos/scripts/control/set-domain.sh --domain <fqdn> --email <addr>
 Inbound SSH (port 22) is disabled; use AWS Systems Manager Session Manager.
================================================================================

BANNER
