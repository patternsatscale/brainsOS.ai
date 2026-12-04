"""Offline unit and mock-sandbox verification tests for the Tier 2-4 AMI verification suite.

Covers:
  - Tier 2: scripts/verify/verify-ami-coldboot.sh
  - Tier 3: scripts/verify/verify-ami-browser-e2e.sh + scripts/verify/helpers/browser_e2e.py
  - Tier 4: scripts/verify/verify-ami-soak.sh
  - CI Parity: bash -n, executable permissions, single-quoted heredoc gate, zero private refs

All tests run strictly offline with zero live AWS EC2/SSM or network calls.
"""

from __future__ import annotations

import argparse
import ast
import base64
import hashlib
import http.client
import http.server
import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_VERIFY = REPO_ROOT / "scripts" / "verify"
COLDBOOT_SH = SCRIPTS_VERIFY / "verify-ami-coldboot.sh"
BROWSER_E2E_SH = SCRIPTS_VERIFY / "verify-ami-browser-e2e.sh"
BROWSER_E2E_PY = SCRIPTS_VERIFY / "helpers" / "browser_e2e.py"
SOAK_SH = SCRIPTS_VERIFY / "verify-ami-soak.sh"

# Canonical 16 containers expected across local and SSM AMI soak checks (single source of truth).
_REQUIRED_CONTAINERS = (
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
)


