#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Tier 4 Appliance Soak & Telemetry Memory Ceiling Verification
# Ticket #431
#
# Audits a live or soaked brainsOS appliance (via AWS SSM --instance-id, direct
# host --local, or offline --snapshot-file) for 12-24h soak stability:
#   - ClickHouse low-memory.xml / low-memory-users.xml / memory-limits.xml
#   - ClickHouse RSS < 50% of 1792m limit (default --max-rss-pct 50)
#   - Langfuse web (1536m) & worker (768m) below memory ceiling + /api/public/health
#   - Host RAM & swap headroom
#   - Zero MEMORY_LIMIT_EXCEEDED / JS heap OOM in logs & ClickHouse system.query_log
#   - All 18 disabled ClickHouse diagnostic tables absent from system.tables
#   - All brainsos-* containers running, healthy, OOMKilled=false, RestartCount=0
#
# Usage:
#   ./scripts/verify/verify-ami-soak.sh (--instance-id <id> | --local) [OPTIONS]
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
  brainsos_load_env() {
    local env_file="$1"
    if [ -f "${env_file}" ]; then
      set -a
      # shellcheck disable=SC1090
      source "${env_file}"
      set +a
    fi
  }
  if [ -x "${REPO_ROOT}/.venv/bin/python" ]; then PYTHON_BIN="${REPO_ROOT}/.venv/bin/python"; else PYTHON_BIN="$(command -v python3 || true)"; fi
fi

INSTANCE_ID=""
AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
LOCAL_MODE=false
DURATION_HOURS="12"
INTERVAL_SECONDS="300"
SNAPSHOT_ONLY=false
MAX_RSS_PCT="50"
MAX_LANGFUSE_PCT="85"
SNAPSHOT_FILE=""
DRY_RUN=false

usage() {
  cat <<EOF
brainsOS Tier 4 Soak & Telemetry Memory Ceiling Verification

Usage:
  ./scripts/verify/verify-ami-soak.sh (--instance-id <id> | --local) [OPTIONS]

Options:
  --instance-id ID        Target EC2 instance ID (i-...) to verify via AWS SSM
  --region REGION         AWS region (Default: ${AWS_REGION})
  --local                 Verify local host + Docker telemetry stack directly
  --duration-hours HOURS  Target soak window in hours (Default: ${DURATION_HOURS})
  --interval-seconds SEC  Sampling interval in continuous mode (Default: ${INTERVAL_SECONDS})
  --snapshot-only         Run a single pass and verify uptime >= --duration-hours
  --max-rss-pct PCT       Max allowed ClickHouse RSS % of container mem_limit (Default: ${MAX_RSS_PCT})
  --max-langfuse-pct PCT  Max allowed Langfuse web/worker memory % of mem_limit (Default: ${MAX_LANGFUSE_PCT})
  --snapshot-file FILE    Evaluate a saved probe JSON payload offline
  --dry-run               Validate CLI args and print execution plan without AWS/Docker calls
  --json                  Emit structured JSON summary to stdout
  -h, --help              Show help and exit 0
EOF
}

WORK_DIR=""
EMITTED_JSON=false
LAST_ERROR=""
MODE=""
TARGET=""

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
  # Guarantee callers using --json still receive a valid JSON failure envelope
  # if CLI validation, preconditions, or collect_probe_json fail before evaluate_probe_json.
  if [ "${rc}" -ne 0 ] && [ "${JSON_OUTPUT}" = true ] && [ "${EMITTED_JSON}" = false ]; then
    local out_mode="${MODE}"
    local out_target="${TARGET}"
    if [ -z "${out_mode}" ]; then
      if [ -n "${SNAPSHOT_FILE}" ]; then
        out_mode="snapshot_file"
        out_target="${SNAPSHOT_FILE}"
      elif [ "${LOCAL_MODE}" = true ]; then
        out_mode="local"
        out_target="localhost"
      elif [ -n "${INSTANCE_ID}" ]; then
        out_mode="ssm"
        out_target="${INSTANCE_ID}"
      else
        out_mode="unknown"
        out_target=""
      fi
    fi
    local err_msg="${LAST_ERROR:-Tier 4 soak verification failed (exit=${rc})}"
    if [ -n "${PYTHON_BIN}" ]; then
      MODE="${out_mode}" \
      TARGET="${out_target}" \
      AWS_REGION="${AWS_REGION}" \
      LAST_ERROR="${err_msg}" \
      "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({
    "schema_version": 1,
    "mode": os.environ["MODE"],
    "target": os.environ["TARGET"],
    "region": os.environ["AWS_REGION"],
    "passed": False,
    "error": os.environ["LAST_ERROR"],
}, indent=2))
PYEOF
    else
      local safe_mode="${out_mode//\\/\\\\}"; safe_mode="${safe_mode//\"/\\\"}"
      local safe_target="${out_target//\\/\\\\}"; safe_target="${safe_target//\"/\\\"}"
      local safe_region="${AWS_REGION//\\/\\\\}"; safe_region="${safe_region//\"/\\\"}"
      local safe_err="${err_msg//\\/\\\\}"; safe_err="${safe_err//\"/\\\"}"
      printf '{"schema_version":1,"mode":"%s","target":"%s","region":"%s","passed":false,"error":"%s"}\n' \
        "${safe_mode}" "${safe_target}" "${safe_region}" "${safe_err}"
    fi
  fi
}
trap cleanup EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    --instance-id)      ami_require_arg_value "$1" "${2:-}"; INSTANCE_ID="$2"; shift 2 ;;
    --region)           ami_require_arg_value "$1" "${2:-}"; AWS_REGION="$2"; shift 2 ;;
    --local)            LOCAL_MODE=true; shift ;;
    --duration-hours)   ami_require_arg_value "$1" "${2:-}"; DURATION_HOURS="$2"; shift 2 ;;
    --interval-seconds) ami_require_arg_value "$1" "${2:-}"; INTERVAL_SECONDS="$2"; shift 2 ;;
    --snapshot-only)    SNAPSHOT_ONLY=true; shift ;;
    --max-rss-pct)      ami_require_arg_value "$1" "${2:-}"; MAX_RSS_PCT="$2"; shift 2 ;;
    --max-langfuse-pct) ami_require_arg_value "$1" "${2:-}"; MAX_LANGFUSE_PCT="$2"; shift 2 ;;
    --snapshot-file)    ami_require_arg_value "$1" "${2:-}"; SNAPSHOT_FILE="$2"; shift 2 ;;
    --dry-run)          DRY_RUN=true; shift ;;
    --json)             JSON_OUTPUT=true; shift ;;
    -h|--help)          usage; exit 0 ;;
    *)                  LAST_ERROR="Unknown option: $1"; log_error "${LAST_ERROR}"; usage >&2; exit 1 ;;
  esac
