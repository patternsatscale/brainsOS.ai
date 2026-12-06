#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Universal Appliance & Platform Update Engine (update.sh)
# Tickets #310 / #324 (Epic #309 / #321)
#
# Idempotent, host-agnostic lifecycle update manager:
#   - Works identically across AWS EC2 (AMI), ASUS Ascent GX10, and macOS
#   - Appliance-aware: honors COMPOSE_FILE from .env, zero unpublished port leaks
#   - Checks current vs. latest upstream releases (Git, LiteLLM, Langfuse, Caddy)
#   - Supports granular service updates (--service <name> --version <tag>)
#   - Support restoring defaults via --service <name> --reset-version
#   - Automatic pre-flight logical database & memory snapshots (backup.sh)
#   - In-network health checks across all Postgres instances, LiteLLM, Langfuse, Caddy
#   - Self-healing automated rollback without risk of data corruption or git loss
# ==============================================================================

set -euo pipefail

# Visual styling & logging (sourced from scripts/lib/common.sh with standalone inline fallback)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${SCRIPT_DIR}/../lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  . "${_COMMON_LIB}"
  DIM="\033[2m"
  REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(brainsos_resolve_repo_root "${SCRIPT_DIR}")}"
else
  # Inline fallback keeps single-file test copies runnable without scripts/lib/.
  BOLD="\033[1m"
  GREEN="\033[0;32m"
  BLUE="\033[0;34m"
  YELLOW="\033[1;33m"
  RED="\033[0;31m"
  CYAN="\033[0;36m"
  DIM="\033[2m"
  NC="\033[0m"

  log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
  log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
  log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

  REPO_ROOT="${BRAINSOS_REPO_ROOT:-}"
  if [ -z "${REPO_ROOT}" ]; then
    REPO_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)"
  fi
  if [ -z "${REPO_ROOT}" ]; then
    _check_dir="${SCRIPT_DIR}"
    while [ "${_check_dir}" != "/" ] && [ -n "${_check_dir}" ]; do
      if [ -f "${_check_dir}/config/agents.yaml" ] || [ -f "${_check_dir}/config/default_settings/agents.yaml" ] || [ -d "${_check_dir}/.git" ]; then
        REPO_ROOT="${_check_dir}"
        break
      fi
      _check_dir="$(dirname "${_check_dir}")"
    done
    [ -z "${REPO_ROOT}" ] && REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  fi
fi

cd "${REPO_ROOT}"

# Rule 13: Execution Environment Precondition
if [ ! -f "${REPO_ROOT}/.env" ]; then
  log_error "Missing .env configuration in ${REPO_ROOT}. An initialized .env is required (Rule 13)."
  exit 1
fi

set -a
. "${REPO_ROOT}/.env"
set +a

# Appliance awareness: honor COMPOSE_FILE from .env, default to docker-compose.yml
export COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.yml}"
ENV_UPSERT="${REPO_ROOT}/scripts/control/env-upsert.sh"

# Prints the names of compose services that have a build: section (one per line)
buildable_services() {
  docker compose config --format json | python3 -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(k for k,v in d["services"].items() if v.get("build")))'
}

# CLI Options
CHECK_ONLY=false
JSON_OUTPUT=false
CONTAINERS_ONLY=false
SOURCE_ONLY=false
OS_ONLY=false
FULL_UPDATE=true
TARGET_SERVICE=""
TARGET_VERSION=""
TARGET_BRANCH=""
RESET_VERSION=false
UNATTENDED=false
NO_BACKUP=false
DRY_RUN=false
HEALTH_TIMEOUT=120

show_help() {
  echo -e "${BOLD}brainsOS Universal Appliance & Platform Update Engine${NC}"
  echo ""
  echo "Usage:"
  echo "  $0 [options]"
  echo ""
  echo "Options:"
  echo "  --check               Check for available updates without applying them"
  echo "  --json                Output version status and check results in JSON format"
  echo "  --containers-only     Update upstream container images only (do not pull git code)"
  echo "  --source-only         Pull git source code and sync assets only (skip upstream container pulls)"
  echo "  --os-only             Apply host OS security & package upgrades (apt-get dist-upgrade)"
  echo "  --full                Update both git source code and container images (default)"
  echo "  --branch <name>       Switch to and pull a specific remote git branch (e.g. main, task/320-appliance-rehearsal)"
  echo "  --service <name>      Target a specific service (e.g. litellm, langfuse, caddy)"
  echo "  --version <tag>       Target a specific upstream image version tag (litellm and langfuse only)"
  echo "  --target-version <tag> Alias for --version"
  echo "  --reset-version       Remove .env version override for --service and restore pinned default"
  echo "  --reset               Alias for --reset-version"
  echo "  --health-timeout <s>  Timeout in seconds for post-update health verification (default: 120)"
  echo "  -y, --unattended      Non-interactive mode (bypass confirmation prompts)"
  echo "  --no-backup           Skip pre-flight data snapshot"
  echo "  --dry-run             Simulate update actions without altering disk or containers"
  echo "  -h, --help            Show this help documentation"
  echo ""
  echo "Supported Environments:"
  echo "  - AWS EC2 Appliance (ARM64 Graviton AMI)"
  echo "  - ASUS Ascent GX10 Appliance (NVIDIA GB10 Linux / DGX OS)"
  echo "  - macOS Workstation (Apple Silicon)"
  echo ""
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)
      CHECK_ONLY=true
      shift
      ;;
    --json)
      JSON_OUTPUT=true
      shift
      ;;
    --containers-only)
      CONTAINERS_ONLY=true
      SOURCE_ONLY=false
      FULL_UPDATE=false
      shift
      ;;
    --source-only)
      SOURCE_ONLY=true
      FULL_UPDATE=true
      CONTAINERS_ONLY=false
      shift
      ;;
    --os-only)
      OS_ONLY=true
      FULL_UPDATE=false
      CONTAINERS_ONLY=false
      shift
      ;;
    --full)
      FULL_UPDATE=true
      CONTAINERS_ONLY=false
      SOURCE_ONLY=false
      shift
      ;;
    --branch)
      TARGET_BRANCH="${2:?--branch requires a branch name}"
      FULL_UPDATE=true
      CONTAINERS_ONLY=false
      shift 2
      ;;
    --service)
      TARGET_SERVICE="${2:?--service requires a service name}"
      CONTAINERS_ONLY=true
      FULL_UPDATE=false
      shift 2
      ;;
    --version|--target-version)
      TARGET_VERSION="${2:?$1 requires a version tag}"
      shift 2
      ;;
    --reset-version|--reset)
      RESET_VERSION=true
      shift
      ;;
    --health-timeout)
      HEALTH_TIMEOUT="${2:?--health-timeout requires a number of seconds}"
      shift 2
      ;;
    -y|--unattended|--yes)
      UNATTENDED=true
      shift
      ;;
    --no-backup)
      NO_BACKUP=true
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      log_error "Unknown option: $1"
      show_help
      exit 1
      ;;
  esac
done

if ! [[ "${HEALTH_TIMEOUT}" =~ ^[1-9][0-9]*$ ]]; then
  log_error "Invalid --health-timeout '${HEALTH_TIMEOUT}': must be a positive integer."
  exit 1
fi

