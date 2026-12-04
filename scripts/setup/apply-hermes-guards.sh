#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Apply Hermes Runtime Guards (Ticket #295)
# Idempotently enforces the runtime guards the email -> run -> reply pipeline
# relies on, then recreates the shared Hermes runner so they take effect:
#
#   1. gateway.api_server.max_concurrent_runs: 1 in the LIVE runner config
#      (${BRAINSOS_RUNNERS_DIR}/hermes/config.yaml). bootstrap-env.sh seeds that
#      file with `cp -n`, so template changes never reach existing hosts.
#   2. monitoring.gateway_health_export.enabled: false and
#      monitoring.export.otlp.enabled: false in the same live config (#299).
#      Legacy configs (ticket #19) exported content-free gateway-health spans
#      to Langfuse, flooding it with empty `hermes.gateway_health` traces.
#   3. The read-only brainsOS provider plugin mount
#      (docker/hermes/plugins/model-providers -> /opt/data/plugins/model-providers)
#      that tags Hermes -> LiteLLM requests and sets `no-log` so LiteLLM does not
#      duplicate the Hermes Langfuse trace.
#
# Usage:
#   ./scripts/setup/apply-hermes-guards.sh            # apply + recreate runner-hermes
#   ./scripts/setup/apply-hermes-guards.sh --check    # verify only, no changes
#
# Recreating runner-hermes interrupts any in-flight run (the worker sends the
# sender a failure email). Stop the queue worker first if that matters.
# ==============================================================================

# -e: abort on failure, -u: forbid unset variables, -o pipefail: catch pipeline errors.
set -euo pipefail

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
  REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
fi
cd "${REPO_ROOT}"

CHECK_ONLY=false
for arg in "$@"; do
  case "${arg}" in
    --check) CHECK_ONLY=true ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) log_error "Unknown argument: ${arg}"; exit 2 ;;
  esac
done

# Rule 13: never act on an unconfigured clone.
if [ ! -f "${REPO_ROOT}/.env" ]; then
  log_error "No .env found in ${REPO_ROOT}; this host is not an execution host. Aborting."
  exit 1
fi
set -a
# shellcheck disable=SC1091
. "${REPO_ROOT}/.env"
set +a

DATA_ROOT="${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}"
RUNNERS_ROOT="${BRAINSOS_RUNNERS_DIR:-${DATA_ROOT}/runners}"
LIVE_CONFIG="${RUNNERS_ROOT}/hermes/config.yaml"
PLUGIN_DIR="${REPO_ROOT}/docker/hermes/plugins/model-providers/brainsos-litellm-session"
LANGFUSE_PLUGIN_DIR="${REPO_ROOT}/docker/hermes/plugins/observability/langfuse"
PYTHON_BIN="${REPO_ROOT}/.venv/bin/python"
[ -x "${PYTHON_BIN}" ] || PYTHON_BIN="python3"

if [ ! -f "${LIVE_CONFIG}" ]; then
  log_error "Live Hermes config not found at ${LIVE_CONFIG}. Run ./scripts/control/bootstrap-env.sh first."
  exit 1
fi
if [ ! -f "${PLUGIN_DIR}/__init__.py" ]; then
  log_error "Provider plugin missing at ${PLUGIN_DIR}."
  exit 1
fi
if [ ! -f "${LANGFUSE_PLUGIN_DIR}/__init__.py" ] || [ ! -f "${LANGFUSE_PLUGIN_DIR}/plugin.yaml" ]; then
  log_error "Langfuse observability plugin files (plugin.yaml + __init__.py) missing at ${LANGFUSE_PLUGIN_DIR}."
  exit 1
fi

# --- 1. max_concurrent_runs guard (comment-preserving where possible) ---------
GUARD_MODE="apply"
${CHECK_ONLY} && GUARD_MODE="check"
# Single-quoted 'PY' prevents Bash from expanding $ variables inside Python.
GUARD_RESULT="$("${PYTHON_BIN}" - "${LIVE_CONFIG}" "${GUARD_MODE}" <<'PY'
import re
import sys

import yaml

path, mode = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    text = fh.read()
cfg = yaml.safe_load(text) or {}
gateway = cfg.get("gateway") if isinstance(cfg.get("gateway"), dict) else None
api = gateway.get("api_server") if gateway and isinstance(gateway.get("api_server"), dict) else None
current = api.get("max_concurrent_runs") if api else None