done

if [ -z "${PYTHON_BIN}" ]; then
  fail_with "python3 is required."
fi

if [ -z "${SNAPSHOT_FILE}" ]; then
  if [ -z "${INSTANCE_ID}" ] && [ "${LOCAL_MODE}" = false ]; then
    LAST_ERROR="Either --instance-id <id> or --local is required."
    log_error "${LAST_ERROR}"
    usage >&2
    exit 1
  fi
  if [ -n "${INSTANCE_ID}" ] && [ "${LOCAL_MODE}" = true ]; then
    fail_with "--instance-id and --local are mutually exclusive."
  fi
fi

if [ -n "${INSTANCE_ID}" ] && [[ ! "${INSTANCE_ID}" =~ ^i-[0-9a-f]{8,17}$ ]]; then
  fail_with "Invalid --instance-id: ${INSTANCE_ID} (expected ^i-[0-9a-f]{8,17}$)"
fi

NUM_ERR="$("${PYTHON_BIN}" - "${DURATION_HOURS}" "${INTERVAL_SECONDS}" "${MAX_RSS_PCT}" "${MAX_LANGFUSE_PCT}" <<'PYEOF'
import math, sys
dur_s, int_s, rss_s, lf_s = sys.argv[1:5]
errs = []
try:
    dur = float(dur_s)
    if not (math.isfinite(dur) and dur > 0.0):
        errs.append("--duration-hours must be > 0")
except ValueError:
    errs.append(f"invalid --duration-hours: {dur_s}")
try:
    iv = int(int_s)
    if iv < 1:
        errs.append("--interval-seconds must be >= 1")
except ValueError:
    errs.append(f"invalid --interval-seconds: {int_s}")
try:
    rss = float(rss_s)
    if not (0.0 < rss < 100.0):
        errs.append("--max-rss-pct must be in (0, 100)")
except ValueError:
    errs.append(f"invalid --max-rss-pct: {rss_s}")
try:
    lf = float(lf_s)
    if not (0.0 < lf < 100.0):
        errs.append("--max-langfuse-pct must be in (0, 100)")
except ValueError:
    errs.append(f"invalid --max-langfuse-pct: {lf_s}")
if errs:
    print("; ".join(errs))
    sys.exit(1)
PYEOF
)" || fail_with "${NUM_ERR:-invalid numeric soak parameter}"

if [ "${LOCAL_MODE}" = true ]; then
  brainsos_load_env "${BRAINSOS_ENV_FILE:-${REPO_ROOT}/.env}"
fi

MODE="ssm"
TARGET="${INSTANCE_ID}"
if [ -n "${SNAPSHOT_FILE}" ]; then
  MODE="snapshot_file"
  TARGET="${SNAPSHOT_FILE}"
elif [ "${LOCAL_MODE}" = true ]; then
  MODE="local"
  TARGET="localhost"
fi

if [ "${DRY_RUN}" = true ]; then
  if [ "${JSON_OUTPUT}" = true ]; then
    EMITTED_JSON=true
    MODE="${MODE}" \
    TARGET="${TARGET}" \
    AWS_REGION="${AWS_REGION}" \
    DURATION_HOURS="${DURATION_HOURS}" \
    INTERVAL_SECONDS="${INTERVAL_SECONDS}" \
    SNAPSHOT_ONLY="${SNAPSHOT_ONLY}" \
    MAX_RSS_PCT="${MAX_RSS_PCT}" \
    MAX_LANGFUSE_PCT="${MAX_LANGFUSE_PCT}" \
    "${PYTHON_BIN}" - <<'PYEOF'