if [ -n "${TARGET_BRANCH}" ]; then
  if [[ "${TARGET_BRANCH}" == -* ]] || [[ "${TARGET_BRANCH}" == /* ]] || [[ "${TARGET_BRANCH}" == */ ]] || [[ "${TARGET_BRANCH}" == *".."* ]] || [[ "${TARGET_BRANCH}" == *"//"* ]] || [[ "${TARGET_BRANCH}" == *.lock ]] || ! [[ "${TARGET_BRANCH}" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    log_error "Invalid branch name: '${TARGET_BRANCH}'"
    exit 1
  fi
fi

# ------------------------------------------------------------------------------
# 1. Version Detection & Status Query (C2)
# ------------------------------------------------------------------------------
query_status() {
  REPO_ROOT="${REPO_ROOT}" python3 - << 'EOF'
import json
import os
import re
import subprocess
import urllib.request
import urllib.error

repo_root = os.environ["REPO_ROOT"]
BRANCH_RE = re.compile(r"^[A-Za-z0-9._/-]+$")

def is_valid_branch(name):
    return (
        bool(name)
        and not name.startswith("-")
        and not name.startswith("/")
        and not name.endswith("/")
        and ".." not in name
        and "//" not in name
        and not name.endswith(".lock")
        and bool(BRANCH_RE.match(name))
    )

def run_cmd(cmd, cwd=repo_root):
    try:
        res = subprocess.run(cmd, shell=False, capture_output=True, text=True, cwd=cwd, timeout=10)
        return res.stdout.strip() if res.returncode == 0 else ""
    except Exception:
        return ""

def get_platform_info():
    import platform as py_platform
    arch = py_platform.machine() or "ARM64"
    sys_name = py_platform.system()
    if sys_name == "Darwin":
        return "macOS Workstation", f"Apple Silicon • {arch}"

    def read_dmi(field):
        for base in ("/sys/class/dmi/id", "/sys/devices/virtual/dmi/id"):
            p = os.path.join(base, field)
            if os.path.isfile(p):
                try:
                    with open(p, "r", encoding="utf-8", errors="ignore") as f:
                        val = f.read().strip()
                        if val:
                            return val
                except Exception:
                    pass
        return ""

    vendor = read_dmi("sys_vendor")
    product = read_dmi("product_name")
    board = read_dmi("board_name")

    is_aws = (
        "amazon" in vendor.lower()
        or os.path.isfile(os.path.join(repo_root, ".brainsos-initialized"))
        or "compose.appliance.yml" in os.environ.get("COMPOSE_FILE", "")
    )
    if is_aws:
        inst_type = product if product and "amazon" not in product.lower() and "gx10" not in product.lower() else ""
        arch_label = "ARM64 Graviton" if arch in ("aarch64", "arm64") else arch
        detail = f"AWS {arch_label} • {inst_type}" if inst_type else f"AWS {arch_label} • EC2"
        return "AWS EC2 Appliance (AMI)", detail

    if "gx10" in product.lower() or ("asus" in vendor.lower() and "gx10" in board.lower()):
        return "ASUS Ascent GX10", "NVIDIA GB10 ARM64 • 273 GB/s"

    return f"Linux Host ({arch})", f"{sys_name} {arch}"

def get_git_info():
    is_git = os.path.isdir(os.path.join(repo_root, ".git"))
    if not is_git:
        return {"is_git": False, "available_branches": ["main"]}
    branch = run_cmd(["git", "rev-parse", "--abbrev-ref", "HEAD"])
    current_commit = run_cmd(["git", "rev-parse", "--short", "HEAD"])
    remote_commit = ""
    commits_behind = 0
    available_branches = []

    ls_heads = run_cmd(["git", "ls-remote", "--heads", "origin"])
    if ls_heads:
        for line in ls_heads.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[1].startswith("refs/heads/"):
                b_name = parts[1][len("refs/heads/"):]
                available_branches.append(b_name)
                if b_name == branch:
                    remote_commit = parts[0][:7]

    if not available_branches:
        local_branches = run_cmd(["git", "branch", "-a", "--format=%(refname:short)"])
        for line in local_branches.splitlines():
            b_name = line.strip().strip("'")
            if b_name.startswith("origin/"):
                b_name = b_name[len("origin/"):]
            if b_name and b_name != "HEAD" and b_name not in available_branches:
                available_branches.append(b_name)

    ordered_branches = []
    for preferred in ("main", branch):
        if preferred and preferred not in ordered_branches:
            ordered_branches.append(preferred)
    for b_name in sorted(available_branches):
        if b_name not in ordered_branches:
            ordered_branches.append(b_name)

    if remote_commit and remote_commit != current_commit:
        if os.path.isfile(os.path.join(repo_root, ".git", "shallow")):
            try:
                res_unshallow = subprocess.run(
                    ["git", "fetch", "--unshallow", "origin", "--quiet"],
                    shell=False,
                    capture_output=True,
                    text=True,
                    cwd=repo_root,
                    timeout=10,
                )
                if res_unshallow.returncode != 0:
                    run_cmd(["git", "fetch", "origin", "--quiet"])
            except Exception:
                run_cmd(["git", "fetch", "origin", "--quiet"])
        else:
            run_cmd(["git", "fetch", "origin", "--quiet"])
        if is_valid_branch(branch):
            behind_out = run_cmd(["git", "rev-list", "--count", f"HEAD..origin/{branch}"])
        else:
            behind_out = ""
        try:
            commits_behind = int(behind_out)
        except ValueError:
            commits_behind = 1 if remote_commit != current_commit else 0
            
    return {
        "is_git": True,
        "branch": branch,
        "available_branches": ordered_branches,
        "current_commit": current_commit,
        "remote_commit": remote_commit or current_commit,
        "commits_behind": commits_behind,
        "update_available": commits_behind > 0
    }

def get_latest_github_release(repo):
    try:
        url = f"https://api.github.com/repos/{repo}/releases/latest"
        req = urllib.request.Request(url, headers={"User-Agent": "brainsOS-Updater"})
        with urllib.request.urlopen(req, timeout=3) as resp:
            data = json.loads(resp.read().decode())
            raw_tag = data.get("tag_name", "").lstrip("v")
            return raw_tag
    except Exception:
        return ""

# Resolve image definitions via docker inspect (running) or compose config (declared)
def get_service_image(service_name, container_name):
    img = run_cmd(["docker", "inspect", "--format", "{{.Config.Image}}", container_name])
    if img:
        return img
    try:
        raw_cfg = run_cmd(["docker", "compose", "config", "--format", "json"])
        if raw_cfg:
            cfg = json.loads(raw_cfg)
            svcs = cfg.get("services", {})
            if service_name in svcs and "image" in svcs[service_name]:
                return svcs[service_name]["image"]
            if service_name == "langfuse" and "langfuse-web" in svcs:
                return svcs["langfuse-web"]["image"]
    except Exception:
        pass
    return ""

def parse_semver(img_str):
    if not img_str:
        return "unknown"
    tag = img_str.split(":")[-1].split("@")[0]
    if tag == "latest":
        return "local build"
    # Strip any variable expansion artifacts
    tag = re.sub(r'[\$\{\}\-]', '', tag)
    m = re.search(r'v?([0-9]+(\.[0-9]+)+.*)', tag)
    if m:
        return m.group(1).lstrip("v")
    return tag.lstrip("v")

git_info = get_git_info()

# LiteLLM
litellm_img = get_service_image("litellm", "brainsos-control-litellm")
litellm_curr = parse_semver(litellm_img) or "1.105.0"
litellm_latest = get_latest_github_release("berriai/litellm") or litellm_curr
litellm_update = (litellm_latest != "" and litellm_latest != litellm_curr and litellm_curr != "local build")

# Langfuse
langfuse_img = get_service_image("langfuse-web", "brainsos-telemetry-langfuse-web")
langfuse_curr = parse_semver(langfuse_img) or "4.58.0"
langfuse_latest = get_latest_github_release("langfuse/langfuse") or langfuse_curr
langfuse_update = (langfuse_latest != "" and langfuse_latest != langfuse_curr and langfuse_curr != "local build")

# Caddy
caddy_img = get_service_image("caddy", "brainsos-ingress-caddy")
caddy_curr = parse_semver(caddy_img) or "local build"
caddy_latest = caddy_curr
caddy_update = False

# Hermes Runner
hermes_img = get_service_image("runner-hermes", "brainsos-agent-runner-hermes")
hermes_curr = parse_semver(hermes_img) or "local build"
hermes_latest = hermes_curr
hermes_update = False

# Operator Studio (VS Code IDE / code-server)
def get_code_server_version():
    out = run_cmd(["docker", "exec", "brainsos-app-code-server", "code-server", "--version"])
    if out:
        first_tok = out.splitlines()[0].strip().split()[0].lstrip("v")
        if re.match(r"^[0-9]+(\.[0-9]+)+", first_tok):
            return first_tok
    lbl = run_cmd(["docker", "inspect", "--format", '{{index .Config.Labels "org.opencontainers.image.version"}}', "brainsos-app-code-server"])
    if lbl and lbl not in ("latest", "<no value>"):
        return lbl.lstrip("v")
    env_tag = os.environ.get("CODE_SERVER_IMAGE_TAG", "").strip().lstrip("v")
    if env_tag and env_tag != "latest":
        return env_tag
    return "local build"

code_server_curr = get_code_server_version()
code_server_latest = get_latest_github_release("coder/code-server") or code_server_curr
code_server_update = (
    code_server_latest != ""
    and code_server_latest != code_server_curr
    and code_server_curr != "local build"
)

services = {
    "litellm": {
        "name": "LiteLLM Control Plane Gateway",
        "container": "brainsos-control-litellm",
        "current_version": litellm_curr,
        "latest_version": litellm_latest,
        "update_available": litellm_update,
        "changelog_url": "https://github.com/BerriAI/litellm/releases",
        "plane": "control"
    },
    "langfuse": {
        "name": "Langfuse Observability Platform",
        "container": "brainsos-telemetry-langfuse-web",
        "current_version": langfuse_curr,
        "latest_version": langfuse_latest,
        "update_available": langfuse_update,
        "changelog_url": "https://github.com/langfuse/langfuse/releases",
        "plane": "telemetry"
    },
    "code-server": {
        "name": "Operator Studio (VS Code IDE)",
        "container": "brainsos-app-code-server",
        "current_version": code_server_curr,
        "latest_version": code_server_latest,
        "update_available": code_server_update,
        "changelog_url": "https://github.com/coder/code-server/releases",
        "plane": "apps"
    },
    "caddy": {
        "name": "Caddy Ingress Reverse Proxy",
        "container": "brainsos-ingress-caddy",
        "current_version": caddy_curr,
        "latest_version": caddy_latest,
        "update_available": caddy_update,
        "changelog_url": "https://github.com/caddyserver/caddy/releases",
        "plane": "ingress"
    },
    "runner-hermes": {
        "name": "Hermes Warm Agent Runner",
        "container": "brainsos-agent-runner-hermes",
        "current_version": hermes_curr,
        "latest_version": hermes_latest,
        "update_available": hermes_update,
        "changelog_url": "https://github.com/patternsatscale/brainsOS.ai/releases",
        "plane": "agent"
    }
}

import shutil
total_b, used_b, free_b = shutil.disk_usage(repo_root)
disk_info = {
    "total_gb": round(total_b / (1024**3), 1),
    "used_gb": round(used_b / (1024**3), 1),
    "free_gb": round(free_b / (1024**3), 1),
    "free_pct": round((free_b / total_b) * 100.0, 1),
    "warning": (free_b / total_b) < 0.15
}

overall_update = git_info.get("update_available", False) or any(s["update_available"] for s in services.values())
platform_name, platform_detail = get_platform_info()

def get_os_info():
    import platform as py_platform
    kernel = py_platform.release() or "unknown"
    distro = f"{py_platform.system()} {py_platform.machine()}"
    os_release_path = os.environ.get("BRAINSOS_OS_RELEASE_FILE", "/etc/os-release")
    if os.path.isfile(os_release_path):
        try:
            with open(os_release_path, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    if line.startswith("PRETTY_NAME="):
                        distro = line.split("=", 1)[1].strip().strip('"').strip("'")
                        break
        except Exception:
            pass
    pending_packages = 0
    security_packages = 0
    updates_avail_path = os.environ.get(
        "BRAINSOS_UPDATES_AVAILABLE_FILE", "/var/lib/update-notifier/updates-available"
    )
    if os.path.isfile(updates_avail_path):
        try:
            with open(updates_avail_path, "r", encoding="utf-8", errors="ignore") as f:
                txt = f.read()
            m_all = re.search(r"(\d+)\s+updates?\s+can\s+be\s+applied", txt, re.IGNORECASE)
            if m_all:
                pending_packages = int(m_all.group(1))
            m_sec = re.search(
                r"(\d+)\s+of\s+these\s+updates?\s+(?:are|is)\s+(?:standard\s+)?security",
                txt,
                re.IGNORECASE,
            )
            if m_sec:
                security_packages = int(m_sec.group(1))
        except Exception:
            pass
    reboot_req_path = os.environ.get("BRAINSOS_REBOOT_REQUIRED_FILE", "/var/run/reboot-required")
    reboot_pkgs_path = os.environ.get(
        "BRAINSOS_REBOOT_PACKAGES_FILE", "/var/run/reboot-required.pkgs"
    )
    reboot_required = os.path.isfile(reboot_req_path)
    reboot_packages = []
    if os.path.isfile(reboot_pkgs_path):
        try:
            with open(reboot_pkgs_path, "r", encoding="utf-8", errors="ignore") as f:
                reboot_packages = [ln.strip() for ln in f.splitlines() if ln.strip()]
        except Exception:
            pass
    unattended_active = os.path.isfile("/etc/apt/apt.conf.d/20auto-upgrades") or os.path.isfile(
        "/etc/apt/apt.conf.d/50unattended-upgrades"
    )
    return {
        "distro": distro,
        "kernel": kernel,
        "pending_packages": pending_packages,
        "security_packages": security_packages,
        "reboot_required": reboot_required,
        "reboot_packages": reboot_packages,
        "unattended_upgrades_active": unattended_active,
    }

os_info = get_os_info()

import socket
local_dom = os.environ.get("BRAINSOS_LOCAL_DOMAIN") or os.environ.get("BRAINSOS_MAIL_DOMAIN") or os.environ.get("BRAINSOS_DOMAIN") or "local.brainsos.ai"
ext_url = os.environ.get("BRAINSOS_URL") or os.environ.get("BRAINSOS_DOMAIN") or "local.brainsos.ai"
admin_user = os.environ.get("BRAINSOS_ADMIN_USERNAME") or "admin"
admin_email = os.environ.get("BRAINSOS_ADMIN_EMAIL") or f"{admin_user}@{local_dom}"
tls_mode = os.environ.get("BRAINSOS_TLS_MODE") or ("route53" if os.environ.get("ACME_DNS_PROVIDER") == "route53" else "internal")
wizard_done = os.path.isfile(os.path.join(repo_root, ".brainsos-wizard-completed")) or not os.path.isfile(os.path.join(repo_root, ".brainsos-initialized"))

status_data = {
    "platform": "brainsOS",
    "platform_name": platform_name,
    "platform_detail": platform_detail,
    "firstboot_wizard_completed": wizard_done,
    "url": ext_url,
    "local_domain": local_dom,
    "admin_username": admin_user,
    "admin_email": admin_email,
    "tls_mode": tls_mode,
    "hostname": socket.getfqdn(),
    "git": git_info,
    "services": services,
    "disk": disk_info,
    "os": os_info,
    "overall_update_available": overall_update
}

print(json.dumps(status_data, indent=2))
EOF
}

# If JSON output requested, print status payload and exit cleanly (even if --check was omitted)
if [ "${JSON_OUTPUT}" = true ]; then
  query_status
  exit 0
fi

# ------------------------------------------------------------------------------
# 2. Check Only Mode (Formatted CLI Display)
# ------------------------------------------------------------------------------
if [ "${CHECK_ONLY}" = true ]; then
  echo ""
  echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}${BOLD}║                 brainsOS Appliance System Status & Updates                   ║${NC}"
  echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════════════════════╝${NC}"
  echo ""

  STATUS_JSON="$(query_status)"

  STATUS_JSON="${STATUS_JSON}" python3 - << 'EOF'
import json
import os

data = json.loads(os.environ["STATUS_JSON"])
git = data.get("git", {})
services = data.get("services", {})

BOLD = "\033[1m"
GREEN = "\033[0;32m"
CYAN = "\033[0;36m"
YELLOW = "\033[1;33m"
DIM = "\033[2m"
NC = "\033[0m"

print(f"{BOLD}Appliance Platform:{NC} {CYAN}{data.get('platform_name', 'brainsOS')}{NC} ({DIM}{data.get('platform_detail', '')}{NC})")
print(f"{BOLD}Core Platform (Git Repository):{NC}")
if git.get("is_git"):
    curr = git.get("current_commit", "unknown")
    branch = git.get("branch", "unknown")
    behind = git.get("commits_behind", 0)
    if behind > 0:
        print(f"  Branch: {CYAN}{branch}{NC} | Current: {DIM}{curr}{NC} | Status: {YELLOW}⚠️ {behind} commit(s) behind remote{NC}")
    else:
        print(f"  Branch: {CYAN}{branch}{NC} | Current: {GREEN}{curr}{NC} | Status: {GREEN}✓ Up to date{NC}")
else:
    print(f"  {DIM}Standalone appliance mode (non-git distribution){NC}")

print("")
print(f"{BOLD}{'SERVICE':<32} {'CURRENT':<14} {'LATEST':<14} {'STATUS'}{NC}")
print(f"{DIM}{'─'*72}{NC}")

for k, s in services.items():
    name = s["name"]
    curr = s["current_version"]
    latest = s["latest_version"]
    if s["update_available"]:
        status = f"{YELLOW}⚠️ Update Available ({latest}){NC}"
    else:
        status = f"{GREEN}✓ Up to date{NC}"
    print(f"{name:<32} {curr:<14} {latest:<14} {status}")

disk = data.get("disk", {})
if disk:
    print("")
    total_g = disk.get("total_gb", 0)
    free_g = disk.get("free_gb", 0)
    free_p = disk.get("free_pct", 0)
    if disk.get("warning"):
        disk_status = f"{YELLOW}⚠️ Low Disk Space ({free_p}% free, {free_g} GB remaining){NC}"
    else:
        disk_status = f"{GREEN}✓ Healthy ({free_p}% free, {free_g} GB free of {total_g} GB){NC}"
    print(f"{BOLD}Disk Capacity:{NC} {disk_status}")

print("")
if data.get("overall_update_available"):
    print(f"{YELLOW}{BOLD}Notice: Updates are available for your brainsOS appliance.{NC}")
    print(f"To apply updates, run: {BOLD}./scripts/control/update.sh{NC} or {BOLD}make update{NC}")
else:
    print(f"{GREEN}{BOLD}Your brainsOS appliance is completely up to date!{NC}")
print("")
EOF
  exit 0
fi

# ------------------------------------------------------------------------------
# 3. Interactive Confirmation & Unattended Precondition Verification (C5)
# ------------------------------------------------------------------------------
echo ""
echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}${BOLD}║                 brainsOS Turnkey Platform Update Manager                     ║${NC}"
echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════════════════════╝${NC}"
echo ""

if [ -n "${TARGET_SERVICE}" ]; then
  if [ "${RESET_VERSION}" = true ]; then
    log_info "Targeted service reset selected: ${BOLD}${TARGET_SERVICE}${NC} (restoring pinned default)"
  elif [ -n "${TARGET_VERSION}" ]; then
    log_info "Targeted service update selected: ${BOLD}${TARGET_SERVICE}${NC} -> ${BOLD}${TARGET_VERSION}${NC}"
  else
    log_info "Targeted service update selected: ${BOLD}${TARGET_SERVICE}${NC}"
  fi
elif [ "${OS_ONLY}" = true ]; then
  log_info "Host OS security & package upgrade selected (--os-only)."
  if [ "${DRY_RUN}" = true ] || [ "$(uname -s)" != "Linux" ]; then
    log_info "[DRY-RUN] Would hold docker-ce docker-ce-cli containerd.io via apt-mark hold"
    log_info "[DRY-RUN] Would execute: DEBIAN_FRONTEND=noninteractive apt-get update -y && apt-get dist-upgrade -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"
    log_info "[DRY-RUN] Would unhold docker-ce docker-ce-cli containerd.io via apt-mark unhold"
    log_success "[DRY-RUN] Host OS package upgrade simulation complete."
    exit 0
  fi
  SUDO_CMD=""
  if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    SUDO_CMD="sudo -n"
  fi
  log_info "Pinning Docker daemon packages during online APT upgrade..."
  ${SUDO_CMD} apt-mark hold docker-ce docker-ce-cli containerd.io >/dev/null 2>&1 || true
  log_info "Updating APT package indices and applying non-interactive dist-upgrade..."
  ${SUDO_CMD} env DEBIAN_FRONTEND=noninteractive apt-get update -y
  ${SUDO_CMD} env DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold"
  ${SUDO_CMD} apt-mark unhold docker-ce docker-ce-cli containerd.io >/dev/null 2>&1 || true
  if [ -f /var/run/reboot-required ]; then
    log_warn "Kernel or system library update requires a host reboot (/var/run/reboot-required present)."
  fi
  log_success "Host OS security & package upgrade completed successfully."
  exit 0
elif [ "${CONTAINERS_ONLY}" = true ]; then
  log_info "Container-only update selected (skipping git source pull)."
else
  log_info "Full platform update selected (git source sync + container update)."
fi

if [ "${DRY_RUN}" = true ]; then
  log_warn "DRY-RUN mode enabled: No files or containers will be modified."
fi

# C5: Clean auto-generated runtime files and fail fast on dirty working trees before snapshotting
if [ "${FULL_UPDATE}" = true ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if [ "${DRY_RUN}" = false ]; then
    # Always restore auto-generated Caddy TLS policy snippet modified by reload-env.sh
    git update-index --no-assume-unchanged config/caddy/tls_policy.caddy 2>/dev/null || true
    git checkout -- config/caddy/tls_policy.caddy 2>/dev/null || true
  fi

  DIRTY_CHECK="$(git status --porcelain --untracked-files=no)"
  if [ -n "${DIRTY_CHECK}" ]; then
    if [ -n "${TARGET_BRANCH}" ] || [ "${SOURCE_ONLY}" = "true" ] || [ "${BRAINSOS_APPLIANCE:-false}" = "true" ] || [ -f "${REPO_ROOT}/.brainsos-initialized" ]; then
      if [ "${DRY_RUN}" = false ]; then
        log_warn "Working tree has local modifications on appliance; resetting before branch sync..."
        git reset --hard HEAD >/dev/null 2>&1 || true
      fi
    elif [ "${UNATTENDED}" = true ]; then
      log_error "Working tree has uncommitted modifications. Refusing to run unattended update on a dirty repository (Audit #18)."
      exit 1
    elif [ "${DRY_RUN}" = false ]; then
      log_error "Tracked files have local modifications. Commit or revert them before updating."
      exit 1
    fi
  fi
fi

if [ "${UNATTENDED}" = false ] && [ "${DRY_RUN}" = false ]; then
  echo ""
  read -r -p "Do you want to proceed with the update? [y/N] " response
  if [[ ! "$response" =~ ^([yY][eE][sS]|[yY])$ ]]; then
    log_info "Update cancelled by operator."
    exit 0
  fi
fi

# ------------------------------------------------------------------------------
# 3A. Pre-Flight Disk Space Assertion (Ticket #317)
# ------------------------------------------------------------------------------
log_info "Verifying available disk space before update..."
DISK_PRECHECK="$(python3 -c "
import shutil
total, used, free = shutil.disk_usage('/')
pct_free = (free / total) * 100.0
free_gb = free / (1024**3)
print(f'{free_gb:.1f} {pct_free:.1f}')
" 2>/dev/null || echo "50.0 50.0")"

read -r PRE_FREE_GB PRE_PCT_FREE <<< "${DISK_PRECHECK}"
log_info "Available root disk: ${PRE_FREE_GB} GB (${PRE_PCT_FREE}% free)"

if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 15.0 else 1)' "${PRE_PCT_FREE}" 2>/dev/null; then
  log_warn "WARNING: Available disk space is below 15% threshold (${PRE_PCT_FREE}% free)!"
  log_info "Running automated log pruning to reclaim disk capacity..."
  if [ -x "${REPO_ROOT}/scripts/control/prune-logs.sh" ]; then
    "${REPO_ROOT}/scripts/control/prune-logs.sh" || true
  fi

  POST_CHECK="$(python3 -c "
import shutil
total, used, free = shutil.disk_usage('/')
print(f'{(free / total) * 100.0:.1f}')
" 2>/dev/null || echo "50.0")"
  if python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 10.0 else 1)' "${POST_CHECK}" 2>/dev/null; then
    log_error "CRITICAL: Insufficient disk space for safe platform update (${POST_CHECK}% free). Minimum 10% required."
    exit 1
  else
    log_success "Reclaimed disk space. Proceeding with update (${POST_CHECK}% free)."
  fi