if current == 1:
    print("ok")
    sys.exit(0)
if mode == "check":
    print(f"missing:{current}")
    sys.exit(0)

if current is not None and re.search(r"^(\s+)max_concurrent_runs:\s*\S+", text, re.M):
    text = re.sub(r"^(\s+)max_concurrent_runs:\s*\S+", r"\1max_concurrent_runs: 1", text, count=1, flags=re.M)
elif gateway is None:
    block = (
        "\n# brainsOS Rule 3 guard (#295): one agent run at a time; enforced by "
        "scripts/setup/apply-hermes-guards.sh\n"
        "gateway:\n  api_server:\n    max_concurrent_runs: 1\n"
    )
    text = text.rstrip("\n") + "\n" + block
else:
    # A gateway section exists without the key: fall back to a YAML round-trip (drops comments).
    cfg.setdefault("gateway", {}).setdefault("api_server", {})["max_concurrent_runs"] = 1
    text = yaml.safe_dump(cfg, sort_keys=False, allow_unicode=True)

with open(path, "w", encoding="utf-8") as fh:
    fh.write(text)
check = (yaml.safe_load(text) or {}).get("gateway", {}).get("api_server", {}).get("max_concurrent_runs")
print("applied" if check == 1 else f"failed:{check}")
PY
)"

case "${GUARD_RESULT}" in
  ok) log_success "Live config already has gateway.api_server.max_concurrent_runs: 1" ;;
  applied) log_success "Set gateway.api_server.max_concurrent_runs: 1 in ${LIVE_CONFIG}" ;;
  missing:*)
    log_error "Guard missing in live config (current: ${GUARD_RESULT#missing:})."
    exit 1 ;;
  *) log_error "Could not apply max_concurrent_runs guard: ${GUARD_RESULT}"; exit 1 ;;
esac

# --- 1b. Monitoring export guard (#299) ----------------------------------------
MONITOR_RESULT="$("${PYTHON_BIN}" - "${LIVE_CONFIG}" "${GUARD_MODE}" <<'PY'
import sys

import yaml

path, mode = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    text = fh.read()
cfg = yaml.safe_load(text) or {}


def section(root, *keys):
    node = root
    for key in keys:
        node = node.get(key) if isinstance(node, dict) else None
    return node if isinstance(node, dict) else {}


def drift(c):
    out = []
    if section(c, "monitoring", "gateway_health_export").get("enabled") is not False:
        out.append("monitoring.gateway_health_export.enabled")
    if section(c, "monitoring", "export", "otlp").get("enabled") is not False:
        out.append("monitoring.export.otlp.enabled")
    installed = c.get("_left_core_installed")
    if not isinstance(installed, list) or "langfuse" not in installed:
        out.append("_left_core_installed.langfuse")
    enabled_plugins = section(c, "plugins").get("enabled")
    if not isinstance(enabled_plugins, list):
        out.append("plugins.enabled")
    else:
        for req_plugin in ("observability/langfuse", "model-providers/brainsos-litellm-session"):
            if req_plugin not in enabled_plugins:
                out.append(f"plugins.enabled.{req_plugin}")
    return out


found = drift(cfg)
if not found:
    print("ok")
    sys.exit(0)
if mode == "check":
    print("missing:" + ",".join(found))
    sys.exit(0)

# Structural change: YAML round-trip (comments in the live copy are not preserved).
monitoring = cfg.setdefault("monitoring", {})
if not isinstance(monitoring, dict):
    monitoring = cfg["monitoring"] = {}
ghe = monitoring.setdefault("gateway_health_export", {})
if not isinstance(ghe, dict):
    ghe = monitoring["gateway_health_export"] = {}
ghe.update({"enabled": False, "metrics_enabled": False, "diagnostic_events_enabled": False,
            "warning_error_events_enabled": False})
export = monitoring.setdefault("export", {})
if not isinstance(export, dict):
    export = monitoring["export"] = {}
otlp = export.setdefault("otlp", {})
if not isinstance(otlp, dict):
    otlp = export["otlp"] = {}
otlp["enabled"] = False
installed = cfg.get("_left_core_installed")
if not isinstance(installed, list):
    installed = []
if "langfuse" not in installed:
    installed.append("langfuse")
cfg["_left_core_installed"] = installed
plugins_cfg = cfg.setdefault("plugins", {})
if not isinstance(plugins_cfg, dict):
    plugins_cfg = cfg["plugins"] = {}