import json, os
print(json.dumps({
    "tier": "tier4-soak",
    "dry_run": True,
    "mode": os.environ["MODE"],
    "target": os.environ["TARGET"],
    "region": os.environ["AWS_REGION"],
    "duration_hours": float(os.environ["DURATION_HOURS"]),
    "interval_seconds": int(os.environ["INTERVAL_SECONDS"]),
    "snapshot_only": os.environ["SNAPSHOT_ONLY"] == "true",
    "max_rss_pct": float(os.environ["MAX_RSS_PCT"]),
    "max_langfuse_pct": float(os.environ["MAX_LANGFUSE_PCT"]),
    "checks": [
        "required_containers_present",
        "container_stability",
        "soak_uptime_window",
        "clickhouse_low_memory_config",
        "clickhouse_rss_ceiling",
        "langfuse_memory_ceiling",
        "host_ram_swap",
        "log_oom_errors",
        "clickhouse_query_log_oom",
        "clickhouse_disabled_tables_absent",
        "langfuse_health",
    ],
    "passed": True,
}, indent=2))
PYEOF
  else
    log_info "[DRY-RUN] Mode=${MODE} Target=${TARGET} DurationHours=${DURATION_HOURS} SnapshotOnly=${SNAPSHOT_ONLY} MaxRssPct=${MAX_RSS_PCT}%"
    log_success "[DRY-RUN] Tier 4 soak verification dry-run passed."
  fi
  exit 0
fi

if [ -n "${SNAPSHOT_FILE}" ] && [ ! -f "${SNAPSHOT_FILE}" ]; then
  fail_with "Snapshot file not found: ${SNAPSHOT_FILE}"
fi

WORK_DIR="$(mktemp -d)"

PROBE_SCRIPT="${WORK_DIR}/soak_probe.sh"
# Self-contained remote/local probe payload executed without sourcing local helpers.
cat > "${PROBE_SCRIPT}" <<'PROBE_EOF'
#!/usr/bin/env bash
set -euo pipefail
python3 - <<'PYEOF'
import json, math, os, re, subprocess, time
from datetime import datetime, timezone

def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=False)

# 1. Host uptime & RAM/swap
sysctl_bin = "/usr/sbin/sysctl" if os.path.isfile("/usr/sbin/sysctl") else "sysctl"
vm_stat_bin = "/usr/bin/vm_stat" if os.path.isfile("/usr/bin/vm_stat") else "vm_stat"
host_uptime = 0.0
if os.path.isfile("/proc/uptime"):
    try:
        with open("/proc/uptime", encoding="utf-8") as fh:
            host_uptime = float(fh.read().split()[0])
    except (OSError, ValueError, IndexError):
        host_uptime = 0.0
else:
    p = run([sysctl_bin, "-n", "kern.boottime"])
    m = re.search(r"sec\s*=\s*(\d+)", p.stdout)
    if m:
        host_uptime = max(0.0, time.time() - int(m.group(1)))

mem_total = 0
mem_avail = 0
swap_total = 0
swap_free = 0
if os.path.isfile("/proc/meminfo"):
    with open("/proc/meminfo", encoding="utf-8") as fh:
        for ln in fh:
            parts = ln.split()
            if len(parts) < 2 or not parts[1].isdigit():
                continue
            val = int(parts[1]) * 1024
            if parts[0] == "MemTotal:":
                mem_total = val
            elif parts[0] == "MemAvailable:":
                mem_avail = val
            elif parts[0] == "SwapTotal:":
                swap_total = val
            elif parts[0] == "SwapFree:":
                swap_free = val
else:
    mt_p = run([sysctl_bin, "-n", "hw.memsize"])
    if mt_p.returncode == 0 and mt_p.stdout.strip().isdigit():
        mem_total = int(mt_p.stdout.strip())
    vs_p = run([vm_stat_bin])
    if vs_p.returncode == 0 and vs_p.stdout:
        ps_m = re.search(r"page size of (\d+) bytes", vs_p.stdout)
        page_sz = int(ps_m.group(1)) if ps_m else 4096
        avail_pages = 0
        for ln in vs_p.stdout.splitlines():
            for lbl in ("Pages free:", "Pages inactive:", "Pages speculative:"):
                if ln.startswith(lbl):
                    num_s = ln.split(":", 1)[1].strip().rstrip(".")
                    if num_s.isdigit():
                        avail_pages += int(num_s)
        if avail_pages > 0:
            mem_avail = avail_pages * page_sz

# 2. Discover brainsos-* containers
ps_proc = run(["docker", "ps", "-a", "--format", "{{.Names}}"])
all_names = [ln.strip() for ln in ps_proc.stdout.splitlines() if ln.strip()]
target_names = [
    n for n in all_names
    if re.match(r"^brainsos-(ingress|control|app|agent|telemetry|sandbox-gateway)", n)
]

def parse_size(sz_str):
    m = re.match(r"^\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGTPE]?i?B)\s*$", str(sz_str or ""), re.I)
    if not m:
        return 0
    num = float(m.group(1))
    unit = m.group(2).lower()
    mults = {
        "b": 1, "kb": 1000, "mb": 1000**2, "gb": 1000**3, "tb": 1000**4, "pb": 1000**5, "eb": 1000**6,
        "kib": 1024, "mib": 1024**2, "gib": 1024**3, "tib": 1024**4, "pib": 1024**5, "eib": 1024**6,
    }
    return int(num * mults.get(unit, 1))