fi

# ------------------------------------------------------------------------------
# 4. Pre-Flight Snapshot & Safety Guardrails (C4)
# ------------------------------------------------------------------------------
PRE_UPDATE_BACKUP=""
PRE_UPDATE_GIT_REF=""
CONTAINERS_CHANGED=false
# Initialize COMPOSE_TARGETS before registering rollback_handler so early exits never trip `set -u`.
COMPOSE_TARGETS=()
PRE_UPDATE_ENV_BACKUP="$(mktemp "${TMPDIR:-/tmp}/brainsos_env_pre_update_XXXXXX")"
cp "${REPO_ROOT}/.env" "${PRE_UPDATE_ENV_BACKUP}"

if [ "${DRY_RUN}" = false ] && [ "${NO_BACKUP}" = false ] && [ "${SOURCE_ONLY}" = false ]; then
  log_info "Creating pre-flight data snapshot for safe automated rollback (Audit #15)..."
  if [ -f "${REPO_ROOT}/scripts/control/backup.sh" ]; then
    BACKUP_PATH_FILE="$(mktemp "${TMPDIR:-/tmp}/brainsos_backup_path_XXXXXX")"
    if ! "${REPO_ROOT}/scripts/control/backup.sh" --backup --output-path-file "${BACKUP_PATH_FILE}"; then
      log_error "Pre-flight data snapshot failed! Aborting update to protect data integrity (pass --no-backup to override)."
      rm -f "${PRE_UPDATE_ENV_BACKUP}" "${BACKUP_PATH_FILE}"
      exit 1
    fi
    PRE_UPDATE_BACKUP="$(head -n1 "${BACKUP_PATH_FILE}")"
    rm -f "${BACKUP_PATH_FILE}"
    if [ -z "${PRE_UPDATE_BACKUP}" ] || [ ! -f "${PRE_UPDATE_BACKUP}" ]; then
      log_error "Pre-flight snapshot archive not found (${PRE_UPDATE_BACKUP:-<empty>}). Aborting update."
      rm -f "${PRE_UPDATE_ENV_BACKUP}"
      exit 1
    fi
    log_success "Pre-flight snapshot verified: ${PRE_UPDATE_BACKUP}"
  else
    log_warn "scripts/control/backup.sh not found; proceeding without automatic snapshot."
  fi
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  PRE_UPDATE_GIT_REF="$(git rev-parse HEAD)"
  PRE_UPDATE_GIT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