def _load_browser_helper():
    spec = importlib.util.spec_from_file_location("browser_e2e", str(BROWSER_E2E_PY))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _scrubbed_env(fake_bin: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    """Build an isolated env whose PATH prepends ``fake_bin`` ahead of system bins."""
    # Putting fake_bin first intercepts `aws`, `docker`, and `curl` calls in shell scripts
    # under test while keeping real bash/python/coreutils available from /usr/bin:/bin.
    env = {
        "HOME": os.environ.get("HOME", "/tmp"),
        "USER": os.environ.get("USER", "testuser"),
        "PATH": f"{fake_bin}:/usr/bin:/bin",
        "AWS_EC2_METADATA_DISABLED": "true",
        "AWS_ACCESS_KEY_ID": "test-access-key",
        "AWS_SECRET_ACCESS_KEY": "test-secret-key",
        "AWS_DEFAULT_REGION": "us-east-1",
    }
    if extra:
        env.update(extra)
    return env


def _install_sleep_shim(fake_bin: Path) -> None:
    p = fake_bin / "sleep"
    p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    p.chmod(0o755)


def _make_healthy_soak_probe(
    *,
    host_uptime: float = 46800.0,
    container_uptime: float = 46750.0,
    mem_total_bytes: int = 16 * 1024**3,
    mem_available_bytes: int = 6 * 1024**3,
    ch_rss_bytes: int = 335_544_320,
    ch_limit_bytes: int = 1_879_048_192,
    ch_restart: int = 0,
    oom_log_hits: int = 0,
    query_log_oom: int = 0,
    disabled_tables: list[str] | None = None,
    langfuse_status: str = "OK",
    low_memory_xml: bool = True,
    langfuse_web_used_bytes: int = 200_000_000,
    langfuse_web_pct: float = 27.3,
    langfuse_web_running: bool = True,
    langfuse_web_status: str = "running",
    langfuse_worker_used_bytes: int = 200_000_000,
    langfuse_worker_pct: float = 26.0,
) -> dict:
    containers = {}
    for cname in _REQUIRED_CONTAINERS:
        rc = ch_restart if cname == "brainsos-telemetry-clickhouse" else 0
        if cname == "brainsos-telemetry-langfuse-web":
            pct = langfuse_web_pct
            used_b = langfuse_web_used_bytes
            c_status = langfuse_web_status
            c_running = langfuse_web_running
        elif cname == "brainsos-telemetry-langfuse-worker":
            pct = langfuse_worker_pct
            used_b = langfuse_worker_used_bytes
            c_status = "running"
            c_running = True
        else:
            pct = 5.0
            used_b = ch_rss_bytes if "clickhouse" in cname else 200_000_000
            c_status = "running"
            c_running = True
        containers[cname] = {
            "status": c_status,
            "running": c_running,
            "health": "healthy",
            "restart_count": rc,
            "oom_killed": False,
            "uptime_seconds": container_uptime,
            "mem_limit_bytes": ch_limit_bytes if "clickhouse" in cname else 1_610_612_736,
            "stats_used_bytes": used_b,
            "stats_limit_bytes": ch_limit_bytes,
            "stats_pct": pct,
        }
    return {
        "host": {
            "uptime_seconds": host_uptime,
            "mem_total_bytes": mem_total_bytes,
            "mem_available_bytes": mem_available_bytes,
            "swap_total_bytes": 0,
            "swap_free_bytes": 0,
        },
        "containers": containers,
        "clickhouse": {
            "configs": {
                "low_memory_xml": low_memory_xml,
                "low_memory_users_xml": True,
                "memory_limits_xml": True,
            },
            "rss_bytes": ch_rss_bytes,
            "limit_bytes": ch_limit_bytes,
            "disabled_tables_present": disabled_tables or [],
            "disabled_tables_query_ok": True,
            "query_log_ok": True,
            "query_log_oom_count": query_log_oom,
            "query_log_total_rows": 412,
        },
        "log_oom": {
            "clickhouse": {"count": oom_log_hits, "samples": []},
            "langfuse_web": {"count": 0, "samples": []},
            "langfuse_worker": {"count": 0, "samples": []},
        },
        "langfuse_health": {"ok": langfuse_status == "OK", "status": langfuse_status},
    }


def _install_fake_coldboot_tools(
    fake_bin: Path,
    state_dir: Path,
    *,
    return_404: bool = False,
    ssm_status: str = "Success",
) -> Path:
    aws_log = state_dir / "aws_calls.jsonl"
    curl_state = state_dir / "curl_state.json"
    curl_state.write_text(
        json.dumps({"root_polls": 0, "wizard_completed": False}),
        encoding="utf-8",
    )

    aws_shim = f"""#!{sys.executable}
import json, os, sys
from pathlib import Path

log_file = Path({str(aws_log)!r})
with log_file.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
svc = args[0] if len(args) > 0 else ""
op = args[1] if len(args) > 1 else ""

if svc == "ec2" and op == "describe-security-groups":
    print("sg-0123456789abcdef0")
elif svc == "iam" and op == "get-instance-profile":
    print("brainsos-appliance")
elif svc == "ec2" and op == "run-instances":
    print("i-0fedcba9876543210")
elif svc == "ec2" and op == "wait":
    sys.exit(0)
elif svc == "ec2" and op == "describe-instances":
    joined = " ".join(args)
    if "PublicDnsName" in joined:
        print("ec2-203-0-113-10.compute-1.amazonaws.com")
    elif "PublicIpAddress" in joined:
        print("203.0.113.10")
    elif "State.Name" in joined:
        print("running")
elif svc == "ec2" and op == "terminate-instances":
    sys.exit(0)
elif svc == "ssm" and op == "describe-instance-information":
    print("Online")
elif svc == "ssm" and op == "send-command":
    print("cmd-coldboot-001")
elif svc == "ssm" and op == "get-command-invocation":
    joined = " ".join(args)
    if "--query Status" in joined or ("Status" in args and "StandardOutputContent" not in joined):
        print({ssm_status!r})
    else:
        if {ssm_status!r} == "Success":
            print("\\n".join([
                "JOB_VERIFIED: job-coldboot-001",
                "CONTAINERS_HEALTHY: 25/25",
                "OPENBAO_VERIFIED",
                "AUTHENTIK_CONFIG_VERIFIED: providers=8, session_duration=days=7",
                "SANDBOX_GATEWAY_VERIFIED",
                "GITEA_VERIFIED",
                "CLICKHOUSE_VERIFIED: mem_limit=1879048192, mem_perc=18.20%",
                "COLD_BOOT_FLEET_AND_MAIL_OK",
                "TIER2_ALL_SSM_CHECKS_OK",
            ]))
        else:
            print("SSM audit failed")
"""
    (fake_bin / "aws").write_text(aws_shim, encoding="utf-8")
    (fake_bin / "aws").chmod(0o755)

    curl_shim = f"""#!{sys.executable}
import json, sys
from pathlib import Path

state_path = Path({str(curl_state)!r})
state = json.loads(state_path.read_text(encoding="utf-8"))

args = sys.argv[1:]
out_file = None
hdr_file = None
write_out = None
cookie_jar = None
head_only = False
follow = False
url = ""

i = 0
while i < len(args):
    a = args[i]
    if a in ("-o", "--output"):
        out_file = args[i + 1]; i += 2
    elif a in ("-D", "--dump-header"):
        hdr_file = args[i + 1]; i += 2
    elif a in ("-w", "--write-out"):
        write_out = args[i + 1]; i += 2
    elif a in ("-c", "--cookie-jar"):
        cookie_jar = args[i + 1]; i += 2
    elif a in ("-b", "--cookie", "-X", "-H", "-d", "--data-binary", "--connect-timeout", "--max-time", "--max-redirs"):
        i += 2
    elif a in ("-I", "--head"):
        head_only = True; i += 1
    elif a in ("-L", "--location"):
        follow = True; i += 1
    elif a.startswith("http://") or a.startswith("https://"):
        url = a; i += 1
    else:
        i += 1

body = ""
headers = "HTTP/1.1 200 OK\\r\\n"
code = "200"

if url.endswith("/api/v1/system/identity"):
    body = json.dumps({{"firstboot_wizard_completed": state["wizard_completed"]}})
elif url.endswith("/api/v1/system/csrf"):
    body = json.dumps({{"csrf_token": "csrf-tok-001"}})
    if cookie_jar:
        Path(cookie_jar).write_text("brainsos_csrf_token=csrf-tok-001\\n", encoding="utf-8")
elif url.endswith("/api/v1/system/firstboot/session"):
    body = json.dumps({{"authenticated": True, "wizard_session": True}})
    if cookie_jar:
        prev = Path(cookie_jar).read_text(encoding="utf-8") if Path(cookie_jar).exists() else ""
        Path(cookie_jar).write_text(prev + "brainsos_wizard_session=wiz-sess-001\\n", encoding="utf-8")
elif url.endswith("/api/v1/system/setup"):
    headers = "HTTP/1.1 200 OK\\r\\nX-Job-ID: job-coldboot-001\\r\\n"
    state["wizard_completed"] = True
    state_path.write_text(json.dumps(state), encoding="utf-8")
elif "/api/v1/system/jobs/" in url:
    body = json.dumps({{"status": "success", "exit_code": 0}})
elif url.endswith("/editor/"):
    code = "302"
    headers = "HTTP/1.1 302 Found\\r\\nLocation: https://example/application/o/authorize/\\r\\n"
elif "203.0.113.10" in url:
    code = "302"
    headers = "HTTP/1.1 302 Found\\r\\nLocation: https://ec2-203-0-113-10.compute-1.amazonaws.com/\\r\\n"
else:
    if {return_404!r} and not state["wizard_completed"]:
        code = "404"
        headers = "HTTP/1.1 404 Not Found\\r\\n"
    elif state["wizard_completed"]:
        if follow:
            code = "200"
            body = "<html><body>Authentik Login</body></html>"
        else:
            code = "302"
            headers = "HTTP/1.1 302 Found\\r\\nLocation: https://ec2-203-0-113-10.compute-1.amazonaws.com/application/o/authorize/?client_id=portal\\r\\n"
    else:
        state["root_polls"] += 1
        state_path.write_text(json.dumps(state), encoding="utf-8")
        if state["root_polls"] == 1:
            code = "503"
            headers = "HTTP/1.1 503 Service Unavailable\\r\\n"
        else:
            code = "200"
            headers = "HTTP/1.1 200 OK\\r\\n"

if hdr_file:
    Path(hdr_file).write_text(headers, encoding="utf-8")
if out_file and out_file != "/dev/null":
    Path(out_file).write_text(body, encoding="utf-8")
elif head_only:
    sys.stdout.write(headers)
elif not out_file and body:
    sys.stdout.write(body)

if write_out == "%{{http_code}}":
    sys.stdout.write(code)
"""
    (fake_bin / "curl").write_text(curl_shim, encoding="utf-8")
    (fake_bin / "curl").chmod(0o755)
    return aws_log


# ==============================================================================
# Part A — Tier 2 (verify-ami-coldboot.sh)
# ==============================================================================


@pytest.mark.e2e
@pytest.mark.tier2
def test_tier2_coldboot_help_and_dry_run(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    aws_log = tmp_path / "aws.log"
    (fake_bin / "aws").write_text(
        f"#!/usr/bin/env bash\necho \"$*\" >> {aws_log}\nexit 99\n",
        encoding="utf-8",
    )
    (fake_bin / "aws").chmod(0o755)
    env = _scrubbed_env(fake_bin)

    help_proc = subprocess.run(
        ["bash", str(COLDBOOT_SH), "--help"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert help_proc.returncode == 0
    for flag in ("--ami", "--existing-instance", "--domain", "--skip-wizard", "--json", "--dry-run"):
        assert flag in help_proc.stdout

    dry_proc = subprocess.run(
        ["bash", str(COLDBOOT_SH), "--dry-run", "--ami", "ami-0123456789abcdef0", "--json"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert dry_proc.returncode == 0, dry_proc.stderr
    assert not aws_log.exists(), "Dry-run must not invoke aws CLI"
    payload = json.loads(dry_proc.stdout)
    assert payload["dry_run"] is True
    assert payload["passed"] is True
    assert payload["ami_id"] == "ami-0123456789abcdef0"


@pytest.mark.e2e
@pytest.mark.tier2
@pytest.mark.parametrize(
    "bad_args",
    [
        [],
        ["--ami", "not-an-ami"],
        ["--existing-instance", "bad-inst"],
        ["--ami", "ami-0123456789abcdef0", "--superuser-username", "admin"],
        ["--ami", "ami-0123456789abcdef0", "--superuser-username", "akadmin"],
        ["--ami", "ami-0123456789abcdef0", "--tls-mode", "invalid"],
        ["--unknown-flag"],
    ],
)
def test_tier2_coldboot_missing_and_invalid_args_fail_closed(tmp_path: Path, bad_args: list[str]):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    env = _scrubbed_env(fake_bin)
    proc = subprocess.run(
        ["bash", str(COLDBOOT_SH), *bad_args],
        env=env, capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0


@pytest.mark.e2e
@pytest.mark.tier2
def test_tier2_coldboot_fake_aws_ssm_full_flow(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    state_dir = tmp_path / "state"
    state_dir.mkdir()
    _install_sleep_shim(fake_bin)
    aws_log = _install_fake_coldboot_tools(fake_bin, state_dir)

    env = _scrubbed_env(fake_bin)
    proc = subprocess.run(
        ["bash", str(COLDBOOT_SH), "--ami", "ami-0123456789abcdef0", "--json"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={proc.stdout}"
    data = json.loads(proc.stdout)
    assert data["passed"] is True
    assert data["wizard_completed"] is True
    assert data["wizard_job_id"] == "job-coldboot-001"
    for chk, status in data["checks"].items():
        assert status == "passed", f"{chk} was {status}"

    calls = [json.loads(line) for line in aws_log.read_text(encoding="utf-8").splitlines()]
    run_inst_calls = [c for c in calls if c[:2] == ["ec2", "run-instances"]]
    assert len(run_inst_calls) == 1
    assert "c7g.xlarge" in run_inst_calls[0]
    assert any("HttpTokens=required" in tok for tok in run_inst_calls[0])
    ssm_calls = [c for c in calls if c[:2] == ["ssm", "send-command"]]
    assert len(ssm_calls) == 1
    assert any(c[:2] == ["ec2", "terminate-instances"] for c in calls)

    params_idx = ssm_calls[0].index("--parameters") + 1
    params_obj = json.loads(ssm_calls[0][params_idx])
    cmd_str = params_obj["commands"][0]
    b64_m = re.search(r"echo\s+'?([A-Za-z0-9+/=]+)'?\s*\|\s*base64\s+-d", cmd_str)
    assert b64_m is not None, f"Could not extract AUDIT_B64 from SSM command: {cmd_str[:200]}"
    decoded_ssm = base64.b64decode(b64_m.group(1)).decode("utf-8")
    assert not re.search(
        r"docker\s+exec[^\n;]*(?:brainsos-control-secrets|brainsos-app-git)[^\n;]*\bpython3?\b",
        decoded_ssm,
    )
    assert "wget" in decoded_ssm and "/v1/sys/internal/ui/mounts" in decoded_ssm
    assert "IFS= read -r BAO_TOKEN" in decoded_ssm
    assert "auth/approle/login -" in decoded_ssm
    assert '"-K", "-"' in decoded_ssm and "/api/v1/repos/" in decoded_ssm
    assert "MSG_ID" in decoded_ssm and "Re: Coldboot Ping Test" in decoded_ssm


@pytest.mark.e2e
@pytest.mark.tier2
def test_tier2_coldboot_fails_on_404_window_or_ssm_failure(tmp_path: Path):
    # Case 1: 404 window during cold boot (short-circuit loop with --skip-wizard=false won't wait long if sleep is shimmed)
    fake_bin1 = tmp_path / "bin1"
    fake_bin1.mkdir()
    state1 = tmp_path / "state1"
    state1.mkdir()
    _install_sleep_shim(fake_bin1)
    aws_log1 = _install_fake_coldboot_tools(fake_bin1, state1, return_404=True)
    proc1 = subprocess.run(
        ["bash", str(COLDBOOT_SH), "--ami", "ami-0123456789abcdef0"],
        env=_scrubbed_env(fake_bin1), capture_output=True, text=True, check=False,
    )
    assert proc1.returncode != 0
    calls1 = [json.loads(ln) for ln in aws_log1.read_text(encoding="utf-8").splitlines()]
    assert any(c[:2] == ["ec2", "terminate-instances"] for c in calls1)

    # Case 2: SSM failure exits non-zero and terminates instance
    fake_bin2 = tmp_path / "bin2"
    fake_bin2.mkdir()
    state2 = tmp_path / "state2"
    state2.mkdir()
    _install_sleep_shim(fake_bin2)
    aws_log2 = _install_fake_coldboot_tools(fake_bin2, state2, ssm_status="Failed")
    proc2 = subprocess.run(
        ["bash", str(COLDBOOT_SH), "--ami", "ami-0123456789abcdef0", "--json"],
        env=_scrubbed_env(fake_bin2), capture_output=True, text=True, check=False,
    )
    assert proc2.returncode != 0
    calls2 = [json.loads(ln) for ln in aws_log2.read_text(encoding="utf-8").splitlines()]
    assert any(c[:2] == ["ec2", "terminate-instances"] for c in calls2)


def _extract_ssm_eof_block(script_text: str) -> str:
    # Single-quoted <<'SSM_EOF' keeps the outer bash script from expanding variables inside
    # the remote audit payload; extracting it lets pytest statically audit the target script.
    m = re.search(
        r"cat > \"\$\{SSM_AUDIT_SCRIPT\}\" <<'SSM_EOF'\n(.*?)\nSSM_EOF",
        script_text,
        re.DOTALL,
    )
    assert m is not None, "SSM_EOF heredoc not found in verify-ami-coldboot.sh"
    return m.group(1)


def _extract_python_heredocs(block_text: str) -> list[str]:
    # Each embedded `python3 - <<'PYEOF'` snippet is parsed via `ast.parse` so tests verify
    # container exec arguments without needing live AWS/SSM infrastructure.
    return re.findall(
        r"python3\s+-\s+<<'PYEOF'\n(.*?)\nPYEOF",
        block_text,
        re.DOTALL,
    )


@pytest.mark.e2e
@pytest.mark.tier2
def test_tier2_coldboot_no_python_in_minimal_containers_and_stdin_secrets():
    text = COLDBOOT_SH.read_text(encoding="utf-8")
    ssm_block = _extract_ssm_eof_block(text)

    for scope in (text, ssm_block):
        assert not re.search(
            r"docker\s+exec[^\n;]*(?:brainsos-control-secrets|brainsos-app-git)[^\n;]*\bpython3?\b",
            scope,
        )

    heredocs = _extract_python_heredocs(ssm_block)
    assert len(heredocs) >= 5
    for idx, py_src in enumerate(heredocs):
        tree = ast.parse(py_src, filename=f"ssm_heredoc_{idx}.py")
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Attribute)
                and node.func.attr == "run"
                and node.args
                and isinstance(node.args[0], ast.List)
            ):
                str_elts = [
                    elt.value
                    for elt in node.args[0].elts
                    if isinstance(elt, ast.Constant) and isinstance(elt.value, str)
                ]
                if "brainsos-control-secrets" in str_elts or "brainsos-app-git" in str_elts:
                    assert "python" not in str_elts and "python3" not in str_elts, (
                        f"Minimal container subprocess.run must not invoke python: {str_elts}"
                    )

    # OpenBao uses wget (unauth) + bao read sys/internal/ui/mounts + stdin BAO_TOKEN + stdin AppRole
    assert "v1/sys/internal/ui/mounts" in ssm_block
    assert "wget" in ssm_block
    assert '"sys/internal/ui/mounts"' in ssm_block
    assert not re.search(r'"-e",\s*f?"BAO_TOKEN=', ssm_block)
    assert "-e BAO_TOKEN=" not in ssm_block
    assert "IFS= read -r BAO_TOKEN" in ssm_block
    assert "auth/approle/login -" in ssm_block
    assert 'f"role_id=' not in ssm_block and 'f"secret_id=' not in ssm_block

    # Gitea uses curl + -K - stdin config
    assert "brainsos-app-git" in ssm_block
    assert '"-K", "-"' in ssm_block
    assert "/api/healthz" in ssm_block and "/api/v1/repos/" in ssm_block

    # Bash 3.2 set -u safe PROFILE_ARG expansion & specific Maildir check
    assert '${PROFILE_ARG[@]+"${PROFILE_ARG[@]}"}' in text
    assert not re.search(r'(?<!\+)\s*"\$\{PROFILE_ARG\[@\]\}"', text)
    assert "MSG_ID" in ssm_block and "Re: Coldboot Ping Test" in ssm_block


@pytest.mark.e2e
@pytest.mark.tier2
def test_tier2_coldboot_empty_profile_arg_and_setup_error_diagnostics(tmp_path: Path):
    # Case A: Empty PROFILE_ARG=() under set -u when iam get-instance-profile fails
    fake_bin_a = tmp_path / "bin_a"
    fake_bin_a.mkdir()
    state_a = tmp_path / "state_a"
    state_a.mkdir()
    _install_sleep_shim(fake_bin_a)
    aws_log_a = _install_fake_coldboot_tools(fake_bin_a, state_a)
    aws_orig = (fake_bin_a / "aws").read_text(encoding="utf-8")
    (fake_bin_a / "aws").write_text(
        aws_orig.replace('print("brainsos-appliance")', "sys.exit(1)"),
        encoding="utf-8",
    )
    proc_a = subprocess.run(
        ["bash", str(COLDBOOT_SH), "--ami", "ami-0123456789abcdef0", "--json"],
        env=_scrubbed_env(fake_bin_a), capture_output=True, text=True, check=False,
    )
    assert proc_a.returncode == 0, f"stderr={proc_a.stderr}\nstdout={proc_a.stdout}"
    assert "unbound variable" not in proc_a.stderr
    calls_a = [json.loads(ln) for ln in aws_log_a.read_text(encoding="utf-8").splitlines()]
    run_a = [c for c in calls_a if c[:2] == ["ec2", "run-instances"]][0]
    assert "--iam-instance-profile" not in run_a

    # Case B: Setup POST 403 error logs http_status and bounded body without leaking password
    fake_bin_b = tmp_path / "bin_b"
    fake_bin_b.mkdir()
    state_b = tmp_path / "state_b"
    state_b.mkdir()
    _install_sleep_shim(fake_bin_b)
    _install_fake_coldboot_tools(fake_bin_b, state_b)
    curl_orig = (fake_bin_b / "curl").read_text(encoding="utf-8")
    curl_403 = curl_orig.replace(
        'headers = "HTTP/1.1 200 OK\\r\\nX-Job-ID: job-coldboot-001\\r\\n"',
        'code = "403"\n    headers = "HTTP/1.1 403 Forbidden\\r\\n"\n    body = \'{"detail":"Setup failed"}\'',
    )
    (fake_bin_b / "curl").write_text(curl_403, encoding="utf-8")
    secret_pw = "SecretPass!99"
    proc_b = subprocess.run(
        [
            "bash", str(COLDBOOT_SH),
            "--ami", "ami-0123456789abcdef0",
            "--superuser-password", secret_pw,
            "--json",
        ],
        env=_scrubbed_env(fake_bin_b), capture_output=True, text=True, check=False,
    )
    assert proc_b.returncode != 0
    assert "http_status='HTTP/1.1 403 Forbidden'" in proc_b.stderr
    assert "Setup failed" in proc_b.stderr
    assert secret_pw not in proc_b.stderr
    assert secret_pw not in proc_b.stdout


@pytest.mark.e2e
@pytest.mark.tier2
def test_tier2_coldboot_ssm_openbao_and_gitea_blocks_mock_docker(tmp_path: Path):
    ssm_block = _extract_ssm_eof_block(COLDBOOT_SH.read_text(encoding="utf-8"))
    heredocs = _extract_python_heredocs(ssm_block)
    openbao_py = next(h for h in heredocs if "OPENBAO_VERIFIED" in h)
    gitea_py = next(h for h in heredocs if "GITEA_VERIFIED" in h)

    etc_dir = tmp_path / "etc_brainsos"
    approle_dir = tmp_path / "approle"
    git_dir = tmp_path / "data_git"
    etc_dir.mkdir()
    approle_dir.mkdir()
    git_dir.mkdir()

    seal_f = etc_dir / "openbao-seal.json"
    sys_f = etc_dir / "openbao-system-api.token"
    oidc_f = etc_dir / "openbao-oidc-sync.token"
    approle_f = approle_dir / "egress-approle.env"
    cred_f = git_dir / "credentials"
    for p, content in [
        (seal_f, json.dumps({"unseal_key": "unseal-123"})),
        (sys_f, "sys-tok-secret\n"),
        (oidc_f, "oidc-tok-secret\n"),
        (approle_f, 'OPENBAO_ROLE_ID="role-123"\nOPENBAO_SECRET_ID="sec-456"\n'),
        (cred_f, "http://verifyops:tok%2Babc@127.0.0.1:3000\n"),
    ]:
        p.write_text(content, encoding="utf-8")
        p.chmod(0o600)

    docker_calls = tmp_path / "docker_calls.jsonl"
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "git").write_text(
        f"#!{sys.executable}\n"
        "import sys\n"
        "if 'remote.origin.url' in sys.argv:\n"
        "    print('http://127.0.0.1:3000/verifyops/agent-box.git')\n",
        encoding="utf-8",
    )
    (fake_bin / "git").chmod(0o755)

    docker_shim = f"""#!{sys.executable}
import json, sys
from pathlib import Path

stdin_data = sys.stdin.read() if not sys.stdin.isatty() else ""
Path({str(docker_calls)!r}).open("a", encoding="utf-8").write(
    json.dumps({{"argv": sys.argv[1:], "stdin": stdin_data}}) + "\\n"
)
args = sys.argv[1:]
joined = " ".join(args)
if "brainsos-control-secrets" in args:
    if "bao status" in joined:
        print(json.dumps({{"initialized": True, "sealed": False}}))
    elif "wget" in joined and "ui/mounts" in joined:
        # Mirrors OpenBao 2.2.0 empirical behavior: unauth ui/mounts has empty secret dict
        print(json.dumps({{"data": {{"auth": {{"oidc/": {{"type": "oidc"}}}}, "secret": {{}}}}}}))
    elif "sys/internal/ui/mounts" in args:
        assert "sys-tok-secret" in stdin_data
        print(json.dumps({{"data": {{"auth": {{"oidc/": {{"type": "oidc"}}}}, "secret": {{"secret/": {{"type": "kv"}}}}}}}}))
    elif "kv" in args and "secret/tools" in args:
        assert ("sys-tok-secret" in stdin_data) or ("ar-tok-789" in stdin_data)
        print(json.dumps({{"data": {{"data": {{}}}}}}))
    elif "auth/oidc/config" in args:
        assert "oidc-tok-secret" in stdin_data
        print(json.dumps({{"data": {{"oidc_client_id": "openbao-vault", "default_role": "admin", "oidc_discovery_url": "https://x/application/o/openbao-vault/"}}}}))
    elif "auth/oidc/role/admin" in args:
        assert "oidc-tok-secret" in stdin_data
        print(json.dumps({{"data": {{"token_policies": ["openbao-admin"]}}}}))
    elif "auth/approle/login -" in joined:
        payload = json.loads(stdin_data)
        assert payload == {{"role_id": "role-123", "secret_id": "sec-456"}}
        print(json.dumps({{"auth": {{"client_token": "ar-tok-789"}}}}))
    elif "token" in args and "revoke" in args:
        assert "ar-tok-789" in stdin_data
elif "brainsos-app-git" in args:
    if "http://127.0.0.1:3000/api/healthz" in joined:
        print("200")
    elif "/api/v1/repos/verifyops/agent-box" in joined:
        assert 'header = "Authorization: token tok+abc"' in stdin_data
        print(json.dumps({{"name": "agent-box"}}))
        sys.stdout.write("200")
"""
    (fake_bin / "docker").write_text(docker_shim, encoding="utf-8")
    (fake_bin / "docker").chmod(0o755)

    openbao_patched = (
        openbao_py.replace("/etc/brainsos/openbao-seal.json", str(seal_f))
        .replace("/etc/brainsos/openbao-system-api.token", str(sys_f))
        .replace("/etc/brainsos/openbao-oidc-sync.token", str(oidc_f))
        .replace("/opt/brainsos/data/control_plane/openbao_approle/egress-approle.env", str(approle_f))
    )
    gitea_patched = gitea_py.replace("/opt/brainsos/data/.git/credentials", str(cred_f))

    env = _scrubbed_env(fake_bin, {"SUPERUSER_USERNAME": "verifyops"})
    r1 = subprocess.run([sys.executable, "-c", openbao_patched], env=env, capture_output=True, text=True, check=False)
    assert r1.returncode == 0, f"OpenBao block failed: {r1.stderr}\n{r1.stdout}"
    assert "OPENBAO_VERIFIED" in r1.stdout

    r2 = subprocess.run([sys.executable, "-c", gitea_patched], env=env, capture_output=True, text=True, check=False)
    assert r2.returncode == 0, f"Gitea block failed: {r2.stderr}\n{r2.stdout}"
    assert "GITEA_VERIFIED" in r2.stdout

    recorded = [json.loads(ln) for ln in docker_calls.read_text(encoding="utf-8").splitlines()]
    assert all("python3" not in rec["argv"] for rec in recorded)
    assert all("sys-tok-secret" not in " ".join(rec["argv"]) for rec in recorded)
    assert all("tok+abc" not in " ".join(rec["argv"]) for rec in recorded)
    assert all("sec-456" not in " ".join(rec["argv"]) for rec in recorded)


# ==============================================================================
# Part B — Tier 3 (verify-ami-browser-e2e.sh + helpers/browser_e2e.py)
# ==============================================================================


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_browser_e2e_help_dry_run_and_missing_args(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    env = _scrubbed_env(fake_bin)

    h1 = subprocess.run(["bash", str(BROWSER_E2E_SH), "--help"], env=env, capture_output=True, text=True, check=False)
    assert h1.returncode == 0
    assert "--reboot" in h1.stdout

    h2 = subprocess.run([sys.executable, str(BROWSER_E2E_PY), "--help"], env=env, capture_output=True, text=True, check=False)
    assert h2.returncode == 0

    missing = subprocess.run(["bash", str(BROWSER_E2E_SH)], env=env, capture_output=True, text=True, check=False)
    assert missing.returncode != 0

    reboot_no_id = subprocess.run(
        ["bash", str(BROWSER_E2E_SH), "--url", "https://demo.brainsos.local", "--reboot"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert reboot_no_id.returncode != 0

    dry = subprocess.run(
        ["bash", str(BROWSER_E2E_SH), "--dry-run", "--url", "https://demo.brainsos.local", "--json"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert dry.returncode == 0, dry.stderr
    data = json.loads(dry.stdout)
    assert data["dry_run"] is True
    assert data["passed"] is True
    assert len(data["tabs"]) == 8


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_cookie_persistence_filtering():
    mod = _load_browser_helper()
    now = 1_700_000_000.0
    cookies = [
        {"name": "session_only", "value": "x", "session": True, "expires": -1},
        {"name": "neg_exp", "value": "y", "session": False, "expires": -1},
        {"name": "zero_exp", "value": "z", "session": False, "expires": 0},
        {"name": "expired_auth", "value": "old", "session": False, "expires": now - 60},
        {"name": "authentik_session", "value": "persist-7d", "session": False, "expires": now + 7 * 86400},
        {"name": "authentik_proxy_outpost", "value": "outpost-tok", "session": False, "expires": now + 3600},
    ]
    persistent, dropped = mod.filter_persistent_cookies(cookies, now_epoch=now)
    assert [c["name"] for c in persistent] == ["authentik_session", "authentik_proxy_outpost"]
    assert len(dropped) == 4
    assert mod.has_persistent_auth_cookie(persistent) is True
    assert mod.has_persistent_auth_cookie([{"name": "prefs", "value": "dark"}]) is False


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_openbao_dark_theme_evaluation():
    mod = _load_browser_helper()
    ok = mod.evaluate_openbao_dark_theme(
        {
            "css_status": 200,
            "link_present": True,
            "link_href": "/ui/assets/brainsos-openbao-dark.css",
            "body_background": "rgb(11, 14, 20)",
            "html_background": "#07090E",
            "body_filter": "none",
            "html_filter": "none",
            "iframe_filter": "none",
        }
    )
    assert ok["ok"] is True
    assert ok["luminance"] is not None and ok["luminance"] < 0.02

    # White background fails
    bad_white = mod.evaluate_openbao_dark_theme(
        {
            "css_status": 200,
            "link_present": True,
            "body_background": "rgb(255, 255, 255)",
            "body_filter": "none",
        }
    )
    assert bad_white["ok"] is False

    # Missing <link> or non-200 CSS fails
    bad_css = mod.evaluate_openbao_dark_theme(
        {
            "css_status": 404,
            "link_present": False,
            "body_background": "#07090E",
            "body_filter": "none",
        }
    )
    assert bad_css["ok"] is False

    # CSS filter invert(1) fails
    bad_invert = mod.evaluate_openbao_dark_theme(
        {
            "css_status": 200,
            "link_present": True,
            "body_background": "#07090E",
            "iframe_filter": "invert(1) hue-rotate(180deg)",
        }
    )
    assert bad_invert["ok"] is False


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_frame_and_network_status_evaluation():
    mod = _load_browser_helper()
    specs = mod.build_portal_tab_specs()
    assert [s["id"] for s in specs] == [
        "mail", "gateway", "telemetry", "secrets", "egress", "editor", "git", "lens"
    ]
    lens_spec = next(s for s in specs if s["id"] == "lens")
    assert lens_spec["url_override"] == "/ui/?page=lens"
    assert lens_spec["expected_path_prefixes"] == ["/ui/", "/proxy/ui/"]
    assert lens_spec["expected_query_substr"] == "page=lens"

    clean_frames = [
        {
            "tab_id": s["id"],
            "iframe_name": s["iframe_name"] or "top-level",
            "url": f"https://demo.test{s['url_override'] or s['expected_path_prefixes'][0]}",
            "unreachable_url": "",
            "retry_count": 0,
            "body_text": "Loaded OK",
            "expected_path_prefixes": s["expected_path_prefixes"],
            "expected_query_substr": s.get("expected_query_substr"),
            "reached_target": True,
        }
        for s in specs
    ]
    assert mod.inspect_frame_states(clean_frames)["ok"] is True

    # evaluate_tab_result path/query/auth enforcement (Major 1 & Major 2)
    assert mod.evaluate_tab_result(
        {"tab_id": "lens", "url": "https://demo.test/ui/?page=lens", "reached_target": True},
        responses=[{"url": "https://demo.test/ui/?page=lens", "status": 200}],
        failures=[],
        expected_path_prefixes=["/ui/", "/proxy/ui/"],
        expected_query_substr="page=lens",
    )["ok"] is True
    # Caddy @proxy_ui_defaults regression: /ui/?login=success drops page=lens
    assert mod.evaluate_tab_result(
        {"tab_id": "lens", "url": "https://demo.test/ui/?login=success", "reached_target": False},
        responses=[{"url": "https://demo.test/ui/?login=success", "status": 200}],
        failures=[],
        expected_path_prefixes=["/ui/", "/proxy/ui/"],
        expected_query_substr="page=lens",
    )["ok"] is False
    assert mod.evaluate_tab_result(
        {"tab_id": "lens", "url": "https://demo.test/ui/?login=success"},
        responses=[],
        failures=[],
        expected_path_prefixes=["/ui/", "/proxy/ui/"],
        expected_query_substr="page=lens",
    )["ok"] is False
    # Authentik login screen inside iframe (HTTP 200) must fail closed even without prefixes
    assert mod.evaluate_tab_result(
        {"tab_id": "git", "url": "https://demo.test/if/flow/default-authentication-flow/"},
        responses=[{"url": "https://demo.test/if/flow/default-authentication-flow/", "status": 200}],
        failures=[],
        expected_path_prefixes=["/git/"],
    )["ok"] is False
    assert mod.inspect_frame_states(
        [{"tab_id": "git", "url": "https://demo.test/if/flow/default-authentication-flow/"}]
    )["ok"] is False
    assert mod.evaluate_tab_result(
        {"tab_id": "gateway", "url": "https://demo.test/sso/key/generate"},
        responses=[],
        failures=[],
        expected_path_prefixes=["/ui/", "/proxy/ui/"],
    )["ok"] is False
    assert mod.evaluate_tab_result(
        {"tab_id": "mail", "url": "https://demo.test/SOGo/", "reached_target": False},
        responses=[],
        failures=[],
        expected_path_prefixes=["/SOGo", "/mail/"],
    )["ok"] is False

    # Benign 404s + 302 auth redirects pass
    clean_net = mod.inspect_network_events(
        responses=[
            {"url": "https://demo.test/mail/", "status": 302},
            {"url": "https://demo.test/SOGo/", "status": 200},
            {"url": "https://demo.test/favicon.ico", "status": 404},
            {"url": "https://demo.test/ui/sw.js", "status": 404},
        ],
        failures=[],
    )
    assert clean_net["ok"] is True

    # chrome-error://, blank frame, exhausted retries, ERR_CONNECTION_REFUSED, 403, 502 fail
    assert mod.inspect_frame_states([{"tab_id": "editor", "url": "chrome-error://chromewebdata/"}])["ok"] is False
    assert mod.inspect_frame_states([{"tab_id": "mail", "url": "about:blank"}])["ok"] is False
    assert mod.inspect_frame_states([{"tab_id": "git", "url": "https://demo.test/git/", "retry_count": 8}])["ok"] is False
    assert mod.inspect_network_events(
        responses=[],
        failures=[{"url": "https://demo.test/editor/", "errorText": "net::ERR_CONNECTION_REFUSED", "canceled": True}],
    )["ok"] is False
    assert mod.inspect_network_events(responses=[{"url": "https://demo.test/proxy/ui/", "status": 403}], failures=[])["ok"] is False
    assert mod.inspect_network_events(responses=[{"url": "https://demo.test/git/", "status": 502}], failures=[])["ok"] is False

    # Bounce loop detection
    assert mod.detect_login_bounce_loop(["https://demo.test/if/flow/default-authentication-flow/"])[0] is True
    assert mod.detect_login_bounce_loop(
        ["https://demo.test/application/o/authorize/", "https://demo.test/application/o/authorize/"]
    )[0] is True
    assert mod.detect_login_bounce_loop(["https://demo.test/", "https://demo.test/proxy/ui/"])[0] is False


class _MockCDPServer:
    """Pure-stdlib HTTP + RFC 6455 WebSocket mock CDP server for Tier 3 unit tests.

    Emulates headless Chromium's Chrome DevTools Protocol: serves ``/json`` HTTP
    target metadata and upgrades WebSocket connections using the standard RFC 6455
    ``_GUID`` handshake so ``browser_e2e.py`` runs deterministically without Chrome.
    """

    _GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def __init__(self, scenario: str) -> None:
        self.scenario = scenario
        self.navigated_urls: list[str] = []
        self.current_url: str = ""
        self.active_tab: str = "mail"
        self.secrets_dom_polls: int = 0
        self._httpd: http.server.ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self.port: int = 0

    def __enter__(self) -> _MockCDPServer:
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, _fmt: str, *_args: object) -> None:
                return

            def do_GET(self) -> None:
                if self.path == "/json/list":
                    body = json.dumps(
                        [
                            {
                                "type": "page",
                                "webSocketDebuggerUrl": f"ws://127.0.0.1:{parent.port}/devtools/page/1",
                            }
                        ]
                    ).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    self.wfile.flush()
                    return

                if self.path == "/devtools/page/1":
                    ws_key = self.headers.get("Sec-WebSocket-Key", "")
                    accept = base64.b64encode(
                        hashlib.sha1((ws_key + parent._GUID).encode("ascii")).digest()
                    ).decode("ascii")
                    resp = (
                        "HTTP/1.1 101 Switching Protocols\r\n"
                        "Upgrade: websocket\r\n"
                        "Connection: Upgrade\r\n"
                        f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                    ).encode("ascii")
                    self.wfile.write(resp)
                    self.wfile.flush()
                    self._serve_ws()
                    return

                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def _read_exact(self, n: int) -> bytes:
                buf = bytearray()
                while len(buf) < n:
                    chunk = self.rfile.read(n - len(buf))
                    if not chunk:
                        raise EOFError("Client closed WebSocket")
                    buf.extend(chunk)
                return bytes(buf)

            def _send_ws_text(self, text: str) -> None:
                payload = text.encode("utf-8")
                length = len(payload)
                hdr = bytearray([0x81])
                if length < 126:
                    hdr.append(length)
                elif length < 65536:
                    hdr.append(126)
                    hdr.extend(struct.pack("!H", length))
                else:
                    hdr.append(127)
                    hdr.extend(struct.pack("!Q", length))
                self.wfile.write(bytes(hdr) + payload)
                self.wfile.flush()

            def _serve_ws(self) -> None:
                while True:
                    try:
                        b1, b2 = self._read_exact(2)
                    except (EOFError, OSError):
                        break
                    opcode = b1 & 0x0F
                    masked = bool(b2 & 0x80)
                    length = b2 & 0x7F
                    if length == 126:
                        length = struct.unpack("!H", self._read_exact(2))[0]
                    elif length == 127:
                        length = struct.unpack("!Q", self._read_exact(8))[0]
                    mask = self._read_exact(4) if masked else b""
                    payload = self._read_exact(length)
                    if masked:
                        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
                    if opcode == 0x8:
                        break
                    if opcode != 0x1:
                        continue

                    req = json.loads(payload.decode("utf-8"))
                    req_id = req["id"]
                    method = req["method"]
                    params = req.get("params") or {}
                    events, result = parent._handle_cdp(method, params)
                    for ev in events:
                        self._send_ws_text(json.dumps(ev))
                    self._send_ws_text(json.dumps({"id": req_id, "result": result}))

        class ReusableThreadingHTTPServer(http.server.ThreadingHTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        self._httpd = ReusableThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = int(self._httpd.server_address[1])
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        if self._httpd is not None:
            self._httpd.shutdown()
            self._httpd.server_close()
        if self._thread is not None:
            self._thread.join(timeout=2.0)

    def _handle_cdp(self, method: str, params: dict) -> tuple[list[dict], dict]:
        base = f"http://127.0.0.1:{self.port}"
        if method in ("Page.enable", "Network.enable", "Runtime.enable", "Network.setCookies"):
            return [], {}

        if method == "Page.navigate":
            url = str(params.get("url", ""))
            self.navigated_urls.append(url)
            if self.scenario == "lens_redirect" and "/ui/?page=lens" in url:
                self.current_url = f"{base}/ui/?login=success"
            elif self.scenario == "restart_stuck_litellm" and "/proxy/ui/" in url:
                self.current_url = f"{base}/sso/key/generate"
            elif self.scenario == "restart_ok" and "/proxy/ui/" in url:
                self.current_url = f"{base}/ui/?login=success"
            elif self.scenario in ("restart_ok", "restart_stuck_litellm") and "/ui/vault/" in url:
                self.current_url = f"{base}/ui/vault/secrets"
            else:
                self.current_url = url
            events = [
                {
                    "method": "Network.responseReceived",
                    "params": {
                        "type": "Document",
                        "response": {"url": self.current_url, "status": 200, "mimeType": "text/html"},
                    },
                }
            ]
            return events, {"frameId": "main"}

        if method == "Runtime.evaluate":
            expr = str(params.get("expression", ""))
            val = self._eval_expr(expr, base)
            return [], {"result": {"value": val}}

        return [], {}

    def _eval_expr(self, expr: str, base: str):
        if "Boolean(document.querySelector('#spine-btn-mail'))" in expr:
            return True
        if "btn.click()" in expr:
            m = re.search(r"#spine-btn-([a-z]+)", expr)
            if m:
                self.active_tab = m.group(1)
            return True
        if "brainsos-openbao-dark.css" in expr and "fetch(" in expr:
            return 200
        if "brainsos-openbao-dark.css" in expr and "iframe.contentDocument" in expr:
            self.secrets_dom_polls += 1
            if self.secrets_dom_polls == 1:
                return {
                    "href": f"{base}/application/o/authorize/",
                    "path": "/application/o/authorize/",
                    "readyState": "loading",
                    "link_present": False,
                    "link_href": "",
                    "body_background": "",
                    "html_background": "",
                    "body_filter": "none",
                    "html_filter": "none",
                    "iframe_filter": "none",
                }
            return {
                "href": f"{base}/ui/vault/secrets",
                "path": "/ui/vault/secrets",
                "readyState": "complete",
                "link_present": True,
                "link_href": "/ui/assets/brainsos-openbao-dark.css",
                "body_background": "rgb(7, 9, 14)",
                "html_background": "#07090E",
                "body_filter": "none",
                "html_filter": "none",
                "iframe_filter": "none",
            }
        if "document.querySelector('iframe[name=" in expr:
            tab_urls = {
                "mail": f"{base}/SOGo/",
                "gateway": f"{base}/ui/?login=success",
                "telemetry": f"{base}/project/brainsos/sessions",
                "secrets": f"{base}/ui/vault/",
                "egress": f"{base}/efw/",
                "editor": f"{base}/editor/",
                "git": (
                    f"{base}/if/flow/default-authentication-flow/"
                    if self.scenario == "git_auth_stuck"
                    else f"{base}/git/"
                ),
            }
            return {
                "src": tab_urls[self.active_tab],
                "url": tab_urls[self.active_tab],
                "title": self.active_tab,
                "body_text": "Loaded OK",
                "retry_count": 0,
            }
        if "readyState: document.readyState" in expr and "window.location.href" in expr:
            return {
                "url": self.current_url,
                "title": "Lens",
                "body_text": "Lens UI",
                "readyState": "complete",
            }
        if expr == "window.location.href":
            return self.current_url
        return None


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_verify_portal_tabs_and_restart_mock_cdp(monkeypatch: pytest.MonkeyPatch):
    mod = _load_browser_helper()

    # Scenario A: Happy path (all 8 tabs, lens uses /ui/?page=lens, secrets polls past loading)
    with _MockCDPServer("happy") as srv:
        cdp = mod.CDPClient(f"ws://127.0.0.1:{srv.port}/devtools/page/1", timeout=5.0)
        try:
            res_a = mod.verify_portal_tabs(cdp, f"http://127.0.0.1:{srv.port}", timeout=2.0)
        finally:
            cdp.close()
        assert res_a["ok"] is True
        assert len(res_a["tabs"]) == 8
        assert res_a["openbao_dark_theme"]["ok"] is True
        assert srv.secrets_dom_polls >= 2
        assert any(u.endswith("/ui/?page=lens") for u in srv.navigated_urls)
        assert not any("/proxy/ui/?page=lens" in u for u in srv.navigated_urls)

    # Scenario B: lens Caddy redirect regression (/ui/?page=lens -> /ui/?login=success)
    with _MockCDPServer("lens_redirect") as srv:
        cdp = mod.CDPClient(f"ws://127.0.0.1:{srv.port}/devtools/page/1", timeout=5.0)
        try:
            res_b = mod.verify_portal_tabs(cdp, f"http://127.0.0.1:{srv.port}", timeout=0.3)
        finally:
            cdp.close()
        assert res_b["ok"] is False
        lens_tab = next(t for t in res_b["tabs"] if t["id"] == "lens")
        assert lens_tab["ok"] is False

    # Scenario C: git iframe stuck on /if/flow/ (HTTP 200)
    with _MockCDPServer("git_auth_stuck") as srv:
        cdp = mod.CDPClient(f"ws://127.0.0.1:{srv.port}/devtools/page/1", timeout=5.0)
        try:
            res_c = mod.verify_portal_tabs(cdp, f"http://127.0.0.1:{srv.port}", timeout=0.3)
        finally:
            cdp.close()
        assert res_c["ok"] is False
        git_tab = next(t for t in res_c["tabs"] if t["id"] == "git")
        assert git_tab["ok"] is False

    # Scenarios D & E: run_browser_restart_check with monkeypatched ChromiumSession
    cookies = [{"name": "authentik_session", "value": "tok", "session": False, "expires": 9_999_999_999}]

    def _patch_session(srv_ref: _MockCDPServer) -> None:
        class _FakeSession:
            def __init__(self, _bin: str, timeout: float = 20.0) -> None:
                self.cdp = None
                self.timeout = timeout

            def __enter__(self):
                conn = http.client.HTTPConnection("127.0.0.1", srv_ref.port, timeout=3.0)
                conn.request("GET", "/json/list")
                targets = json.loads(conn.getresponse().read().decode("utf-8"))
                conn.close()
                self.cdp = mod.CDPClient(targets[0]["webSocketDebuggerUrl"], timeout=self.timeout)
                return self

            def __exit__(self, *_exc) -> None:
                if self.cdp is not None:
                    self.cdp.close()

        monkeypatch.setattr(mod, "ChromiumSession", _FakeSession)

    with _MockCDPServer("restart_ok") as srv:
        _patch_session(srv)
        res_d = mod.run_browser_restart_check(
            "/fake/chrome", f"http://127.0.0.1:{srv.port}", cookies, timeout=1.0
        )
        assert res_d["ok"] is True
        assert all(t["reached_target"] is True for t in res_d["targets"])

    with _MockCDPServer("restart_stuck_litellm") as srv:
        _patch_session(srv)
        res_e = mod.run_browser_restart_check(
            "/fake/chrome", f"http://127.0.0.1:{srv.port}", cookies, timeout=0.3
        )
        assert res_e["ok"] is False
        litellm_t = next(t for t in res_e["targets"] if t["target"] == "litellm")
        assert litellm_t["reached_target"] is False
        assert litellm_t["ok"] is False


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_sign_in_authentik_combined_submit_once(monkeypatch: pytest.MonkeyPatch):
    mod = _load_browser_helper()
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)

    class _FakeSignInCDP:
        def __init__(self) -> None:
            self.poll_idx = 0
            self.fill_expressions: list[str] = []
            self.actions: list[str] = []

        def call(self, _method: str, _params: dict | None = None) -> dict:
            return {}

        def evaluate(self, expression: str, **_kwargs):
            if "hasPortal: Boolean(document.querySelector('#spine-btn-mail'))" in expression:
                self.poll_idx += 1
                return {
                    "href": "https://demo.test/" if self.poll_idx >= 3 else "https://demo.test/if/flow/login/",
                    "path": "/" if self.poll_idx >= 3 else "/if/flow/login/",
                    "hasPortal": self.poll_idx >= 3,
                    "text": "Sign in",
                }
            if "/api/v3/core/users/me/" in expression:
                return {"ok": True, "endpoint": "/api/v3/core/users/me/", "status": 200}
            if "userInputs.length > 0 && passInputs.length > 0" in expression:
                self.fill_expressions.append(expression)
                if "!false" in expression:
                    self.actions.append("submitted_combined")
                    return {"action": "submitted_combined", "userCount": 1, "passCount": 1}
                self.actions.append("waiting")
                return {"action": "waiting", "userCount": 1, "passCount": 1}
            return {}

    fake_cdp = _FakeSignInCDP()
    res = mod.sign_in_authentik(fake_cdp, "https://demo.test", "verifyops", "TestPass!99", timeout=5.0)
    assert res["signed_in"] is True
    assert fake_cdp.actions == ["submitted_combined", "waiting"]
    assert len(fake_cdp.fill_expressions) == 2
    assert "!true" in fake_cdp.fill_expressions[1]


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_skip_signin_navigates_and_explicit_chromium_bin_fails_fast(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    mod = _load_browser_helper()
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    dummy_chrome = fake_bin / "google-chrome"
    dummy_chrome.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    dummy_chrome.chmod(0o755)
    env = _scrubbed_env(fake_bin)

    monkeypatch.setenv("PATH", str(fake_bin))
    assert mod.find_chromium_binary("/nonexistent/chrome") is None
    assert mod.find_chromium_binary(None) == str(dummy_chrome)

    chk = subprocess.run(
        [sys.executable, str(BROWSER_E2E_PY), "--chromium-bin", "/nonexistent/chrome", "--check-browser"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert chk.returncode != 0

    t0 = time.monotonic()
    dry_py = subprocess.run(
        [
            sys.executable, str(BROWSER_E2E_PY),
            "--chromium-bin", "/nonexistent/chrome",
            "--dry-run", "--url", "https://demo.test", "--json",
        ],
        env=env, capture_output=True, text=True, check=False,
    )
    assert dry_py.returncode != 0
    assert (time.monotonic() - t0) < 2.0
    assert json.loads(dry_py.stdout)["passed"] is False

    t1 = time.monotonic()
    live_py = subprocess.run(
        [
            sys.executable, str(BROWSER_E2E_PY),
            "--chromium-bin", "/nonexistent/chrome",
            "--url", "https://demo.test", "--password", "testpass", "--json",
        ],
        env=env, capture_output=True, text=True, check=False,
    )
    assert live_py.returncode != 0
    assert (time.monotonic() - t1) < 2.0
    assert json.loads(live_py.stdout)["passed"] is False

    t2 = time.monotonic()
    sh_proc = subprocess.run(
        [
            "bash", str(BROWSER_E2E_SH),
            "--chromium-bin", "/nonexistent/chrome",
            "--url", "https://demo.test", "--password", "testpass",
        ],
        env=env, capture_output=True, text=True, check=False,
    )
    assert sh_proc.returncode != 0
    assert (time.monotonic() - t2) < 2.0

    # --skip-signin navigates to args.url before verify_portal_tabs
    nav_calls: list[str] = []

    class _SkipCDP:
        def call(self, method: str, params: dict | None = None) -> dict:
            if method == "Page.navigate" and params:
                nav_calls.append(str(params.get("url", "")))
            if method == "Network.getAllCookies":
                return {"cookies": []}
            return {}

        def evaluate(self, expression: str, **_kwargs):
            if "hasPortal: Boolean(document.querySelector('#spine-btn-mail'))" in expression:
                return {"href": "https://demo.test/", "path": "/", "readyState": "complete", "hasPortal": True}
            return None

    class _SkipSession:
        def __init__(self, _bin: str, timeout: float = 20.0) -> None:
            self.cdp = _SkipCDP()

        def __enter__(self):
            return self

        def __exit__(self, *_exc) -> None:
            return None

    tabs_seen: list[str] = []

    def _fake_verify_tabs(_cdp, base_url: str, **_kwargs) -> dict:
        tabs_seen.extend(nav_calls)
        assert nav_calls == [base_url]
        return {"ok": True, "tabs": [], "network_summary": {"ok": True}, "frame_summary": {"ok": True}}

    monkeypatch.setattr(mod, "ChromiumSession", _SkipSession)
    monkeypatch.setattr(mod, "verify_portal_tabs", _fake_verify_tabs)
    ns = mod.build_parser().parse_args(
        ["--url", "https://demo.test", "--skip-signin", "--skip-restart-test", "--chromium-bin", str(dummy_chrome)]
    )
    out = mod.run_e2e(ns)
    assert out["passed"] is True
    assert out["signin"]["skipped"] is True
    assert tabs_seen == ["https://demo.test"]


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_browser_e2e_fake_aws_reboot_flow(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_sleep_shim(fake_bin)
    aws_log = tmp_path / "aws_reboot.jsonl"
    ssm_calls = tmp_path / "ssm_count.txt"
    ssm_calls.write_text("0", encoding="utf-8")

    aws_shim = f"""#!{sys.executable}
import json, sys
from pathlib import Path

log_file = Path({str(aws_log)!r})
with log_file.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
svc, op = args[0], args[1]
if svc == "ec2" and op == "describe-instances":
    print("ec2-203-0-113-22.compute-1.amazonaws.com")
elif svc == "ec2" and op in ("reboot-instances", "wait"):
    sys.exit(0)
elif svc == "ssm" and op == "describe-instance-information":
    print("Online")
elif svc == "ssm" and op == "send-command":
    cnt_p = Path({str(ssm_calls)!r})
    cnt_p.write_text(str(int(cnt_p.read_text()) + 1), encoding="utf-8")
    print("cmd-reboot-" + cnt_p.read_text())
elif svc == "ssm" and op == "get-command-invocation":
    joined = " ".join(args)
    if "--query Status" in joined:
        print("Success")
    else:
        cnt = int(Path({str(ssm_calls)!r}).read_text())
        if cnt == 1:
            print("2026-12-03 10:00:00")
        else:
            print("2026-12-03 10:02:00\\nPOST_REBOOT_SSM_OK")
"""
    (fake_bin / "aws").write_text(aws_shim, encoding="utf-8")
    (fake_bin / "aws").chmod(0o755)

    (fake_bin / "curl").write_text("#!/usr/bin/env bash\necho 302\n", encoding="utf-8")
    (fake_bin / "curl").chmod(0o755)

    browser_stub = tmp_path / "browser_stub.py"
    browser_stub.write_text(
        f"#!{sys.executable}\n"
        "import json\n"
        "print(json.dumps({'tier': 'tier3-browser-e2e', 'passed': True, 'tabs': {'ok': True}}))\n",
        encoding="utf-8",
    )
    browser_stub.chmod(0o755)

    env = _scrubbed_env(fake_bin, {"BRAINSOS_TEST_BROWSER_RUNNER": str(browser_stub)})
    proc = subprocess.run(
        [
            "bash", str(BROWSER_E2E_SH),
            "--instance-id", "i-0123456789abcdef0",
            "--password", "TestPass!99",
            "--reboot",
            "--json",
        ],
        env=env, capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={proc.stdout}"
    data = json.loads(proc.stdout)
    assert data["passed"] is True
    assert data["reboot"]["rebooted"] is True
    assert data["post_reboot_pass"]["passed"] is True

    calls = [json.loads(ln) for ln in aws_log.read_text(encoding="utf-8").splitlines()]
    assert any(c[:2] == ["ec2", "reboot-instances"] for c in calls)
    assert any(c[:3] == ["ec2", "wait", "instance-status-ok"] for c in calls)


# ==============================================================================
# Part C — Tier 4 (verify-ami-soak.sh)
# ==============================================================================


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_help_dry_run_and_arg_validation(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    aws_log = tmp_path / "aws_soak.log"
    (fake_bin / "aws").write_text(f"#!/usr/bin/env bash\necho \"$*\" >> {aws_log}\nexit 99\n", encoding="utf-8")
    (fake_bin / "aws").chmod(0o755)
    env = _scrubbed_env(fake_bin)

    h = subprocess.run(["bash", str(SOAK_SH), "--help"], env=env, capture_output=True, text=True, check=False)
    assert h.returncode == 0
    assert "--snapshot-only" in h.stdout

    for bad in (
        [],
        ["--instance-id", "i-0123456789abcdef0", "--local"],
        ["--instance-id", "invalid-id"],
        ["--local", "--duration-hours", "0"],
        ["--local", "--max-rss-pct", "100"],
        ["--local", "--interval-seconds", "0"],
    ):
        r = subprocess.run(["bash", str(SOAK_SH), *bad], env=env, capture_output=True, text=True, check=False)
        assert r.returncode != 0, f"Expected failure for {bad}"

    dry = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--instance-id", "i-0123456789abcdef0",
            "--duration-hours", "12",
            "--snapshot-only",
            "--dry-run",
            "--json",
        ],
        env=env, capture_output=True, text=True, check=False,
    )
    assert dry.returncode == 0, dry.stderr
    assert not aws_log.exists()
    data = json.loads(dry.stdout)
    assert data["dry_run"] is True
    assert data["passed"] is True
    assert data["mode"] == "ssm"


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_fake_ssm_healthy_snapshot_passes(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_sleep_shim(fake_bin)
    probe_json = json.dumps(_make_healthy_soak_probe())

    aws_shim = f"""#!{sys.executable}
import sys
args = sys.argv[1:]
svc, op = args[0], args[1]
if svc == "ssm" and op == "describe-instance-information":
    print("Online")
elif svc == "ssm" and op == "send-command":
    print("cmd-soak-001")
elif svc == "ssm" and op == "get-command-invocation":
    if "--query Status" in " ".join(args):
        print("Success")
    else:
        print("__BRAINSOS_SOAK_PROBE_BEGIN__")
        print({probe_json!r})
        print("__BRAINSOS_SOAK_PROBE_END__")
"""
    (fake_bin / "aws").write_text(aws_shim, encoding="utf-8")
    (fake_bin / "aws").chmod(0o755)

    proc = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--instance-id", "i-0123456789abcdef0",
            "--duration-hours", "12",
            "--snapshot-only",
            "--json",
        ],
        env=_scrubbed_env(fake_bin), capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={proc.stdout}"
    data = json.loads(proc.stdout)
    assert data["passed"] is True
    assert data["failed_checks"] == []
    assert data["checks"]["clickhouse_rss_ceiling"]["rss_pct"] < 50.0


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    ("overrides", "expected_failed_check"),
    [
        ({"ch_rss_bytes": 1_000_000_000}, "clickhouse_rss_ceiling"),
        ({"oom_log_hits": 2}, "log_oom_errors"),
        ({"query_log_oom": 1}, "clickhouse_query_log_oom"),
        ({"disabled_tables": ["trace_log"]}, "clickhouse_disabled_tables_absent"),
        ({"ch_restart": 1}, "container_stability"),
        ({"langfuse_status": "DEGRADED"}, "langfuse_health"),
        ({"host_uptime": 3600.0}, "soak_uptime_window"),
        ({"low_memory_xml": False}, "clickhouse_low_memory_config"),
        ({"mem_total_bytes": 0}, "host_ram_swap"),
        ({"langfuse_web_used_bytes": 0, "langfuse_web_pct": 0.0}, "langfuse_memory_ceiling"),
        ({"langfuse_worker_used_bytes": 0, "langfuse_worker_pct": 0.0}, "langfuse_memory_ceiling"),
        ({"langfuse_web_used_bytes": 0, "langfuse_web_pct": 25.0}, "langfuse_memory_ceiling"),
    ],
)
def test_tier4_soak_fails_on_every_regression(tmp_path: Path, overrides: dict, expected_failed_check: str):
    snap = tmp_path / "probe.json"
    snap.write_text(json.dumps(_make_healthy_soak_probe(**overrides)), encoding="utf-8")

    proc = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--snapshot-file", str(snap),
            "--duration-hours", "12",
            "--snapshot-only",
            "--json",
        ],
        env=_scrubbed_env(tmp_path), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert expected_failed_check in data["failed_checks"]


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_snapshot_fails_closed_when_running_false_and_status_running(tmp_path: Path):
    snap = tmp_path / "probe.json"
    snap.write_text(
        json.dumps(
            _make_healthy_soak_probe(
                langfuse_web_running=False,
                langfuse_web_status="running",
            )
        ),
        encoding="utf-8",
    )

    proc = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--snapshot-file", str(snap),
            "--duration-hours", "12",
            "--snapshot-only",
            "--json",
        ],
        env=_scrubbed_env(tmp_path), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert "container_stability" in data["failed_checks"]
    assert "langfuse_memory_ceiling" in data["failed_checks"]
    assert data["checks"]["container_stability"]["passed"] is False
    assert data["checks"]["langfuse_memory_ceiling"]["passed"] is False


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    ("target_container", "container_patch", "omit_running", "expected_failed"),
    [
        (
            "brainsos-telemetry-langfuse-worker",
            {"running": True, "status": "restarting"},
            False,
            ["container_stability", "langfuse_memory_ceiling"],
        ),
        (
            "brainsos-telemetry-clickhouse",
            {"running": False, "status": "running"},
            False,
            ["container_stability"],
        ),
        (
            "brainsos-telemetry-langfuse-web",
            {"status": "running"},
            True,
            ["container_stability", "langfuse_memory_ceiling"],
        ),
    ],
)
def test_tier4_soak_snapshot_fails_closed_on_running_status_edge_cases(
    tmp_path: Path,
    target_container: str,
    container_patch: dict,
    omit_running: bool,
    expected_failed: list[str],
):
    probe = _make_healthy_soak_probe()
    probe["containers"][target_container].update(container_patch)
    if omit_running:
        probe["containers"][target_container].pop("running", None)

    snap = tmp_path / "probe.json"
    snap.write_text(json.dumps(probe), encoding="utf-8")

    proc = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--snapshot-file", str(snap),
            "--duration-hours", "12",
            "--snapshot-only",
            "--json",
        ],
        env=_scrubbed_env(tmp_path), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    for check_name in expected_failed:
        assert check_name in data["failed_checks"]
        assert data["checks"][check_name]["passed"] is False


def _install_soak_local_docker_shim(
    fake_bin: Path,
    *,
    query_log_stdout: str = "0\t120\n",
    clickhouse_restart_count: object = 0,
    langfuse_web_stats: str | None = None,
    langfuse_web_stopped: bool = False,
) -> None:
    """Install a fake ``docker`` executable under ``fake_bin`` for local soak tests."""
    _install_sleep_shim(fake_bin)
    required = list(_REQUIRED_CONTAINERS)
    docker_shim = f"""#!{sys.executable}
import json, sys

args = sys.argv[1:]
sub = args[0] if args else ""
req = {required!r}
qlog_out = {query_log_stdout!r}
ch_rc = {clickhouse_restart_count!r}
lf_web_stats = {langfuse_web_stats!r}
lf_web_stopped = {langfuse_web_stopped!r}

if sub == "info":
    sys.exit(0)
elif sub == "ps":
    for c in req:
        print(c)
elif sub == "stats":
    for c in req:
        if c == "brainsos-telemetry-langfuse-web" and lf_web_stats is not None:
            print(f"{{c}}\\t{{lf_web_stats}}")
        elif c == "brainsos-telemetry-clickhouse":
            print(f"{{c}}\\t320MiB / 1792MiB\\t17.86%")
        else:
            print(f"{{c}}\\t180MiB / 1536MiB\\t11.72%")
elif sub == "inspect":
    out = []
    for c in req:
        is_stopped = lf_web_stopped and (c == "brainsos-telemetry-langfuse-web")
        out.append({{
            "Name": "/" + c,
            "RestartCount": ch_rc if c == "brainsos-telemetry-clickhouse" else 0,
            "HostConfig": {{"Memory": 1879048192 if "clickhouse" in c else 1610612736}},
            "State": {{
                "Status": "exited" if is_stopped else "running",
                "Running": not is_stopped,
                "OOMKilled": False,
                "StartedAt": "2020-01-01T00:00:00Z",
                "Health": {{"Status": "none" if is_stopped else "healthy"}},
            }},
        }})
    print(json.dumps(out))
elif sub == "logs":
    print("normal log line")
elif sub == "exec":
    if lf_web_stopped and "brainsos-telemetry-langfuse-web" in args:
        sys.stderr.write("Error response from daemon: container brainsos-telemetry-langfuse-web is not running\\n")
        sys.exit(1)
    joined = " ".join(args)
    if "test -f" in joined:
        sys.exit(0)
    elif "VmRSS:" in joined:
        print("335544320")
    elif "system.tables" in joined:
        sys.exit(0)
    elif "system.query_log" in joined:
        sys.stdout.write(qlog_out)
    elif "/api/public/health" in joined:
        print('{{"status":"OK"}}')
"""
    shim_path = fake_bin / "docker"
    shim_path.write_text(docker_shim, encoding="utf-8")
    shim_path.chmod(0o755)


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_local_mode_and_continuous_sampling(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_soak_local_docker_shim(fake_bin)

    env = _scrubbed_env(fake_bin)
    snap_proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.001", "--snapshot-only", "--json"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert snap_proc.returncode == 0, f"stderr={snap_proc.stderr}\nstdout={snap_proc.stdout}"
    snap_data = json.loads(snap_proc.stdout)
    assert snap_data["passed"] is True
    assert snap_data["mode"] == "local"

    cont_proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.0001", "--interval-seconds", "1", "--json"],
        env=env, capture_output=True, text=True, check=False,
    )
    assert cont_proc.returncode == 0, f"stderr={cont_proc.stderr}\nstdout={cont_proc.stdout}"
    cont_data = json.loads(cont_proc.stdout)
    assert cont_data["passed"] is True
    assert cont_data["samples_collected"] >= 1


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_local_fails_on_zero_langfuse_stats(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_soak_local_docker_shim(fake_bin, langfuse_web_stats="0B / 1536MiB\t0.00%")

    proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.001", "--snapshot-only", "--json"],
        env=_scrubbed_env(fake_bin), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert "langfuse_memory_ceiling" in data["failed_checks"]


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    "stopped_stats_suffix",
    [
        "-- / --\t--",
        "-- / --\t--%",
        "N/A / N/A\tN/A",
    ],
)
def test_tier4_soak_local_stopped_container_dashes_exits_cleanly_json(
    tmp_path: Path,
    stopped_stats_suffix: str,
):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_soak_local_docker_shim(
        fake_bin,
        langfuse_web_stats=stopped_stats_suffix,
        langfuse_web_stopped=True,
    )

    proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.001", "--snapshot-only", "--json"],
        env=_scrubbed_env(fake_bin), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    assert "ValueError" not in proc.stderr
    assert "Traceback" not in proc.stderr
    assert proc.stdout.strip() != ""
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert data["mode"] == "local"
    assert "container_stability" in data["failed_checks"]
    assert "langfuse_memory_ceiling" in data["failed_checks"]


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    "query_log_stdout",
    [
        pytest.param("", id="empty"),
        pytest.param("   \n", id="whitespace_only"),
        pytest.param("malformed_no_tab\n", id="no_tab"),
        pytest.param("\t\n", id="tab_only"),
        pytest.param("0\t120\textra\n", id="extra_col"),
        pytest.param("err\tmalformed\n", id="non_numeric"),
        pytest.param("-1\t120\n", id="negative_oom"),
        pytest.param("0\t-1\n", id="negative_total"),
    ],
)
def test_tier4_soak_local_malformed_query_log_fails_closed(
    tmp_path: Path,
    query_log_stdout: str,
):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_soak_local_docker_shim(fake_bin, query_log_stdout=query_log_stdout)

    proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.001", "--snapshot-only", "--json"],
        env=_scrubbed_env(fake_bin), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    assert proc.stdout.strip() != ""
    for marker in ("Traceback", "ValueError", "IndexError"):
        assert marker not in proc.stderr
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert data["mode"] == "local"
    assert "clickhouse_query_log_oom" in data["failed_checks"]
    assert data["checks"]["clickhouse_query_log_oom"]["passed"] is False


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_local_zero_query_log_and_none_restart_count_pass(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_soak_local_docker_shim(fake_bin, query_log_stdout="0\t0\n", clickhouse_restart_count=None)

    proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.001", "--snapshot-only", "--json"],
        env=_scrubbed_env(fake_bin), capture_output=True, text=True, check=False,
    )
    assert proc.returncode == 0, proc.stderr
    data = json.loads(proc.stdout)
    assert data["passed"] is True
    assert data["checks"]["clickhouse_query_log_oom"]["passed"] is True
    assert data["checks"]["clickhouse_query_log_oom"]["total_query_log_rows"] == 0
    assert data["checks"]["container_stability"]["passed"] is True


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    "bad_fields",
    [
        pytest.param({"query_log_total_rows": -1}, id="negative_total_rows"),
        pytest.param({"query_log_total_rows": "bad"}, id="non_numeric_total_rows"),
        pytest.param({"query_log_oom_count": -1}, id="negative_oom_count"),
        pytest.param({"query_log_oom_count": False}, id="bool_oom_count"),
        pytest.param({"query_log_ok": "false"}, id="string_query_log_ok"),
    ],
)
def test_tier4_soak_snapshot_malformed_query_log_fails_closed(
    tmp_path: Path,
    bad_fields: dict[str, object],
):
    probe = _make_healthy_soak_probe()
    probe["clickhouse"].update(bad_fields)
    snap = tmp_path / "probe.json"
    snap.write_text(json.dumps(probe), encoding="utf-8")

    proc = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--snapshot-file", str(snap),
            "--duration-hours", "12",
            "--snapshot-only",
            "--json",
        ],
        env=_scrubbed_env(tmp_path), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    assert proc.stdout.strip() != ""
    for marker in ("Traceback", "ValueError", "TypeError"):
        assert marker not in proc.stderr
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert data["mode"] == "snapshot_file"
    assert "clickhouse_query_log_oom" in data["failed_checks"]
    assert data["checks"]["clickhouse_query_log_oom"]["passed"] is False


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    "bad_restart_count",
    [
        pytest.param("invalid", id="non_numeric_str"),
        pytest.param(True, id="bool_true"),
        pytest.param(False, id="bool_false"),
        pytest.param(-1, id="negative_int"),
        pytest.param(0.5, id="float_value"),
        pytest.param("", id="empty_str"),
    ],
)
def test_tier4_soak_local_invalid_restart_count_fails_closed(
    tmp_path: Path,
    bad_restart_count: object,
):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    _install_soak_local_docker_shim(fake_bin, clickhouse_restart_count=bad_restart_count)

    proc = subprocess.run(
        ["bash", str(SOAK_SH), "--local", "--duration-hours", "0.001", "--snapshot-only", "--json"],
        env=_scrubbed_env(fake_bin), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    assert proc.stdout.strip() != ""
    for marker in ("Traceback", "ValueError", "TypeError"):
        assert marker not in proc.stderr
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert data["mode"] == "local"
    assert "container_stability" in data["failed_checks"]
    assert data["checks"]["container_stability"]["passed"] is False


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    "bad_restart_count",
    [
        pytest.param("notanint", id="non_numeric_str"),
        pytest.param(True, id="bool_true"),
        pytest.param(False, id="bool_false"),
        pytest.param(-1, id="negative_int"),
        pytest.param(0.5, id="float_value"),
        pytest.param("", id="empty_str"),
    ],
)
def test_tier4_soak_snapshot_invalid_restart_count_fails_closed(
    tmp_path: Path,
    bad_restart_count: object,
):
    probe = _make_healthy_soak_probe()
    probe["containers"]["brainsos-telemetry-clickhouse"]["restart_count"] = bad_restart_count
    snap = tmp_path / "probe.json"
    snap.write_text(json.dumps(probe), encoding="utf-8")

    proc = subprocess.run(
        [
            "bash", str(SOAK_SH),
            "--snapshot-file", str(snap),
            "--duration-hours", "12",
            "--snapshot-only",
            "--json",
        ],
        env=_scrubbed_env(tmp_path), capture_output=True, text=True, check=False,
    )
    assert proc.returncode != 0
    assert proc.stdout.strip() != ""
    for marker in ("Traceback", "ValueError", "TypeError"):
        assert marker not in proc.stderr
    data = json.loads(proc.stdout)
    assert data["passed"] is False
    assert data["mode"] == "snapshot_file"
    assert "container_stability" in data["failed_checks"]
    assert data["checks"]["container_stability"]["passed"] is False


# ==============================================================================
# Part D — CI Parity Gate
# ==============================================================================


@pytest.mark.e2e
def test_ami_verification_scripts_pass_bash_n_and_heredoc_gate():
    # Unquoted bash heredocs (`<<EOF` rather than `<<'EOF'`) expand `$var` before Python sees
    # the source, silently corrupting regex/f-strings; CI parity bans `$` inside unquoted heredocs.
    header_re = re.compile(
        r"""(?:"?\$\{?PYTHON_BIN\}?"?|python3|python|node)\s+(?:-[A-Za-z0-9]*\s+)?<<-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1"""
    )
    for sh_path in (COLDBOOT_SH, BROWSER_E2E_SH, SOAK_SH):
        assert sh_path.is_file()
        assert not sh_path.is_symlink()
        assert stat.S_IMODE(sh_path.stat().st_mode) & 0o111, f"{sh_path.name} is not executable"

        syntax = subprocess.run(["bash", "-n", str(sh_path)], capture_output=True, text=True, check=False)
        assert syntax.returncode == 0, f"bash -n failed for {sh_path.name}: {syntax.stderr}"

        text = sh_path.read_text(encoding="utf-8")
        for forbidden in ("project_" + "mJ", "project-" + "mJ"):
            assert forbidden not in text, f"Prohibited private fleet reference found in {sh_path.name}"

        lines = text.splitlines()
        i = 0
        while i < len(lines):
            m = header_re.search(lines[i])
            if m:
                quote, tag = m.group(1), m.group(2)
                body = []
                i += 1
                while i < len(lines) and lines[i].strip() != tag:
                    body.append(lines[i])
                    i += 1
                assert not (not quote and "$" in "\n".join(body)), (
                    f"Unquoted Python heredoc with $ in {sh_path.name}:{i}"
                )
            i += 1


# ==============================================================================
# Part E — M5 Iteration 2 Early JSON Envelopes, Timeout & Retry-Count Regressions
# ==============================================================================


@pytest.mark.e2e
@pytest.mark.tier3
@pytest.mark.parametrize(
    ("extra_args", "expected_err_substr"),
    [
        (["--timeout", "0", "--url", "https://verify.example.test", "--json"], "timeout"),
        (["--timeout", "abc", "--url", "https://verify.example.test", "--json"], "timeout"),
        (["--dry-run", "--timeout", "inf", "--url", "https://verify.example.test", "--json"], "timeout"),
        (["--json", "--url"], "--url"),
        (["--dry-run", "--chromium-bin", "/nonexistent/chrome", "--url", "https://verify.example.test", "--json"], "chromium"),
    ],
)
def test_tier3_browser_e2e_sh_early_json_error_envelopes(
    tmp_path: Path,
    extra_args: list[str],
    expected_err_substr: str,
):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    proc = subprocess.run(
        ["bash", str(BROWSER_E2E_SH), *extra_args],
        env=_scrubbed_env(fake_bin),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode != 0
    data = json.loads(proc.stdout)
    assert data["tier"] == "tier3-browser-e2e"
    assert data["passed"] is False
    assert expected_err_substr.lower() in data["error"].lower()


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_browser_e2e_sh_help_with_json_exits_zero_without_json(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    proc = subprocess.run(
        ["bash", str(BROWSER_E2E_SH), "--help", "--json"],
        env=_scrubbed_env(fake_bin),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0
    assert "Usage:" in proc.stdout
    assert '"passed"' not in proc.stdout


@pytest.mark.e2e
@pytest.mark.tier4
@pytest.mark.parametrize(
    ("extra_args", "expected_err_substr"),
    [
        (["--duration-hours", "0", "--local", "--json"], "duration-hours"),
        (["--duration-hours", "inf", "--local", "--json"], "duration-hours"),
    ],
)
def test_tier4_soak_sh_early_json_error_envelopes(
    tmp_path: Path,
    extra_args: list[str],
    expected_err_substr: str,
):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    proc = subprocess.run(
        ["bash", str(SOAK_SH), *extra_args],
        env=_scrubbed_env(fake_bin),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode != 0
    data = json.loads(proc.stdout)
    assert data["schema_version"] == 1
    assert data["mode"] == "local"
    assert data["target"] == "localhost"
    assert data["passed"] is False
    assert expected_err_substr in data["error"]


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_sh_help_with_json_exits_zero_without_json(tmp_path: Path):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    proc = subprocess.run(
        ["bash", str(SOAK_SH), "--help", "--json"],
        env=_scrubbed_env(fake_bin),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0
    assert "Usage:" in proc.stdout
    assert '"passed"' not in proc.stdout


@pytest.mark.e2e
@pytest.mark.tier4
def test_tier4_soak_sh_partial_tree_copy_with_ami_common_local_dry_run(tmp_path: Path):
    verify_dir = tmp_path / "scripts" / "verify"
    helpers_dir = verify_dir / "helpers"
    helpers_dir.mkdir(parents=True)
    copied_soak = verify_dir / "verify-ami-soak.sh"
    copied_common = helpers_dir / "ami_common.sh"
    shutil.copy2(SOAK_SH, copied_soak)
    shutil.copy2(SCRIPTS_VERIFY / "helpers" / "ami_common.sh", copied_common)

    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    proc = subprocess.run(
        ["bash", str(copied_soak), "--local", "--dry-run", "--json"],
        env=_scrubbed_env(fake_bin),
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={proc.stdout}"
    data = json.loads(proc.stdout)
    assert data["passed"] is True
    assert data["dry_run"] is True
    assert data["mode"] == "local"


@pytest.mark.e2e
@pytest.mark.tier3
@pytest.mark.parametrize("bad_timeout", ["abc", "inf", "-inf", "nan", "0", "-5"])
def test_tier3_browser_e2e_py_invalid_timeout_emits_json_error(tmp_path: Path, bad_timeout: str):
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    for args_form in (["--timeout", bad_timeout], [f"--timeout={bad_timeout}"]):
        proc = subprocess.run(
            [
                sys.executable,
                str(BROWSER_E2E_PY),
                *args_form,
                "--url",
                "https://verify.example.test",
                "--json",
            ],
            env=_scrubbed_env(fake_bin),
            capture_output=True,
            text=True,
            check=False,
        )
        assert proc.returncode != 0
        data = json.loads(proc.stdout)
        assert data["tier"] == "tier3-browser-e2e"
        assert data["passed"] is False
        assert "timeout" in data["error"].lower()


@pytest.mark.e2e
@pytest.mark.tier3
def test_tier3_run_e2e_numeric_namespace_and_inf_rejection(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
):
    mod = _load_browser_helper()
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    dummy_chrome = fake_bin / "google-chrome"
    dummy_chrome.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
    dummy_chrome.chmod(0o755)

    seen_timeouts: list[float] = []

    class _FakeCDP:
        def call(self, method: str, _params: dict | None = None) -> dict:
            if method == "Network.getAllCookies":
                return {"cookies": []}
            return {}

        def evaluate(self, expression: str, **_kwargs):
            if "hasPortal: Boolean(document.querySelector('#spine-btn-mail'))" in expression:
                return {"href": "https://demo.test/", "path": "/", "readyState": "complete", "hasPortal": True}
            return None

    class _FakeSession:
        def __init__(self, _bin: str, timeout: float = 20.0) -> None:
            seen_timeouts.append(timeout)
            self.cdp = _FakeCDP()

        def __enter__(self):
            return self

        def __exit__(self, *_exc) -> None:
            return None

    monkeypatch.setattr(mod, "ChromiumSession", _FakeSession)
    monkeypatch.setattr(
        mod,
        "verify_portal_tabs",
        lambda _cdp, _url, **_kwargs: {
            "ok": True,
            "tabs": [],
            "network_summary": {"ok": True},
            "frame_summary": {"ok": True},
        },
    )

    ok_ns = argparse.Namespace(
        url="https://demo.test",
        username="admin",
        password="",
        password_file="",
        chromium_bin=str(dummy_chrome),
        screenshot_dir="",
        timeout=10.0,
        skip_restart_test=True,
        skip_signin=True,
        check_browser=False,
        dry_run=False,
        json=True,
    )
    out = mod.run_e2e(ok_ns)
    assert out["passed"] is True
    assert seen_timeouts == [10.0]

    inf_ns = argparse.Namespace(**{**vars(ok_ns), "timeout": float("inf")})
    with pytest.raises(ValueError, match="timeout"):
        mod.run_e2e(inf_ns)


@pytest.mark.e2e
@pytest.mark.tier3
@pytest.mark.parametrize("raw_retry", [None, "bad", float("inf"), True])
def test_tier3_retry_count_coercion_handles_none_and_non_numeric(raw_retry: object):
    mod = _load_browser_helper()

    class _StubCDP:
        def drain_events(self, _wait: float) -> list[dict]:
            return []

        def evaluate(self, expression: str, **_kwargs):
            if "btn.click()" in expression:
                return True
            if "document.querySelector('iframe[name=" in expression:
                return {
                    "src": "https://demo.test/SOGo/",
                    "url": "https://demo.test/SOGo/",
                    "title": "Mail",
                    "body_text": "Inbox",
                    "retry_count": raw_retry,
                }
            return None

    spec = {
        "id": "mail",
        "spine_selector": "#spine-btn-mail",
        "iframe_name": "mail-frame",
        "expected_path_prefixes": ["/SOGo/"],
    }
    snap, _ = mod._verify_iframe_tab(_StubCDP(), spec, 2.0, [], [], [])
    assert snap["retry_count"] == 0
    assert snap["reached_target"] is True

    frame_err = mod._evaluate_single_frame(
        {
            "tab_id": "mail",
            "iframe_name": "mail-frame",
            "url": "https://demo.test/SOGo/",
            "unreachable_url": "",
            "retry_count": raw_retry,
            "body_text": "Inbox",
            "reached_target": True,
        },
        expected_path_prefixes=["/SOGo/"],
    )
    assert frame_err is None