def parse_pct(pct_str):
    cleaned = str(pct_str or "").strip().rstrip("%").strip()
    if not cleaned or cleaned.lower() in ("--", "n/a", "na", "-"):
        return 0.0
    try:
        val = float(cleaned)
    except ValueError:
        return 0.0
    return val if (math.isfinite(val) and val >= 0.0) else 0.0

stats_map = {}
if target_names:
    st_proc = run(["docker", "stats", "--no-stream", "--format", "{{.Name}}\t{{.MemUsage}}\t{{.MemPerc}}", *target_names])
    for ln in st_proc.stdout.splitlines():
        cols = ln.split("\t")
        if len(cols) >= 3:
            cname = cols[0].strip()
            usage_parts = cols[1].split("/")
            used_b = parse_size(usage_parts[0]) if usage_parts else 0
            lim_b = parse_size(usage_parts[1]) if len(usage_parts) > 1 else 0
            pct = parse_pct(cols[2])
            stats_map[cname] = {"used_bytes": used_b, "limit_bytes": lim_b, "pct": pct}

containers = {}
now_utc = datetime.now(timezone.utc)
if target_names:
    insp = json.loads(run(["docker", "inspect", *target_names]).stdout or "[]")
    for item in insp:
        name = item["Name"].lstrip("/")
        state = item["State"]
        started_raw = state.get("StartedAt", "")
        uptime_s = 0.0
        if started_raw and not started_raw.startswith("0001-01-01"):
            try:
                norm = re.sub(r"\.\d+", "", started_raw).replace("Z", "+00:00")
                uptime_s = max(0.0, (now_utc - datetime.fromisoformat(norm)).total_seconds())
            except ValueError:
                uptime_s = 0.0
        health_obj = state.get("Health")
        health = health_obj.get("Status", "none") if health_obj else "none"
        st_info = stats_map.get(name, {})
        raw_rc = item.get("RestartCount")
        containers[name] = {
            "status": state.get("Status", "unknown"),
            "running": bool(state.get("Running")),
            "health": health,
            # Pass raw RestartCount through so evaluate_probe_json's canonical
            # parse_restart_count() enforces fail-closed validation across all modes.
            "restart_count": raw_rc if isinstance(raw_rc, (type(None), bool, int, float, str)) else repr(raw_rc),
            "oom_killed": bool(state.get("OOMKilled", False)),
            "uptime_seconds": uptime_s,
            "mem_limit_bytes": int((item.get("HostConfig") or {}).get("Memory") or 0),
            "stats_used_bytes": st_info.get("used_bytes", 0),
            "stats_limit_bytes": st_info.get("limit_bytes", 0),
            "stats_pct": st_info.get("pct", 0.0),
        }

# 3. ClickHouse deep checks
ch_name = "brainsos-telemetry-clickhouse"
ch_cfg = {}
for key, path in [
    ("low_memory_xml", "/etc/clickhouse-server/config.d/low-memory.xml"),
    ("low_memory_users_xml", "/etc/clickhouse-server/users.d/low-memory-users.xml"),
    ("memory_limits_xml", "/etc/clickhouse-server/config.d/memory-limits.xml"),
]:
    ch_cfg[key] = run(["docker", "exec", ch_name, "test", "-f", path]).returncode == 0

ch_rss_bytes = 0
rss_proc = run([
    "docker", "exec", ch_name, "sh", "-c",
    "awk '/VmRSS:/ {print $2 * 1024}' /proc/1/status 2>/dev/null || ps -eo rss= | awk '{s+=$1} END {print s*1024}'",
])
if rss_proc.returncode == 0 and rss_proc.stdout.strip().isdigit():
    ch_rss_bytes = int(rss_proc.stdout.strip())
elif ch_name in containers:
    ch_rss_bytes = containers[ch_name]["stats_used_bytes"]

ch_limit_bytes = 0
if ch_name in containers and containers[ch_name]["mem_limit_bytes"] > 0:
    ch_limit_bytes = containers[ch_name]["mem_limit_bytes"]
else:
    cg_proc = run(["docker", "exec", ch_name, "cat", "/sys/fs/cgroup/memory.max"])
    if cg_proc.returncode == 0 and cg_proc.stdout.strip().isdigit():
        ch_limit_bytes = int(cg_proc.stdout.strip())
    else:
        ch_limit_bytes = 1792 * 1024 * 1024

disabled_regex = (
    "^(trace_log|text_log|metric_log|latency_log|error_log|asynchronous_metric_log|"
    "query_thread_log|query_views_log|query_metric_log|part_log|session_log|"
    "processors_profile_log|opentelemetry_span_log|asynchronous_insert_log|"
    "backup_log|s3queue_log|blob_storage_log|background_schedule_pool_log)(_[0-9]+)?$"
)
ch_tables_sql = (
    "SELECT name FROM system.tables WHERE database = 'system' "
    f"AND match(name, '{disabled_regex}') FORMAT TabSeparated"
)
tbl_proc = run([
    "docker", "exec", ch_name, "sh", "-c",
    'clickhouse-client --user "${CLICKHOUSE_USER:-default}" --password "${CLICKHOUSE_PASSWORD:-}" --query "$1"',
    "_", ch_tables_sql,
])
present_disabled = [ln.strip() for ln in tbl_proc.stdout.splitlines() if ln.strip()]