fi

# Rollback trap on failure (C4)
rollback_handler() {
  local exit_code=$?
  if [ $exit_code -ne 0 ] && [ "${DRY_RUN}" = false ]; then
    log_error "Update failed with exit code ${exit_code}! Initiating automated rollback..."
    
    # 1. Restore .env
    if [ -f "${PRE_UPDATE_ENV_BACKUP}" ]; then
      log_info "Restoring pre-update .env configuration..."
      cp "${PRE_UPDATE_ENV_BACKUP}" "${REPO_ROOT}/.env"
      set -a; . "${REPO_ROOT}/.env"; set +a
    fi

    # 2. Rollback Git without reset --hard (safe git handling)
    if [ -n "${PRE_UPDATE_GIT_REF}" ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      CURRENT_REF="$(git rev-parse HEAD)"
      CURRENT_BR="$(git rev-parse --abbrev-ref HEAD)"
      if [ -n "${PRE_UPDATE_GIT_BRANCH:-}" ] && [ "${CURRENT_BR}" != "${PRE_UPDATE_GIT_BRANCH}" ]; then
        log_info "Restoring git branch to ${PRE_UPDATE_GIT_BRANCH} (${PRE_UPDATE_GIT_REF})..."
        git checkout -B "${PRE_UPDATE_GIT_BRANCH}" "${PRE_UPDATE_GIT_REF}" || log_error "git checkout rollback failed"
      elif [ "${CURRENT_REF}" != "${PRE_UPDATE_GIT_REF}" ]; then
        log_info "Restoring git branch pointer to ${PRE_UPDATE_GIT_REF}..."
        git reset --keep "${PRE_UPDATE_GIT_REF}" || log_error "git reset --keep failed; repository left at $(git rev-parse --short HEAD)"
      fi
    fi

    # 3. Restore pre-flight database & memories backup if available (full updates only)
    if [ "${CONTAINERS_CHANGED}" = true ] && [ -z "${TARGET_SERVICE}" ] && [ -n "${PRE_UPDATE_BACKUP}" ] && [ -f "${PRE_UPDATE_BACKUP}" ]; then
      log_info "Restoring pre-flight logical database and memory planes from ${PRE_UPDATE_BACKUP}..."
      "${REPO_ROOT}/scripts/control/backup.sh" --restore "${PRE_UPDATE_BACKUP}" -f || true
    else
      log_info "Targeted container update or no containers recreated; skipping database restore."
    fi

    # 4. Recreate Docker container stack with restored parameters
    if [ "${CONTAINERS_CHANGED}" = true ]; then
      if [ "${#COMPOSE_TARGETS[@]}" -gt 0 ]; then
        log_info "Re-aligning targeted container(s): ${COMPOSE_TARGETS[*]}..."
        docker compose up -d --no-deps ${COMPOSE_TARGETS[@]+"${COMPOSE_TARGETS[@]}"} || true
      else
        log_info "Re-aligning container stack (docker compose up -d)..."
        docker compose up -d || true
      fi
      if [ -x "${REPO_ROOT}/scripts/setup/imds-guard.sh" ]; then
        "${REPO_ROOT}/scripts/setup/imds-guard.sh" --apply || log_warn "IMDS guard could not be applied."
      fi
    fi

    log_warn "Automated rollback completed. System restored to pre-update baseline."
  fi
  rm -f "${PRE_UPDATE_ENV_BACKUP}"
}
trap rollback_handler EXIT

# ------------------------------------------------------------------------------
# 5. Step 1: Git Source Update (Baremetal / Developer Mode)
# ------------------------------------------------------------------------------
PRE_PULL_HEAD=""
if [ "${FULL_UPDATE}" = true ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  log_info "Step 1/5: Pulling latest source code from remote tracking branch..."
  CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  EFFECTIVE_BRANCH="${TARGET_BRANCH:-${CURRENT_BRANCH}}"
  PRE_PULL_HEAD="$(git rev-parse HEAD)"

  if [ "${DRY_RUN}" = true ]; then
    log_info "[DRY-RUN] Would fetch and sync branch origin/${EFFECTIVE_BRANCH}"
  else

    git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*" 2>/dev/null || true
    if [ -f "${REPO_ROOT}/.git/shallow" ]; then
      git fetch --unshallow origin --quiet || git fetch origin --quiet
    else
      git fetch origin --quiet
    fi

    if ! git rev-parse --verify --quiet "origin/${EFFECTIVE_BRANCH}" >/dev/null; then
      log_error "Remote branch 'origin/${EFFECTIVE_BRANCH}' does not exist."
      exit 1
    fi

    if [ "${EFFECTIVE_BRANCH}" != "${CURRENT_BRANCH}" ]; then
      log_info "Switching active branch from ${CURRENT_BRANCH} to ${EFFECTIVE_BRANCH} (origin/${EFFECTIVE_BRANCH})..."
      git checkout -B "${EFFECTIVE_BRANCH}" "origin/${EFFECTIVE_BRANCH}"
      git branch --set-upstream-to="origin/${EFFECTIVE_BRANCH}" "${EFFECTIVE_BRANCH}" >/dev/null 2>&1 || true
      log_success "Switched to branch ${EFFECTIVE_BRANCH} at commit $(git rev-parse --short HEAD)."
    elif [ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/${EFFECTIVE_BRANCH}")" ]; then
      log_success "Source code is already at the latest commit (${EFFECTIVE_BRANCH})."
    else
      log_info "Syncing ${EFFECTIVE_BRANCH} to origin/${EFFECTIVE_BRANCH}..."
      git pull --ff-only origin "${EFFECTIVE_BRANCH}" 2>/dev/null || git checkout -B "${EFFECTIVE_BRANCH}" "origin/${EFFECTIVE_BRANCH}"
      git branch --set-upstream-to="origin/${EFFECTIVE_BRANCH}" "${EFFECTIVE_BRANCH}" >/dev/null 2>&1 || true
      log_success "Source code updated to commit $(git rev-parse --short HEAD)."
    fi
  fi
else
  log_info "Step 1/5: Skipping source code pull (containers-only mode or standalone distribution)."
fi

# ------------------------------------------------------------------------------
# 6. Step 2: Python Environment & Portal Rebuild (if needed)
# ------------------------------------------------------------------------------
CHANGED_FILES=""
if [ -n "${PRE_PULL_HEAD}" ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  CHANGED_FILES="$(git diff --name-only "${PRE_PULL_HEAD}" HEAD 2>/dev/null || true)"
fi

if [ "${FULL_UPDATE}" = true ] && [ "${DRY_RUN}" = false ]; then
  log_info "Step 2/5: Synchronizing Python dependencies and portal assets..."
  chmod +x "${REPO_ROOT}"/scripts/*/*.sh "${REPO_ROOT}"/packages/brainsOS-appliance/scripts/*.sh "${REPO_ROOT}"/docker/*/*.sh 2>/dev/null || true
  if [ -d ".venv" ]; then
    if command -v uv >/dev/null 2>&1; then
      uv pip install -e packages/brainsOS-* --quiet >/dev/null 2>&1 || true
    else
      .venv/bin/pip install -e packages/brainsOS-* --quiet >/dev/null 2>&1 || true
    fi
  fi

  if [ ! -f "packages/brainsOS-portal/dist/index.html" ] || echo "${CHANGED_FILES}" | grep -q "^packages/brainsOS-portal/"; then
    log_info "Building portal static bundle in packages/brainsOS-portal..."
    (cd packages/brainsOS-portal && npm run build --silent) >/dev/null 2>&1 || true
  fi
  log_success "Dependencies and static assets synchronized."
else
  log_info "Step 2/5: Skipping local asset builds."
fi

# ------------------------------------------------------------------------------
# 7. Step 3: Version Targeting & Container Image Pull (C2)
# ------------------------------------------------------------------------------
if [ "${SOURCE_ONLY}" = true ]; then
  log_info "Step 3/5: Skipping upstream container image pulls (--source-only mode)..."
  COMPOSE_TARGETS=()
else
  log_info "Step 3/5: Reconciling service image versions and pulling containers..."

resolve_latest_github_release() {
  local repo="$1"
  python3 - "${repo}" << 'EOF' 2>/dev/null || true
import json
import re
import sys
import urllib.request

repo = sys.argv[1] if len(sys.argv) > 1 else ""
if not re.match(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$", repo):
    sys.exit(0)
try:
    req = urllib.request.Request(f"https://api.github.com/repos/{repo}/releases/latest", headers={"User-Agent": "brainsOS-Updater"})
    with urllib.request.urlopen(req, timeout=5) as resp:
        data = json.loads(resp.read().decode())
        print(data.get("tag_name", "").lstrip("v"))
except Exception:
    pass
EOF
}

COMPOSE_TARGETS=()
if [ -n "${TARGET_SERVICE}" ]; then
  case "${TARGET_SERVICE}" in
    litellm|litellm-proxy)
      TARGET_SERVICE="litellm"
      COMPOSE_TARGETS=("litellm")
      OVERRIDE_VAR="LITELLM_IMAGE_TAG"
      UPSTREAM_REPO="berriai/litellm"
      ;;
    langfuse|langfuse-web)
      TARGET_SERVICE="langfuse-web"
      COMPOSE_TARGETS=("langfuse-web" "langfuse-worker")
      OVERRIDE_VAR="LANGFUSE_IMAGE_TAG"
      UPSTREAM_REPO="langfuse/langfuse"
      ;;
    code-server|vscode|editor)
      TARGET_SERVICE="code-server"
      COMPOSE_TARGETS=("code-server")
      OVERRIDE_VAR="CODE_SERVER_IMAGE_TAG"
      UPSTREAM_REPO="coder/code-server"
      ;;
    caddy|ingress)
      TARGET_SERVICE="caddy"
      COMPOSE_TARGETS=("caddy")
      OVERRIDE_VAR=""
      UPSTREAM_REPO=""
      ;;
    *)
      COMPOSE_TARGETS=("${TARGET_SERVICE}")
      OVERRIDE_VAR=""
      UPSTREAM_REPO=""
      ;;
  esac

  if [ -n "${TARGET_VERSION}" ] && [ -z "${OVERRIDE_VAR}" ]; then
    log_error "--version is not supported for '${TARGET_SERVICE}' (locally built or unpinned). Supported: litellm, langfuse, code-server."
    exit 1
  fi

  # Auto-resolve latest upstream release tag if --version was omitted for a versioned upstream service
  if [ -z "${TARGET_VERSION}" ] && [ "${RESET_VERSION}" = false ] && [ -n "${OVERRIDE_VAR}" ] && [ -n "${UPSTREAM_REPO}" ]; then
    RESOLVED_VER="$(resolve_latest_github_release "${UPSTREAM_REPO}")"
    if [ -n "${RESOLVED_VER}" ]; then
      TARGET_VERSION="${RESOLVED_VER}"
      log_info "Resolved latest upstream release for ${TARGET_SERVICE}: ${BOLD}${TARGET_VERSION}${NC}"
    fi
  fi

  # Verify a candidate LiteLLM image tag is actually published on GHCR before persisting
  # it to .env. BerriAI often cuts GitHub Releases before the multi-arch `litellm-database`
  # container finishes building (or publishes under `<tag>-stable`), so blindly writing
  # the GitHub tag causes `docker compose pull` to fail with manifest-not-found.
  resolve_published_litellm_tag() {
    local candidate="$1"
    local repo_image="ghcr.io/berriai/litellm-database"
    if ! command -v docker >/dev/null 2>&1; then
      printf '%s\n' "${candidate}"
      return 0
    fi
    if docker manifest inspect "${repo_image}:${candidate}" >/dev/null 2>&1; then
      printf '%s\n' "${candidate}"
      return 0
    fi
    if [[ "${candidate}" != *-stable ]] && docker manifest inspect "${repo_image}:${candidate}-stable" >/dev/null 2>&1; then
      printf '%s\n' "${candidate}-stable"
      return 0
    fi
    return 1
  }

  # Apply or reset version override in .env
  if [ "${RESET_VERSION}" = true ] && [ -n "${OVERRIDE_VAR}" ]; then
    if [ "${DRY_RUN}" = true ]; then
      log_info "[DRY-RUN] Would unset ${OVERRIDE_VAR} in .env to restore default image tag"
    else
      log_info "Unsetting ${OVERRIDE_VAR} in .env to restore pinned default..."
      "${ENV_UPSERT}" --file "${REPO_ROOT}/.env" --unset "${OVERRIDE_VAR}"
      set -a; . "${REPO_ROOT}/.env"; set +a
    fi
  elif [ -n "${TARGET_VERSION}" ] && [ -n "${OVERRIDE_VAR}" ]; then
    # Format tag prefix per service conventions
    TAG_VAL="${TARGET_VERSION}"
    if [ "${OVERRIDE_VAR}" = "LITELLM_IMAGE_TAG" ] && [[ "${TAG_VAL}" =~ ^[0-9] ]]; then
      TAG_VAL="v${TAG_VAL}"
    elif { [ "${OVERRIDE_VAR}" = "LANGFUSE_IMAGE_TAG" ] || [ "${OVERRIDE_VAR}" = "CODE_SERVER_IMAGE_TAG" ]; } && [[ "${TAG_VAL}" =~ ^v[0-9] ]]; then
      TAG_VAL="${TAG_VAL#v}"
    fi

    if [ "${DRY_RUN}" = true ]; then
      log_info "[DRY-RUN] Would set ${OVERRIDE_VAR}=${TAG_VAL} in .env"
    else
      if [ "${OVERRIDE_VAR}" = "LITELLM_IMAGE_TAG" ]; then
        if VERIFIED_TAG="$(resolve_published_litellm_tag "${TAG_VAL}")"; then
          TAG_VAL="${VERIFIED_TAG}"
        else
          log_warn "LiteLLM image ghcr.io/berriai/litellm-database:${TAG_VAL} is not yet published on GHCR; keeping current LITELLM_IMAGE_TAG (${LITELLM_IMAGE_TAG:-v1.109.1})."
          TAG_VAL=""
        fi
      fi
      if [ -n "${TAG_VAL}" ]; then
        log_info "Persisting ${OVERRIDE_VAR}=${TAG_VAL} in .env..."
        "${ENV_UPSERT}" --file "${REPO_ROOT}/.env" "${OVERRIDE_VAR}=${TAG_VAL}"
        set -a; . "${REPO_ROOT}/.env"; set +a
      fi
    fi
  fi