enabled_plugins = plugins_cfg.get("enabled")
if not isinstance(enabled_plugins, list):
    enabled_plugins = []
for req_plugin in ("observability/langfuse", "model-providers/brainsos-litellm-session"):
    if req_plugin not in enabled_plugins:
        enabled_plugins.append(req_plugin)
plugins_cfg["enabled"] = enabled_plugins

text = yaml.safe_dump(cfg, sort_keys=False, allow_unicode=True)
with open(path, "w", encoding="utf-8") as fh:
    fh.write(text)
left = drift(yaml.safe_load(text) or {})
print("applied" if not left else "failed:" + ",".join(left))
PY
)"

case "${MONITOR_RESULT}" in
  ok) log_success "Live config already has gateway-health / OTLP monitoring export disabled & langfuse left-core marker set" ;;
  applied) log_success "Updated monitoring export & langfuse left-core marker in ${LIVE_CONFIG}" ;;
  missing:*)
    log_error "Monitoring/plugin guard missing in live config: ${MONITOR_RESULT#missing:}"
    exit 1 ;;
  *) log_error "Could not apply monitoring export guard: ${MONITOR_RESULT}"; exit 1 ;;
esac

if ${CHECK_ONLY}; then
  if docker compose exec -T runner-hermes test -f /opt/data/plugins/model-providers/brainsos-litellm-session/__init__.py 2>/dev/null && \
     docker compose exec -T runner-hermes test -f /opt/hermes/plugins/observability/langfuse/plugin.yaml 2>/dev/null && \
     docker compose exec -T runner-hermes test -f /opt/hermes/plugins/observability/langfuse/__init__.py 2>/dev/null; then
    log_success "Provider and Langfuse observability plugins are mounted in runner-hermes."
  else
    log_error "Provider or Langfuse observability plugin is NOT mounted in runner-hermes (run without --check)."
    exit 1
  fi
  exit 0
fi

# --- 2. Recreate runner-hermes so config + plugin mount take effect -----------
log_info "Recreating runner-hermes to apply guards..."
docker compose up -d --force-recreate runner-hermes

HERMES_PORT="${HERMES_RUNNER_PORT:-8642}"
log_info "Waiting for Hermes API on 127.0.0.1:${HERMES_PORT}..."
for _ in $(seq 1 60); do
  if curl -fsS -m 3 "http://127.0.0.1:${HERMES_PORT}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 3
done
if ! curl -fsS -m 3 "http://127.0.0.1:${HERMES_PORT}/health" >/dev/null 2>&1; then
  log_error "Hermes API did not become healthy within 180s."
  exit 1
fi
log_success "Hermes API is healthy."

# --- 3. Verify inside the container --------------------------------------------
if docker compose exec -T runner-hermes test -f /opt/data/plugins/model-providers/brainsos-litellm-session/__init__.py; then
  log_success "Provider plugin mounted at /opt/data/plugins/model-providers/brainsos-litellm-session"
else
  log_error "Provider plugin mount missing inside runner-hermes."
  exit 1
fi
if docker compose exec -T runner-hermes test -f /opt/hermes/plugins/observability/langfuse/plugin.yaml && \
   docker compose exec -T runner-hermes test -f /opt/hermes/plugins/observability/langfuse/__init__.py; then
  log_success "Langfuse observability plugin mounted at /opt/hermes/plugins/observability/langfuse (plugin.yaml + __init__.py)"
else
  log_error "Langfuse observability plugin mount (plugin.yaml + __init__.py) missing inside runner-hermes."
  exit 1
fi
if docker compose exec -T runner-hermes grep -q 'NO_LOG_FIELD = "no-log"' /opt/data/plugins/model-providers/brainsos-litellm-session/__init__.py; then
  log_success "Provider plugin sets LiteLLM no-log (Hermes owns the Langfuse trace)"
else
  log_error "Mounted provider plugin is stale (no-log flag missing)."
  exit 1
fi
if docker compose exec -T runner-hermes grep -Eq '^\s+max_concurrent_runs:\s*1\b' /opt/data/config.yaml; then
  log_success "runner-hermes sees gateway.api_server.max_concurrent_runs: 1"
else
  log_error "runner-hermes config does not show max_concurrent_runs: 1"
  exit 1
fi

log_success "Hermes runtime guards applied."