# ClickHouse exception_code 241 is MEMORY_LIMIT_EXCEEDED; checking system.query_log
# catches query-level memory rejections even when the server process does not OOM.
qlog_sql = (
    "SELECT countIf(exception_code = 241 OR positionCaseInsensitive(exception, 'MEMORY_LIMIT_EXCEEDED') > 0), "
    "count() FROM system.query_log FORMAT TabSeparated"
)
qlog_proc = run([
    "docker", "exec", ch_name, "sh", "-c",
    'clickhouse-client --user "${CLICKHOUSE_USER:-default}" --password "${CLICKHOUSE_PASSWORD:-}" --query "$1"',
    "_", qlog_sql,
])
qlog_stdout = qlog_proc.stdout or ""
qlog_ok = qlog_proc.returncode == 0
oom_queries = 0
total_qlog = 0
if qlog_ok and "\t" in qlog_stdout:
    try:
        lines = [ln for ln in qlog_stdout.strip().splitlines() if ln.strip()]
        parts = lines[-1].split("\t") if lines else []
        if len(parts) != 2:
            qlog_ok = False
        else:
            parsed_oom = int(parts[0])
            parsed_total = int(parts[1])
            if parsed_oom < 0 or parsed_total < 0:
                qlog_ok = False
            else:
                oom_queries = parsed_oom
                total_qlog = parsed_total
    except (ValueError, IndexError):
        qlog_ok = False
else:
    qlog_ok = False

# 4. Log OOM scan
oom_re = re.compile(
    r"MEMORY_LIMIT_EXCEEDED|Memory limit \(.*\) exceeded|JavaScript heap out of memory|ERR_WORKER_OUT_OF_MEMORY|Cannot allocate memory",
    re.I,
)
log_oom = {}
for key, cname in [
    ("clickhouse", "brainsos-telemetry-clickhouse"),
    ("langfuse_web", "brainsos-telemetry-langfuse-web"),
    ("langfuse_worker", "brainsos-telemetry-langfuse-worker"),
]:
    lp = run(["docker", "logs", "--since", "25h", cname])
    combined = (lp.stdout or "") + "\n" + (lp.stderr or "")
    hits = [ln for ln in combined.splitlines() if oom_re.search(ln)]
    log_oom[key] = {"count": len(hits), "samples": [h[:200] for h in hits[:5]]}

# 5. Langfuse health
lf_health = {"ok": False, "status": "unknown"}
lf_proc = run(["docker", "exec", "brainsos-telemetry-langfuse-web", "wget", "-qO-", "http://127.0.0.1:3000/api/public/health"])
if lf_proc.returncode == 0 and lf_proc.stdout.strip():
    try:
        lf_json = json.loads(lf_proc.stdout)
        lf_health = {"ok": lf_json.get("status") == "OK", "status": lf_json.get("status")}
    except json.JSONDecodeError:
        lf_health = {"ok": False, "status": lf_proc.stdout[:80]}

payload = {
    "host": {
        "uptime_seconds": host_uptime,
        "mem_total_bytes": mem_total,
        "mem_available_bytes": mem_avail,
        "swap_total_bytes": swap_total,
        "swap_free_bytes": swap_free,
    },
    "containers": containers,
    "clickhouse": {
        "configs": ch_cfg,
        "rss_bytes": ch_rss_bytes,
        "limit_bytes": ch_limit_bytes,
        "disabled_tables_present": present_disabled,
        "disabled_tables_query_ok": tbl_proc.returncode == 0,
        "query_log_ok": qlog_ok,
        "query_log_oom_count": oom_queries,
        "query_log_total_rows": total_qlog,
    },
    "log_oom": log_oom,
    "langfuse_health": lf_health,
}
print("__BRAINSOS_SOAK_PROBE_BEGIN__")
print(json.dumps(payload))
print("__BRAINSOS_SOAK_PROBE_END__")
PYEOF
PROBE_EOF

extract_probe_payload() {
  local out_json="$1"
  local raw_probe="$2"
  RAW_PROBE="${raw_probe}" "${PYTHON_BIN}" - "${out_json}" <<'PYEOF'
import os, sys
raw = os.environ["RAW_PROBE"]
begin_marker = "__BRAINSOS_SOAK_PROBE_BEGIN__"
end_marker = "__BRAINSOS_SOAK_PROBE_END__"
if begin_marker not in raw or end_marker not in raw:
    print("Soak probe output missing begin/end JSON markers", file=sys.stderr)
    sys.exit(1)
b = raw.index(begin_marker) + len(begin_marker)
e = raw.index(end_marker, b)
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    fh.write(raw[b:e].strip())
PYEOF
}