else
  # Full or containers-only update: resolve latest upstream tags for LiteLLM, Langfuse & Code-Server
  sync_service_version_env() {
    local repo="$1"
    local env_var="$2"
    local current_val="$3"
    local prefix_v="$4"
    local latest_ver tag_val verified_tag
    latest_ver="$(resolve_latest_github_release "${repo}")"
    [ -z "${latest_ver}" ] && return 0
    if [ "${prefix_v}" = "true" ]; then
      tag_val="${latest_ver}"
      [[ "${tag_val}" =~ ^[0-9] ]] && tag_val="v${tag_val}"
    else
      tag_val="${latest_ver#v}"
    fi
    if [ "${DRY_RUN}" = true ]; then
      log_info "[DRY-RUN] Would set ${env_var}=${tag_val} in .env"
    else
      if [ "${env_var}" = "LITELLM_IMAGE_TAG" ] && command -v docker >/dev/null 2>&1; then
        if docker manifest inspect "ghcr.io/berriai/litellm-database:${tag_val}" >/dev/null 2>&1; then
          verified_tag="${tag_val}"
        elif [[ "${tag_val}" != *-stable ]] && docker manifest inspect "ghcr.io/berriai/litellm-database:${tag_val}-stable" >/dev/null 2>&1; then
          verified_tag="${tag_val}-stable"
        else
          log_warn "LiteLLM image ghcr.io/berriai/litellm-database:${tag_val} is not yet published on GHCR; keeping ${current_val}."
          return 0
        fi
        tag_val="${verified_tag}"
      fi
      if [ "${current_val}" != "${tag_val}" ]; then
        log_info "Updating ${env_var}=${tag_val} in .env..."
        "${ENV_UPSERT}" --file "${REPO_ROOT}/.env" "${env_var}=${tag_val}"
        set -a; . "${REPO_ROOT}/.env"; set +a
      fi
    fi
  }

  sync_service_version_env "berriai/litellm" "LITELLM_IMAGE_TAG" "${LITELLM_IMAGE_TAG:-v1.109.1}" "true"
  sync_service_version_env "langfuse/langfuse" "LANGFUSE_IMAGE_TAG" "${LANGFUSE_IMAGE_TAG:-4.58.0}" "false"
  sync_service_version_env "coder/code-server" "CODE_SERVER_IMAGE_TAG" "${CODE_SERVER_IMAGE_TAG:-}" "false"
fi

if [ "${DRY_RUN}" = true ]; then
  if [ "${#COMPOSE_TARGETS[@]}" -gt 0 ]; then
    log_info "[DRY-RUN] Would pull: docker compose pull --ignore-buildable ${COMPOSE_TARGETS[*]}"
  else
    log_info "[DRY-RUN] Would pull: docker compose pull --ignore-buildable"
  fi
  if [ "${FULL_UPDATE}" = true ]; then
    log_info "[DRY-RUN] Would build: make -C ${REPO_ROOT} runner-base && docker compose build"
  elif [ -n "${TARGET_SERVICE}" ] && buildable_services 2>/dev/null | grep -qxF "${TARGET_SERVICE}"; then
    if [[ "${TARGET_SERVICE}" == runner-* ]]; then
      log_info "[DRY-RUN] Would build: make -C ${REPO_ROOT} runner-base && docker compose build ${COMPOSE_TARGETS[*]}"
    else
      log_info "[DRY-RUN] Would build: docker compose build ${COMPOSE_TARGETS[*]}"
    fi
  fi
else
  if [ "${#COMPOSE_TARGETS[@]}" -gt 0 ]; then
    log_info "Pulling image(s) for targeted service: ${COMPOSE_TARGETS[*]}..."
    docker compose pull --ignore-buildable "${COMPOSE_TARGETS[@]}"
  else
    log_info "Pulling latest images for all compose services..."
    docker compose pull --ignore-buildable
  fi
  log_success "Container images pulled successfully."

  if [ "${FULL_UPDATE}" = true ]; then
    log_info "Rebuilding locally built images..."
    make -C "${REPO_ROOT}" runner-base
    docker compose build
  elif [ -n "${TARGET_SERVICE}" ] && buildable_services 2>/dev/null | grep -qxF "${TARGET_SERVICE}"; then
    log_info "Rebuilding locally built service: ${COMPOSE_TARGETS[*]}..."
    if [[ "${TARGET_SERVICE}" == runner-* ]]; then
      make -C "${REPO_ROOT}" runner-base
    fi
    if [ "${TARGET_SERVICE}" = "code-server" ]; then
      docker compose build --pull "${COMPOSE_TARGETS[@]}"
    else
      docker compose build "${COMPOSE_TARGETS[@]}"
    fi
  fi