collect_probe_json() {
  local out_json="$1"
  if [ -n "${SNAPSHOT_FILE}" ]; then
    cp "${SNAPSHOT_FILE}" "${out_json}"
    return 0
  fi

  if [ "${LOCAL_MODE}" = true ]; then
    if ! docker info >/dev/null 2>&1; then
      LAST_ERROR="Local Docker daemon is not reachable."
      log_error "${LAST_ERROR}"
      return 1
    fi
    local raw
    raw="$(bash "${PROBE_SCRIPT}")"
    if ! extract_probe_payload "${out_json}" "${raw}"; then
      LAST_ERROR="Failed to extract local soak probe JSON payload."
      return 1
    fi
    return 0
  fi

  # SSM mode
  if ! ami_ssm_is_online "${AWS_REGION}" "${INSTANCE_ID}"; then
    LAST_ERROR="SSM instance ${INSTANCE_ID} is not Online."
    log_error "${LAST_ERROR}"
    return 1
  fi

  local probe_b64
  probe_b64="$(ami_b64_encode_file "${PROBE_SCRIPT}")"
  ami_ssm_send_and_wait "${AWS_REGION}" "${INSTANCE_ID}" "${PYTHON_BIN}" "${probe_b64}" 60 "pipe" \
    'StandardOutputContent'
  if [ "${AMI_SSM_STATUS}" != "Success" ]; then
    LAST_ERROR="SSM soak probe failed (status=${AMI_SSM_STATUS})"
    log_error "${LAST_ERROR}"
    return 1
  fi

  if ! extract_probe_payload "${out_json}" "${AMI_SSM_OUTPUT}"; then
    LAST_ERROR="Failed to extract SSM soak probe JSON payload."
    return 1
  fi
}