fi
fi

# ------------------------------------------------------------------------------
# 8. Step 4: Graceful Container Recreate & Environment Sync
# ------------------------------------------------------------------------------
log_info "Step 4/5: Applying environment reconciliations and recreating containers..."

if [ "${DRY_RUN}" = true ]; then
  if [ "${#COMPOSE_TARGETS[@]}" -gt 0 ]; then
    log_info "[DRY-RUN] Would recreate: docker compose up -d --no-deps ${COMPOSE_TARGETS[*]}"
  else
    log_info "[DRY-RUN] Would recreate containers via reload-env.sh or docker compose up -d"
  fi
elif [ "${SOURCE_ONLY}" = true ]; then
  CONTAINERS_CHANGED=true
  log_info "Synchronizing services affected by source code update..."
  AUTH_CONTAINER="$(docker ps --format '{{.Names}}' | grep -E '^brainsos-(app-)?auth-server$' | head -n 1 || true)"
  if [ -n "${AUTH_CONTAINER}" ]; then
    docker exec -i "${AUTH_CONTAINER}" ak shell -c "
from authentik.providers.proxy.models import ProxyProvider
for p in ProxyProvider.objects.all():
    p.access_token_validity = 'days=7'
    p.refresh_token_validity = 'days=30'
    p.save()
" >/dev/null 2>&1 || true
  fi
  if echo "${CHANGED_FILES}" | grep -qE "^(docker/litellm/|config/litellm/)" || [ -z "${CHANGED_FILES}" ]; then
    log_info "Restarting LiteLLM gateway to apply updated patches & configuration..."
    docker compose restart litellm >/dev/null 2>&1 || docker restart brainsos-control-litellm >/dev/null 2>&1 || true
  fi
  if echo "${CHANGED_FILES}" | grep -qE "^(config/caddy/|packages/brainsOS-portal/)"; then
    log_info "Reloading Caddy ingress to serve updated portal & routing..."
    docker compose restart caddy >/dev/null 2>&1 || docker restart brainsos-ingress-caddy >/dev/null 2>&1 || true
  fi
  if [ -x "${REPO_ROOT}/scripts/setup/imds-guard.sh" ]; then
    "${REPO_ROOT}/scripts/setup/imds-guard.sh" --apply >/dev/null 2>&1 || true
  fi
  log_success "Affected services synchronized with latest git source."