evaluate_probe_json() {
  local probe_file="$1"
  local eval_file="$2"
  local require_uptime="$3"
  local samples_count="$4"

  PROBE_FILE="${probe_file}" \
  MODE="${MODE}" \
  TARGET="${TARGET}" \
  AWS_REGION="${AWS_REGION}" \
  SNAPSHOT_ONLY="${SNAPSHOT_ONLY}" \
  REQUIRE_UPTIME="${require_uptime}" \
  DURATION_HOURS="${DURATION_HOURS}" \
  MAX_RSS_PCT="${MAX_RSS_PCT}" \
  MAX_LANGFUSE_PCT="${MAX_LANGFUSE_PCT}" \
  SAMPLES_COUNT="${samples_count}" \
  "${PYTHON_BIN}" - "${eval_file}" <<'PYEOF'
import json, os, re, sys

def parse_restart_count(val):
    # Why: Checking current `running`/`healthy` state alone misses a transient
    # flap where a container crashed and auto-restarted between 300s soak polls.
    # Requiring cumulative `RestartCount == 0`—while rejecting bools, floats,
    # and negative/non-numeric strings—fails closed on any unexpected restart.
    if val is None:
        return 0
    if isinstance(val, bool):
        return None
    if isinstance(val, int):
        return val if val >= 0 else None
    if isinstance(val, str):
        s = val.strip()
        if not re.fullmatch(r"[+-]?[0-9]+", s):
            return None
        try:
            n = int(s, 10)
        except ValueError:
            return None
        return n if n >= 0 else None
    return None

with open(os.environ["PROBE_FILE"], encoding="utf-8") as fh:
    probe = json.load(fh)
duration_hours = float(os.environ["DURATION_HOURS"])
target_secs = duration_hours * 3600.0
max_rss_pct = float(os.environ["MAX_RSS_PCT"])
max_lf_pct = float(os.environ["MAX_LANGFUSE_PCT"])
require_uptime = os.environ["REQUIRE_UPTIME"] == "true"

REQUIRED_CONTAINERS = [
    "brainsos-ingress-caddy",
    "brainsos-control-litellm",
    "brainsos-control-litellm-db",
    "brainsos-control-secrets",
    "brainsos-sandbox-gateway",
    "brainsos-app-auth-server",
    "brainsos-app-auth-worker",
    "brainsos-app-auth-db",
    "brainsos-app-auth-redis",
    "brainsos-telemetry-clickhouse",
    "brainsos-telemetry-langfuse-web",
    "brainsos-telemetry-langfuse-worker",
    "brainsos-telemetry-langfuse-db",
    "brainsos-telemetry-redis",
    "brainsos-telemetry-minio",
    "brainsos-telemetry-lens",
]

containers = probe.get("containers") or {}
checks = {}

# 1. required_containers_present
missing = [c for c in REQUIRED_CONTAINERS if c not in containers]
checks["required_containers_present"] = {
    "passed": len(missing) == 0,
    "detail": (
        f"{len(REQUIRED_CONTAINERS)}/{len(REQUIRED_CONTAINERS)} required containers present"
        if not missing else f"Missing containers: {missing}"
    ),
}

# 2. container_stability
unstable = []
for cname, cinfo in containers.items():
    if cinfo.get("status") != "running":
        unstable.append(f"{cname}: status={cinfo.get('status')}")
    if cinfo.get("running") is not True:
        unstable.append(f"{cname}: running={cinfo.get('running')}")
    raw_rc = cinfo.get("restart_count")
    parsed_rc = parse_restart_count(raw_rc)
    if cinfo.get("restart_count_invalid") or parsed_rc is None or parsed_rc > 0:
        shown_rc = cinfo.get("restart_count_raw", raw_rc)
        unstable.append(f"{cname}: RestartCount={shown_rc}")
    if cinfo.get("oom_killed") is True:
        unstable.append(f"{cname}: OOMKilled=true")
    health = cinfo.get("health", "none")
    if health not in ("healthy", "none"):
        unstable.append(f"{cname}: health={health}")
checks["container_stability"] = {
    "passed": len(containers) > 0 and len(unstable) == 0,
    "detail": (
        f"{len(containers)} containers running, RestartCount=0, OOMKilled=false"
        if (len(containers) > 0 and not unstable) else "; ".join(unstable or ["no containers found"])
    ),
}

# 3. soak_uptime_window
host_up = float((probe.get("host") or {}).get("uptime_seconds", 0.0))
ch_up = float((containers.get("brainsos-telemetry-clickhouse") or {}).get("uptime_seconds", 0.0))
lfw_up = float((containers.get("brainsos-telemetry-langfuse-web") or {}).get("uptime_seconds", 0.0))
lfwk_up = float((containers.get("brainsos-telemetry-langfuse-worker") or {}).get("uptime_seconds", 0.0))
if require_uptime:
    up_ok = min(host_up, ch_up, lfw_up, lfwk_up) >= target_secs
    checks["soak_uptime_window"] = {
        "passed": up_ok,
        "detail": f"host={int(host_up)}s, clickhouse={int(ch_up)}s, langfuse_web={int(lfw_up)}s, langfuse_worker={int(lfwk_up)}s (target={int(target_secs)}s)",
    }
else:
    checks["soak_uptime_window"] = {
        "passed": True,
        "detail": f"continuous sampling mode (host={int(host_up)}s)",
    }

# 4. clickhouse_low_memory_config
ch = probe.get("clickhouse") or {}
cfgs = ch.get("configs") or {}
missing_cfgs = [k for k in ("low_memory_xml", "low_memory_users_xml", "memory_limits_xml") if not cfgs.get(k)]
checks["clickhouse_low_memory_config"] = {
    "passed": len(missing_cfgs) == 0,
    "detail": "low-memory.xml, low-memory-users.xml, memory-limits.xml mounted" if not missing_cfgs else f"Missing ClickHouse configs: {missing_cfgs}",
}

# 5. clickhouse_rss_ceiling
rss_b = int(ch.get("rss_bytes") or 0)
lim_b = int(ch.get("limit_bytes") or 0)
rss_pct = (rss_b / lim_b * 100.0) if (rss_b > 0 and lim_b > 0) else 100.0
checks["clickhouse_rss_ceiling"] = {
    "passed": rss_b > 0 and lim_b > 0 and rss_pct < max_rss_pct,
    "rss_bytes": rss_b,
    "limit_bytes": lim_b,
    "rss_pct": round(rss_pct, 2),
}

# 6. langfuse_memory_ceiling
def _lf_metrics(cname, fallback_lim):
    c = containers.get(cname) or {}
    running = (c.get("running") is True) and (c.get("status") == "running")
    used_bytes = int(c.get("stats_used_bytes") or 0)
    pct = float(c.get("stats_pct") or 0.0)
    if pct <= 0.0 and used_bytes > 0:
        lim = int(c.get("mem_limit_bytes") or fallback_lim)
        pct = (float(used_bytes) / float(lim) * 100.0) if lim > 0 else 100.0
    valid = running and used_bytes > 0 and 0.0 < pct < max_lf_pct
    return round(pct, 2), used_bytes, valid

web_pct, web_used, web_ok = _lf_metrics("brainsos-telemetry-langfuse-web", 1536 * 1024 * 1024)
worker_pct, worker_used, worker_ok = _lf_metrics("brainsos-telemetry-langfuse-worker", 768 * 1024 * 1024)
checks["langfuse_memory_ceiling"] = {
    "passed": web_ok and worker_ok,
    "web_pct": web_pct,
    "worker_pct": worker_pct,
    "web_used_bytes": web_used,
    "worker_used_bytes": worker_used,
}

# 7. host_ram_swap
host = probe.get("host") or {}
mem_tot = int(host.get("mem_total_bytes") or 0)
mem_av = int(host.get("mem_available_bytes") or 0)
sw_tot = int(host.get("swap_total_bytes") or 0)
sw_free = int(host.get("swap_free_bytes") or 0)
ram_used_pct = ((mem_tot - mem_av) / mem_tot * 100.0) if mem_tot > 0 else 100.0
swap_used_pct = ((sw_tot - sw_free) / sw_tot * 100.0) if sw_tot > 0 else 0.0
ram_ok = (mem_tot > 0) and (mem_av >= 256 * 1024 * 1024 and ram_used_pct < 92.0)
swap_ok = (sw_tot == 0) or (swap_used_pct < 80.0)
checks["host_ram_swap"] = {
    "passed": ram_ok and swap_ok,
    "mem_total_mb": round(mem_tot / (1024 * 1024), 1),
    "mem_available_mb": round(mem_av / (1024 * 1024), 1),
    "swap_used_pct": round(swap_used_pct, 2),
}

# 8. log_oom_errors
log_oom = probe.get("log_oom") or {}
hits_map = {k: int((log_oom.get(k) or {}).get("count", 0)) for k in ("clickhouse", "langfuse_web", "langfuse_worker")}
checks["log_oom_errors"] = {
    "passed": all(v == 0 for v in hits_map.values()),
    "hits": hits_map,
}

# 9. clickhouse_query_log_oom
qlog_ok = ch.get("query_log_ok") is True
raw_oom_q = ch.get("query_log_oom_count", 0)
raw_total_qlog = ch.get("query_log_total_rows", 0)
try:
    if isinstance(raw_oom_q, (bool, float)) or isinstance(raw_total_qlog, (bool, float)):
        raise ValueError("non-integer query_log count")
    oom_q = int(raw_oom_q)
    total_qlog = int(raw_total_qlog)
    if oom_q < 0 or total_qlog < 0:
        qlog_ok = False
except (TypeError, ValueError):
    qlog_ok = False
    oom_q = 0
    total_qlog = 0
checks["clickhouse_query_log_oom"] = {
    "passed": qlog_ok and oom_q == 0 and total_qlog >= 0,
    "oom_queries": oom_q,
    "total_query_log_rows": total_qlog,
}

# 10. clickhouse_disabled_tables_absent
tbl_q_ok = bool(ch.get("disabled_tables_query_ok", True))
present_tables = list(ch.get("disabled_tables_present") or [])
checks["clickhouse_disabled_tables_absent"] = {
    "passed": tbl_q_ok and len(present_tables) == 0,
    "present_tables": present_tables,
}

# 11. langfuse_health
lf_h = probe.get("langfuse_health") or {}
checks["langfuse_health"] = {
    "passed": bool(lf_h.get("ok")) and lf_h.get("status") == "OK",
    "status": lf_h.get("status"),
}

failed_checks = [k for k, v in checks.items() if not v.get("passed")]
report = {
    "schema_version": 1,
    "mode": os.environ["MODE"],
    "target": os.environ["TARGET"],
    "region": os.environ["AWS_REGION"],
    "snapshot_only": os.environ["SNAPSHOT_ONLY"] == "true",
    "duration_hours": duration_hours,
    "max_rss_pct": max_rss_pct,
    "samples_collected": int(os.environ["SAMPLES_COUNT"]),
    "passed": len(failed_checks) == 0,
    "failed_checks": failed_checks,
    "checks": checks,
}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(report, fh, indent=2)
sys.exit(0 if report["passed"] else 1)
PYEOF
}