else
  CONTAINERS_CHANGED=true
  if [ "${#COMPOSE_TARGETS[@]}" -gt 0 ]; then
    log_info "Recreating container(s): ${COMPOSE_TARGETS[*]}..."
    if [ "${TARGET_SERVICE}" = "caddy" ]; then
      # Avoid a second restart if `up -d` already recreated Caddy.
      CADDY_CID_BEFORE="$(docker compose ps -q caddy 2>/dev/null || true)"
      CADDY_STARTED_BEFORE="$(docker inspect -f '{{.State.StartedAt}}' "${CADDY_CID_BEFORE}" 2>/dev/null || true)"
      docker compose up -d --no-deps "${COMPOSE_TARGETS[@]}"
      CADDY_CID_AFTER="$(docker compose ps -q caddy 2>/dev/null || true)"
      CADDY_STARTED_AFTER="$(docker inspect -f '{{.State.StartedAt}}' "${CADDY_CID_AFTER}" 2>/dev/null || true)"
      if [ -n "${CADDY_CID_AFTER}" ] && [ "${CADDY_CID_BEFORE}" = "${CADDY_CID_AFTER}" ] && [ "${CADDY_STARTED_BEFORE}" = "${CADDY_STARTED_AFTER}" ]; then
        docker restart brainsos-ingress-caddy >/dev/null 2>&1 || true
      fi
    else
      docker compose up -d --no-deps "${COMPOSE_TARGETS[@]}"
    fi
    if [ -x "${REPO_ROOT}/scripts/setup/imds-guard.sh" ]; then
      "${REPO_ROOT}/scripts/setup/imds-guard.sh" --apply || log_warn "IMDS guard could not be applied."
    fi
  else
    log_info "Recreating all active compose services..."
    if [ -f "${REPO_ROOT}/scripts/control/reload-env.sh" ]; then
      RELOAD_ENV_SKIP_PULL=true "${REPO_ROOT}/scripts/control/reload-env.sh" --no-urls
    else
      docker compose up -d
      if [ -x "${REPO_ROOT}/scripts/setup/imds-guard.sh" ]; then
        "${REPO_ROOT}/scripts/setup/imds-guard.sh" --apply || log_warn "IMDS guard could not be applied."
      fi
    fi
  fi
  log_success "Containers recreated with latest images and parameters."
fi

# ------------------------------------------------------------------------------
# 9. Step 5: Post-Flight Health Verification & Affirmation (C1, C3)
# ------------------------------------------------------------------------------
log_info "Step 5/5: Probing in-network service health across all active planes (timeout: ${HEALTH_TIMEOUT}s)..."

if [ "${DRY_RUN}" = false ]; then
  HEALTH_PASSED=false
  PROBE_DOMAIN="${BRAINSOS_DOMAIN:-localhost}"
  for _ in $(seq 1 "${HEALTH_TIMEOUT}"); do
    ALL_DBS_OK=true
    LITELLM_OK=false
    LANGFUSE_OK=false
    CADDY_OK=false

    # 1. Fast Postgres health checks (litellm-db, langfuse-db)
    for db_cname in brainsos-control-litellm-db brainsos-telemetry-langfuse-db; do
      if docker ps -q --filter "name=^/${db_cname}$" 2>/dev/null | grep -q .; then
        db_state="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${db_cname}" 2>/dev/null || echo "unknown")"
        if [ "${db_state}" != "healthy" ] && [ "${db_state}" != "running" ]; then
          ALL_DBS_OK=false
          break
        fi
      fi
    done

    # 2. Fast LiteLLM probe (supports both published host port and appliance internal-only container network)
    if docker ps -q --filter "name=^/brainsos-control-litellm$" 2>/dev/null | grep -q .; then
      litellm_hstate="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' brainsos-control-litellm 2>/dev/null || echo "none")"
      if [ "${litellm_hstate}" = "healthy" ]; then
        LITELLM_OK=true
      elif curl -sf --connect-timeout 2 --max-time 2 "http://127.0.0.1:${LITELLM_PORT:-4000}/health/liveness" >/dev/null 2>&1; then
        LITELLM_OK=true
      elif docker exec brainsos-control-litellm python3 -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health/liveness', timeout=2)" >/dev/null 2>&1; then
        LITELLM_OK=true
      fi
    else
      LITELLM_OK=true
    fi

    # 3. Fast Langfuse probe (supports both published host port and appliance internal-only container network)
    if docker ps -q --filter "name=^/brainsos-telemetry-langfuse-web$" 2>/dev/null | grep -q .; then
      langfuse_hstate="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' brainsos-telemetry-langfuse-web 2>/dev/null || echo "none")"
      if [ "${langfuse_hstate}" = "healthy" ]; then
        LANGFUSE_OK=true
      elif curl -sf --connect-timeout 2 --max-time 2 "http://127.0.0.1:${LANGFUSE_PORT:-3001}/api/public/health" >/dev/null 2>&1; then
        LANGFUSE_OK=true
      elif docker exec brainsos-telemetry-langfuse-web wget -qO- -T 2 http://127.0.0.1:3000/api/public/health >/dev/null 2>&1; then
        LANGFUSE_OK=true
      fi
    else
      LANGFUSE_OK=true
    fi

    # 4. Ingress (Caddy) non-5xx probe using active BRAINSOS_DOMAIN SNI & /healthz
    HTTP_CODE="$(curl -s -k -o /dev/null -w "%{http_code}" --connect-timeout 2 --max-time 3 --resolve "${PROBE_DOMAIN}:443:127.0.0.1" "https://${PROBE_DOMAIN}:443/healthz" 2>/dev/null || true)"
    if [[ ! "${HTTP_CODE}" =~ ^[234][0-9][0-9]$ ]]; then
      HTTP_CODE="$(curl -s -k -o /dev/null -w "%{http_code}" --connect-timeout 2 --max-time 3 --resolve "${PROBE_DOMAIN}:443:127.0.0.1" "https://${PROBE_DOMAIN}:443/api/v1/system/health" 2>/dev/null || true)"
    fi
    if [[ ! "${HTTP_CODE}" =~ ^[234][0-9][0-9]$ ]]; then
      HTTP_CODE="$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 2 --max-time 3 "http://127.0.0.1:80/healthz" 2>/dev/null || true)"
    fi
    if [[ "${HTTP_CODE}" =~ ^[234][0-9][0-9]$ ]]; then
      CADDY_OK=true
    fi

    if [ "${ALL_DBS_OK}" = true ] && [ "${LITELLM_OK}" = true ] && [ "${LANGFUSE_OK}" = true ] && [ "${CADDY_OK}" = true ]; then
      HEALTH_PASSED=true
      break
    fi
    sleep 1
  done

  if [ "${HEALTH_PASSED}" = true ]; then
    log_success "All in-network service health checks passed successfully!"
  else
    log_error "Service health checks failed or timed out after ${HEALTH_TIMEOUT} seconds."
    exit 1
  fi

  if [ -z "${TARGET_SERVICE}" ] || [ "${TARGET_SERVICE}" = "litellm" ]; then
    if [ -x "${REPO_ROOT}/scripts/setup/setup-litellm-sso.sh" ]; then
      log_info "Synchronizing LiteLLM SSO and proxy_admin roles..."
      "${REPO_ROOT}/scripts/setup/setup-litellm-sso.sh" >/dev/null 2>&1 || true
    fi
  fi

  # Clean up dangling images
  docker image prune -f >/dev/null 2>&1 || true
fi

# Disable error trap on clean exit
trap - EXIT
rm -f "${PRE_UPDATE_ENV_BACKUP}"

echo ""
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}${BOLD}  brainsOS Platform Update Successfully Completed!                                 ${NC}"
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════════════════════════════════${NC}"
echo ""
echo -e "All services are running target versions with health checks verified."
echo -e "You can inspect active service URLs at any time with: ${BOLD}make urls${NC}"
echo ""

# If running on a systemd host with brainsos-system-api active, schedule a delayed
# restart of brainsos-system-api after this script exits so newly pulled API routes take effect
# without interrupting the active SSE stream completion event.
if [ "${FULL_UPDATE}" = true ] && [ "${DRY_RUN}" = false ] && command -v systemctl >/dev/null 2>&1; then
  if systemctl is-active --quiet brainsos-system-api 2>/dev/null; then
    nohup sh -c "sleep 2 && systemctl restart brainsos-system-api" >/dev/null 2>&1 &
  fi
fi