PROBE_JSON="${WORK_DIR}/probe.json"
EVAL_JSON="${WORK_DIR}/eval.json"

if [ -n "${SNAPSHOT_FILE}" ] || [ "${SNAPSHOT_ONLY}" = true ]; then
  log_info "Running Tier 4 soak snapshot audit (mode=${MODE}, target=${TARGET}, duration>=${DURATION_HOURS}h)..."
  collect_probe_json "${PROBE_JSON}"
  EVAL_RC=0
  evaluate_probe_json "${PROBE_JSON}" "${EVAL_JSON}" "true" "1" || EVAL_RC=$?
  if [ "${JSON_OUTPUT}" = true ]; then
    EMITTED_JSON=true
    cat "${EVAL_JSON}"
  else
    if [ "${EVAL_RC}" -eq 0 ]; then
      log_success "Tier 4 soak snapshot audit PASSED!"
    else
      log_error "Tier 4 soak snapshot audit FAILED:"
      cat "${EVAL_JSON}" >&2
    fi
  fi
  exit "${EVAL_RC}"
fi

# Continuous sampling loop
START_EPOCH="$(date +%s)"
TARGET_END="$("${PYTHON_BIN}" - "${START_EPOCH}" "${DURATION_HOURS}" <<'PYEOF'
import sys
print(int(int(sys.argv[1]) + max(1, float(sys.argv[2]) * 3600.0)))
PYEOF
)"
SAMPLES=0

log_info "Starting Tier 4 continuous soak sampling (mode=${MODE}, duration=${DURATION_HOURS}h, interval=${INTERVAL_SECONDS}s)..."
while true; do
  SAMPLES=$((SAMPLES + 1))
  collect_probe_json "${PROBE_JSON}"
  EVAL_RC=0
  evaluate_probe_json "${PROBE_JSON}" "${EVAL_JSON}" "false" "${SAMPLES}" || EVAL_RC=$?
  if [ "${EVAL_RC}" -ne 0 ]; then
    if [ "${JSON_OUTPUT}" = true ]; then
      EMITTED_JSON=true
      cat "${EVAL_JSON}"
    else
      log_error "Tier 4 soak invariant failed on sample #${SAMPLES}:"
      cat "${EVAL_JSON}" >&2
    fi
    exit "${EVAL_RC}"
  fi
  NOW_EPOCH="$(date +%s)"
  if [ "${NOW_EPOCH}" -ge "${TARGET_END}" ]; then
    break
  fi
  REMAINING=$((TARGET_END - NOW_EPOCH))
  SLEEP_FOR="${INTERVAL_SECONDS}"
  if [ "${REMAINING}" -lt "${SLEEP_FOR}" ]; then
    SLEEP_FOR="${REMAINING}"
  fi
  if [ "${SLEEP_FOR}" -gt 0 ]; then
    sleep "${SLEEP_FOR}"
  fi
done

if [ "${JSON_OUTPUT}" = true ]; then
  EMITTED_JSON=true
  cat "${EVAL_JSON}"
else
  log_success "Tier 4 continuous soak PASSED (${SAMPLES} sample(s))!"
fi
