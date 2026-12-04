"""Tier 1 regression tests for 0.5.3-rc7 cold-boot and soak fixes (C1–C5).

Covers:
- C1: ``scripts/setup/setup-secrets.sh`` (``--sync-oidc`` init guard,
  ``regenerate_root_token()`` self-heal + negative token-present guard,
  and ``secret/tools`` preservation when ``bao kv get`` succeeds).
- C3: ClickHouse low-memory profile (``low-memory.xml``, ``low-memory-users.xml``,
  ``memory-limits.xml``, ``compose.telemetry.yml`` / ``compose.appliance.yml``,
  and ``scripts/setup/setup-lens.sh --pre-up`` recreate & stale table pruning).
- C4: ``scripts/setup/setup-portal.sh`` ``re.escape()`` on Authentik
  ``ProxyProvider.redirect_uris``, parity with ``scripts/control/reload-env.sh``,
  and behavioral ``fake_bin/docker`` execution.
- C5: ``config/authentik/blueprints/brainsos-portal.yaml`` persistent IdP login
  ``session_duration: "days=7"`` matching ``ProxyProvider.access_token_validity``.
- C2: Single Caddy restart guard in ``reload-env.sh`` and iframe self-heal in
  ``ViewportFrame.tsx`` (complementing Portal ``npm run build``).
"""

from __future__ import annotations

import ast
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import types
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

import pytest
import yaml

pytestmark = pytest.mark.tier1

REPO_ROOT = Path(__file__).resolve().parents[3]

SETUP_SECRETS = REPO_ROOT / "scripts" / "setup" / "setup-secrets.sh"
SETUP_LENS = REPO_ROOT / "scripts" / "setup" / "setup-lens.sh"
SETUP_PORTAL = REPO_ROOT / "scripts" / "setup" / "setup-portal.sh"
RELOAD_ENV = REPO_ROOT / "scripts" / "control" / "reload-env.sh"

COMPOSE_TELEMETRY = REPO_ROOT / "docker" / "compose" / "compose.telemetry.yml"
COMPOSE_APPLIANCE = REPO_ROOT / "docker" / "compose" / "compose.appliance.yml"

CH_LOW_MEMORY_XML = REPO_ROOT / "config" / "clickhouse" / "low-memory.xml"
CH_LOW_MEMORY_USERS_XML = REPO_ROOT / "config" / "clickhouse" / "low-memory-users.xml"
CH_MEMORY_LIMITS_XML = REPO_ROOT / "config" / "clickhouse" / "memory-limits.xml"

AUTHENTIK_BLUEPRINT = REPO_ROOT / "config" / "authentik" / "blueprints" / "brainsos-portal.yaml"
AUTHENTIK_THEME_DIR = REPO_ROOT / "config" / "authentik" / "themes" / "brainsos"
PORTAL_VIEWPORT_FRAME = REPO_ROOT / "packages" / "brainsOS-portal" / "src" / "components" / "ViewportFrame.tsx"

ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*m")

C3_DISABLED_SYSTEM_LOGS = (
    "trace_log",
    "text_log",
    "metric_log",
    "latency_log",
    "error_log",
    "asynchronous_metric_log",
    "query_thread_log",
    "query_views_log",
    "query_metric_log",
    "part_log",
    "session_log",
    "processors_profile_log",
    "opentelemetry_span_log",
    "asynchronous_insert_log",
    "backup_log",
    "s3queue_log",
    "blob_storage_log",
    "background_schedule_pool_log",
)


# ---------------------------------------------------------------------------
# C1 Helpers: Self-contained fake_bin/docker OpenBao sandbox
# ---------------------------------------------------------------------------


def _build_fake_openbao_docker(fake_bin: Path) -> Path:
    """Create a Python fake ``docker`` shim for ``setup-secrets.sh``.

    Prepended to ``PATH`` via ``fake_bin`` so shell scripts invoke this stateful
    script instead of a real daemon, allowing fast offline regression tests.
    """
    docker_shim = fake_bin / "docker"
    script = f"""#!{sys.executable}
import json
import os
import sys
from pathlib import Path

LOG_PATH = Path(os.environ["FAKE_DOCKER_LOG"])
STATE_PATH = Path(os.environ["FAKE_DOCKER_STATE"])


def load_state():
    return json.loads(STATE_PATH.read_text(encoding="utf-8"))


def save_state(state):
    STATE_PATH.write_text(json.dumps(state), encoding="utf-8")


def main():
    argv = sys.argv[1:]
    if not argv:
        sys.exit(1)

    stdin_lines = []
    if argv[0] == "exec" and "-i" in argv:
        stdin_text = sys.stdin.read()
        stdin_lines = stdin_text.splitlines()

    cmd_str = " ".join(argv)
    if argv[0] == "exec" and "-c" in argv:
        idx = argv.index("-c")
        if idx + 1 < len(argv):
            cmd_str = argv[idx + 1]

    with LOG_PATH.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps({{"argv": argv, "cmd": cmd_str, "stdin_lines": stdin_lines}}) + "\\n")

    state = load_state()

    if argv[0] == "ps":
        if state.get("container_running", True):
            print("brainsos-control-secrets")
        sys.exit(0)

    if argv[0] == "compose":
        sys.exit(0)

    if argv[0] == "exec":
        if "/v1/sys/health" in cmd_str:
            if not state.get("initialized", False):
                print("501")
            elif state.get("sealed", True):
                print("503")
            else:
                print("200")
            sys.exit(0)

        if "bao status -format=json" in cmd_str:
            print(json.dumps({{"initialized": bool(state.get("initialized", False)), "sealed": bool(state.get("sealed", True))}}))
            sys.exit(0)

        if "bao operator init" in cmd_str:
            state["initialized"] = True
            state["sealed"] = True
            save_state(state)
            print(json.dumps({{"root_token": "hvs.fake-init-root-token", "unseal_keys_b64": ["fake-init-unseal-key"]}}))
            sys.exit(0)

        if "bao operator unseal" in cmd_str:
            if not stdin_lines or not stdin_lines[0].strip():
                sys.stderr.write("missing unseal key on stdin\\n")
                sys.exit(1)
            state["sealed"] = False
            save_state(state)
            sys.exit(0)

        if "bao operator generate-root" in cmd_str:
            if not stdin_lines or not stdin_lines[0].strip():
                sys.stderr.write("missing unseal key on stdin for generate-root\\n")
                sys.exit(1)
            print("hvs.fake-regen-root-token")
            sys.exit(0)

        if "bao read -field=role_id auth/approle/role/egress-proxy/role-id" in cmd_str:
            print("fake-role-id-1234")
            sys.exit(0)

        if "bao write -f -field=secret_id auth/approle/role/egress-proxy/secret-id" in cmd_str:
            print("fake-secret-id-5678")
            sys.exit(0)

        if "bao token create" in cmd_str:
            if "system-api-kv-writer" in cmd_str:
                print("hvs.fake-writer-token")
            elif "oidc-sync" in cmd_str:
                print("hvs.fake-oidc-sync-token")
            else:
                print("hvs.fake-token")
            sys.exit(0)

        if "bao kv get -format=json secret/tools" in cmd_str:
            if state.get("secret_tools_exists", False):
                print(json.dumps({{"data": {{"data": {{"TAVILY_API_KEY": "tvly-existing-op-key"}}}}}}))
                sys.exit(0)
            sys.exit(1)

        if "bao kv put secret/tools" in cmd_str:
            state["secret_tools_exists"] = True
            save_state(state)
            sys.exit(0)

        if (
            "bao secrets list" in cmd_str
            or "bao auth list" in cmd_str
            or "bao policy write" in cmd_str
            or "bao write auth/approle" in cmd_str
            or "bao write auth/oidc/" in cmd_str
            or "bao token renew" in cmd_str
            or "bao token revoke" in cmd_str
            or "/tmp/openbao_ca.pem" in cmd_str
        ):
            sys.exit(0)

    sys.stderr.write(f"unexpected docker invocation: {{argv!r}}\\n")
    sys.exit(1)


if __name__ == "__main__":
    main()
"""
    docker_shim.write_text(script, encoding="utf-8")
    docker_shim.chmod(0o755)
    return docker_shim


def _setup_openbao_sandbox(
    tmp_path: Path,
    *,
    initialized: bool,
    sealed: bool,
    secret_tools_exists: bool,
    container_running: bool = True,
) -> dict[str, Any]:
    """Build an isolated tmp_path filesystem + scrubbed env for ``setup-secrets.sh``."""
    fake_bin = tmp_path / "fake_bin"
    fake_bin.mkdir(parents=True, exist_ok=True)
    _build_fake_openbao_docker(fake_bin)

    home_dir = tmp_path / "home"
    home_dir.mkdir(parents=True, exist_ok=True)
    data_dir = tmp_path / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    ext_dir = tmp_path / "ext"
    ext_dir.mkdir(parents=True, exist_ok=True)

    env_file = tmp_path / ".env"
    env_file.write_text(
        "BRAINSOS_DOMAIN=demo.brainsos.ai\n"
        "AUTH_OPENBAO_CLIENT_SECRET=test-openbao-oidc-client-secret\n",
        encoding="utf-8",
    )
    env_file.chmod(0o600)

    seal_file = ext_dir / "openbao-seal.json"
    writer_token_file = ext_dir / "openbao-system-api.token"
    oidc_sync_token_file = ext_dir / "openbao-oidc-sync.token"
    approle_env = data_dir / "control_plane" / "openbao_approle" / "egress-approle.env"
    legacy_seal_file = data_dir / "control_plane" / "openbao" / ".seal.json"

    state_file = tmp_path / "state.json"
    state_file.write_text(
        json.dumps(
            {
                "initialized": initialized,
                "sealed": sealed,
                "secret_tools_exists": secret_tools_exists,
                "container_running": container_running,
            }
        ),
        encoding="utf-8",
    )
    docker_log = tmp_path / "docker_calls.jsonl"

    env = {
        "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/local/bin:/usr/bin:/bin')}",
        "HOME": str(home_dir),
        "BRAINSOS_ENV_FILE": str(env_file),
        "BRAINSOS_DATA_DIR": str(data_dir),
        "BRAINSOS_OPENBAO_SEAL_FILE": str(seal_file),
        "BRAINSOS_OPENBAO_WRITER_TOKEN_FILE": str(writer_token_file),
        "BRAINSOS_OPENBAO_OIDC_SYNC_TOKEN_FILE": str(oidc_sync_token_file),
        "FAKE_DOCKER_LOG": str(docker_log),
        "FAKE_DOCKER_STATE": str(state_file),
    }

    return {
        "env": env,
        "env_file": env_file,
        "data_dir": data_dir,
        "ext_dir": ext_dir,
        "seal_file": seal_file,
        "writer_token_file": writer_token_file,
        "oidc_sync_token_file": oidc_sync_token_file,
        "approle_env": approle_env,
        "legacy_seal_file": legacy_seal_file,
        "docker_log": docker_log,
        "state_file": state_file,
    }


def _read_docker_calls(log_path: Path) -> list[dict[str, Any]]:
    if not log_path.exists():
        return []
    return [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines() if line.strip()]


# ---------------------------------------------------------------------------
# C1 Tests: scripts/setup/setup-secrets.sh
# ---------------------------------------------------------------------------


@pytest.mark.tier1
def test_c1_setup_secrets_sync_oidc_skips_uninitialized_openbao(tmp_path: Path) -> None:
    """C1: ``--sync-oidc`` on uninitialized OpenBao exits 0, warns, and never calls init."""
    sb = _setup_openbao_sandbox(
        tmp_path,
        initialized=False,
        sealed=True,
        secret_tools_exists=False,
    )

    proc = subprocess.run(
        ["bash", str(SETUP_SECRETS), "--sync-oidc"],
        cwd=REPO_ROOT,
        env=sb["env"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=20,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert "[WARN] OpenBao is not initialized yet" in clean_stdout

    calls = _read_docker_calls(sb["docker_log"])
    cmds = [c["cmd"] for c in calls]
    assert any(c["argv"][0] == "ps" for c in calls)
    assert any("/v1/sys/health" in cmd for cmd in cmds)
    assert any("bao status -format=json" in cmd for cmd in cmds)

    for forbidden in (
        "bao operator init",
        "bao operator generate-root",
        "bao operator unseal",
        "bao write auth/oidc",
    ):
        assert not any(forbidden in cmd for cmd in cmds), f"Unexpected {forbidden!r} call: {cmds}"

    assert not sb["seal_file"].exists()
    assert not sb["writer_token_file"].exists()
    assert not sb["oidc_sync_token_file"].exists()
    assert not sb["approle_env"].exists()
    assert not sb["legacy_seal_file"].exists()


@pytest.mark.tier1
def test_c1_setup_secrets_self_heals_missing_tokens_via_regenerate_root_token(tmp_path: Path) -> None:
    """C1: Initialized OpenBao with seal file but missing tokens triggers ``regenerate_root_token()``."""
    sb = _setup_openbao_sandbox(
        tmp_path,
        initialized=True,
        sealed=False,
        secret_tools_exists=False,
    )
    sb["seal_file"].write_text(json.dumps({"unseal_key": "fake-unseal-key-b64"}), encoding="utf-8")
    sb["seal_file"].chmod(0o600)

    proc = subprocess.run(
        ["bash", str(SETUP_SECRETS)],
        cwd=REPO_ROOT,
        env=sb["env"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=20,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert "Regenerated one-time OpenBao root token" in clean_stdout
    assert "Revoked initial OpenBao root token" in clean_stdout

    calls = _read_docker_calls(sb["docker_log"])
    cmds = [c["cmd"] for c in calls]

    regen_calls = [c for c in calls if "bao operator generate-root" in c["cmd"]]
    assert len(regen_calls) == 1
    assert regen_calls[0]["stdin_lines"] == ["fake-unseal-key-b64"]
    assert "fake-unseal-key-b64" not in " ".join(regen_calls[0]["argv"])

    assert not any("bao operator init" in cmd for cmd in cmds)
    for policy in ("openbao-admin", "egress-proxy-ro", "system-api-kv-writer", "oidc-sync"):
        assert any(f"bao policy write {policy}" in cmd for cmd in cmds)
    assert any("bao write auth/approle/role/egress-proxy" in cmd for cmd in cmds)
    assert any("bao read -field=role_id auth/approle/role/egress-proxy/role-id" in cmd for cmd in cmds)
    assert any("bao write -f -field=secret_id auth/approle/role/egress-proxy/secret-id" in cmd for cmd in cmds)
    assert any("bao token create -policy=system-api-kv-writer" in cmd for cmd in cmds)
    assert any("bao token create -policy=oidc-sync" in cmd for cmd in cmds)
    assert any("bao kv get -format=json secret/tools" in cmd for cmd in cmds)
    assert any("bao kv put secret/tools -" in cmd for cmd in cmds)
    assert any("bao write auth/oidc/config" in cmd for cmd in cmds)
    assert any("bao write auth/oidc/role/admin" in cmd for cmd in cmds)

    revoke_calls = [c for c in calls if "bao token revoke -self" in c["cmd"]]
    assert len(revoke_calls) == 1
    assert revoke_calls[0]["stdin_lines"][0] == "hvs.fake-regen-root-token"

    assert stat.S_IMODE(sb["writer_token_file"].stat().st_mode) == 0o600
    assert stat.S_IMODE(sb["oidc_sync_token_file"].stat().st_mode) == 0o600
    assert stat.S_IMODE(sb["approle_env"].stat().st_mode) == 0o600
    assert sb["writer_token_file"].read_text(encoding="utf-8").strip() == "hvs.fake-writer-token"
    assert sb["oidc_sync_token_file"].read_text(encoding="utf-8").strip() == "hvs.fake-oidc-sync-token"

    approle_text = sb["approle_env"].read_text(encoding="utf-8")
    assert "OPENBAO_ROLE_ID=fake-role-id-1234" in approle_text
    assert "OPENBAO_SECRET_ID=fake-secret-id-5678" in approle_text

    seal_data = json.loads(sb["seal_file"].read_text(encoding="utf-8"))
    assert seal_data == {"unseal_key": "fake-unseal-key-b64"}
    assert "root_token" not in seal_data


@pytest.mark.tier1
@pytest.mark.parametrize("present_tokens", [("writer", "oidc"), ("writer",), ("oidc",)])
def test_c1_setup_secrets_skips_regenerate_root_token_when_tokens_exist(
    tmp_path: Path,
    present_tokens: tuple[str, ...],
) -> None:
    """C1 negative guard: self-heal does NOT run when writer or oidc-sync token already exists."""
    sb = _setup_openbao_sandbox(
        tmp_path,
        initialized=True,
        sealed=False,
        secret_tools_exists=True,
    )
    sb["seal_file"].write_text(json.dumps({"unseal_key": "fake-unseal-key-b64"}), encoding="utf-8")
    sb["seal_file"].chmod(0o600)

    if "writer" in present_tokens:
        sb["writer_token_file"].write_text("hvs.existing-writer\n", encoding="utf-8")
        sb["writer_token_file"].chmod(0o600)
    if "oidc" in present_tokens:
        sb["oidc_sync_token_file"].write_text("hvs.existing-oidc\n", encoding="utf-8")
        sb["oidc_sync_token_file"].chmod(0o600)

    proc = subprocess.run(
        ["bash", str(SETUP_SECRETS)],
        cwd=REPO_ROOT,
        env=sb["env"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=20,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert "Regenerated one-time OpenBao root token" not in clean_stdout

    calls = _read_docker_calls(sb["docker_log"])
    cmds = [c["cmd"] for c in calls]
    assert not any("bao operator generate-root" in cmd for cmd in cmds)
    assert not any("bao operator init" in cmd for cmd in cmds)
    assert not any("bao kv put secret/tools" in cmd for cmd in cmds)

    renew_calls = [c for c in calls if "bao token renew -self" in c["cmd"]]
    renewed_tokens = {c["stdin_lines"][0] for c in renew_calls if c["stdin_lines"]}
    if "writer" in present_tokens:
        assert "hvs.existing-writer" in renewed_tokens
        assert sb["writer_token_file"].read_text(encoding="utf-8").strip() == "hvs.existing-writer"
    if "oidc" in present_tokens:
        assert "hvs.existing-oidc" in renewed_tokens
        assert any("bao write auth/oidc/config" in cmd for cmd in cmds)
        assert sb["oidc_sync_token_file"].read_text(encoding="utf-8").strip() == "hvs.existing-oidc"


@pytest.mark.tier1
def test_c1_setup_secrets_preserves_existing_secret_tools_when_kv_get_succeeds(tmp_path: Path) -> None:
    """C1: ``secret/tools`` is never overwritten when ``bao kv get secret/tools`` succeeds."""
    sb = _setup_openbao_sandbox(
        tmp_path,
        initialized=True,
        sealed=False,
        secret_tools_exists=True,
    )
    sb["seal_file"].write_text(json.dumps({"unseal_key": "fake-unseal-key-b64"}), encoding="utf-8")
    sb["seal_file"].chmod(0o600)

    proc = subprocess.run(
        ["bash", str(SETUP_SECRETS)],
        cwd=REPO_ROOT,
        env=sb["env"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=20,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert "OpenBao KV v2 secret/tools already present; preserving existing tool secrets." in clean_stdout
    assert "Seeded tool secrets" not in clean_stdout

    calls = _read_docker_calls(sb["docker_log"])
    kv_get_calls = [c for c in calls if "bao kv get -format=json secret/tools" in c["cmd"]]
    assert len(kv_get_calls) == 1
    assert kv_get_calls[0]["stdin_lines"][0] == "hvs.fake-writer-token"
    assert not any("bao kv put secret/tools" in c["cmd"] for c in calls)
    assert any("bao token revoke -self" in c["cmd"] for c in calls)


# ---------------------------------------------------------------------------
# C3 Helpers & Tests: ClickHouse low-memory profile + compose + setup-lens.sh
# ---------------------------------------------------------------------------


class _ComposeSafeLoader(yaml.SafeLoader):
    """YAML SafeLoader supporting Docker Compose ``!reset`` override tag."""


_ComposeSafeLoader.add_constructor("!reset", lambda loader, node: [])


@pytest.mark.tier1
def test_c3_compose_telemetry_mounts_low_memory_profiles_and_mem_limit() -> None:
    """C3: ``compose.telemetry.yml`` mounts low-memory XMLs, sets 1792m, and appliance overlay keeps them."""
    telemetry = yaml.load(COMPOSE_TELEMETRY.read_text(encoding="utf-8"), Loader=_ComposeSafeLoader)
    ch = telemetry["services"]["clickhouse"]

    assert ch["mem_limit"] == "${CLICKHOUSE_MEM_LIMIT:-1792m}"
    volumes = ch["volumes"]
    expected_mounts = (
        "../../config/clickhouse/lens-keeper.xml:/etc/clickhouse-server/config.d/lens-keeper.xml:ro",
        "../../config/clickhouse/memory-limits.xml:/etc/clickhouse-server/config.d/memory-limits.xml:ro",
        "../../config/clickhouse/low-memory.xml:/etc/clickhouse-server/config.d/low-memory.xml:ro",
        "../../config/clickhouse/low-memory-users.xml:/etc/clickhouse-server/users.d/low-memory-users.xml:ro",
    )
    for mount in expected_mounts:
        assert mount in volumes, f"Missing ClickHouse volume mount: {mount}"

    appliance = yaml.load(COMPOSE_APPLIANCE.read_text(encoding="utf-8"), Loader=_ComposeSafeLoader)
    app_ch = appliance["services"]["clickhouse"]
    assert "mem_limit" not in app_ch
    assert "volumes" not in app_ch


@pytest.mark.tier1
def test_c3_clickhouse_low_memory_xml_disables_18_logs_bounds_query_log_and_pools() -> None:
    """C3: ``low-memory.xml`` disables all 18 diagnostic logs, sets 3-day ``query_log`` TTL, and caps pools."""
    root = ET.parse(CH_LOW_MEMORY_XML).getroot()
    assert root.tag == "clickhouse"

    removed_tags = [el.tag for el in root if el.attrib.get("remove") == "1"]
    assert len(removed_tags) == 18
    assert set(removed_tags) == set(C3_DISABLED_SYSTEM_LOGS)

    qlog = root.find("query_log")
    assert qlog is not None
    assert qlog.attrib.get("replace") == "1"
    assert qlog.findtext("database") == "system"
    assert qlog.findtext("table") == "query_log"
    engine = (qlog.findtext("engine") or "").strip()
    assert "MergeTree" in engine
    assert "TTL event_date + INTERVAL 3 DAY DELETE" in engine
    assert int(qlog.findtext("flush_interval_milliseconds") or "0") == 7500

    bg_pool = int(root.findtext("background_pool_size") or "0")
    bg_ratio = int(root.findtext("background_merges_mutations_concurrency_ratio") or "0")
    assert bg_pool == 2
    assert bg_ratio == 2
    assert int(root.findtext("background_schedule_pool_size") or "0") == 8
    assert int(root.findtext("background_common_pool_size") or "0") == 4
    assert int(root.findtext("background_move_pool_size") or "0") == 1
    assert int(root.findtext("background_fetches_pool_size") or "0") == 1
    assert int(root.findtext("background_buffer_flush_schedule_pool_size") or "0") == 1
    assert int(root.findtext("background_message_broker_schedule_pool_size") or "0") == 1
    assert int(root.findtext("background_distributed_schedule_pool_size") or "0") == 1
    assert int(root.findtext("max_concurrent_queries") or "0") == 32

    mt = root.find("merge_tree")
    assert mt is not None
    assert int(mt.findtext("merge_max_block_size") or "0") == 1024
    assert int(mt.findtext("max_bytes_to_merge_at_max_space_in_pool") or "0") == 1073741824
    assert int(mt.findtext("number_of_free_entries_in_pool_to_lower_max_size_of_merge") or "-1") == 0
    mut_entries = int(mt.findtext("number_of_free_entries_in_pool_to_execute_mutation") or "0")
    opt_entries = int(mt.findtext("number_of_free_entries_in_pool_to_execute_optimize_entire_partition") or "0")
    assert mut_entries == 2
    assert opt_entries == 2
    assert mut_entries <= bg_pool * bg_ratio
    assert opt_entries <= bg_pool * bg_ratio


@pytest.mark.tier1
def test_c3_clickhouse_users_and_memory_limits_budget_consistency() -> None:
    """C3: Memory ceilings strictly ascend: 256 MiB spill < 768 MiB query < 1.5 GiB server < 1792 MiB container."""
    users_root = ET.parse(CH_LOW_MEMORY_USERS_XML).getroot()
    assert users_root.tag == "clickhouse"
    default = users_root.find("./profiles/default")
    assert default is not None

    assert int(default.findtext("max_threads") or "0") == 2
    assert int(default.findtext("max_block_size") or "0") == 8192
    max_query_mem = int(default.findtext("max_memory_usage") or "0")
    ext_group = int(default.findtext("max_bytes_before_external_group_by") or "0")
    ext_sort = int(default.findtext("max_bytes_before_external_sort") or "0")
    assert ext_group == 256 * 1024 * 1024
    assert ext_sort == 256 * 1024 * 1024
    assert max_query_mem == 768 * 1024 * 1024
    assert int(default.findtext("log_queries") or "0") == 1

    limits_root = ET.parse(CH_MEMORY_LIMITS_XML).getroot()
    assert limits_root.tag == "clickhouse"
    max_server_mem = int(limits_root.findtext("max_server_memory_usage") or "0")
    assert max_server_mem == int(1.5 * 1024 * 1024 * 1024)
    assert int(limits_root.findtext("mark_cache_size") or "0") == 64 * 1024 * 1024
    assert int(limits_root.findtext("uncompressed_cache_size") or "0") == 64 * 1024 * 1024

    telemetry = yaml.load(COMPOSE_TELEMETRY.read_text(encoding="utf-8"), Loader=_ComposeSafeLoader)
    mem_limit_expr = telemetry["services"]["clickhouse"]["mem_limit"]
    match = re.fullmatch(r"\$\{CLICKHOUSE_MEM_LIMIT:-(\d+)m\}", mem_limit_expr)
    assert match is not None
    container_limit_bytes = int(match.group(1)) * 1024 * 1024
    assert container_limit_bytes == 1792 * 1024 * 1024

    assert ext_group == ext_sort < max_query_mem < max_server_mem < container_limit_bytes
    assert container_limit_bytes - max_server_mem >= 256 * 1024 * 1024


def _setup_fake_lens_env(
    tmp_path: Path,
    *,
    low_memory_present: bool,
    stale_tables: list[str],
) -> dict[str, Any]:
    """Create isolated ``.env`` and Python ``fake_bin/docker`` shim for ``setup-lens.sh --pre-up``.

    Seeds clean hex tokens (avoiding sentinel strings like ``change_me``) so
    ``setup-lens.sh`` exercises its steady-state pre-flight SQL and ClickHouse paths.
    """
    fake_bin = tmp_path / "fake_bin"
    fake_bin.mkdir(parents=True, exist_ok=True)
    docker_log = tmp_path / "docker_calls.jsonl"
    pruned_sql = tmp_path / "pruned_tables.sql"

    # Use clean hex secrets without placeholder substrings ("mock", "change_me", etc.)
    env_file = tmp_path / ".env"
    env_file.write_text(
        "LENS_ADMIN_TOKEN=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n"
        "LENS_GATEWAY_SECRET=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210\n"
        "LITELLM_LENS_SERVICE_TOKEN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n"
        "LENS_CLICKHOUSE_PASSWORD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n"
        "LENS_CLICKHOUSE_DB=lens\n"
        "LENS_CLICKHOUSE_USER=lens\n"
        "LANGFUSE_ENABLED=true\n"
        "LENS_ENABLED=true\n"
        "LITELLM_IMAGE_TAG=v1.109.1\n",
        encoding="utf-8",
    )
    env_file.chmod(0o600)

    docker_shim = fake_bin / "docker"
    shim_code = f"""#!{sys.executable}
import json
import os
import sys
from pathlib import Path

LOG_PATH = Path(os.environ["FAKE_DOCKER_LOG"])
PRUNED_PATH = Path(os.environ["FAKE_PRUNED_SQL"])


def main():
    argv = sys.argv[1:]
    stdin_data = ""
    if argv and argv[0] == "exec" and "-i" in argv:
        stdin_data = sys.stdin.read()

    with LOG_PATH.open("a", encoding="utf-8") as fh:
        fh.write(json.dumps({{"argv": argv, "stdin": stdin_data}}) + "\\n")

    if argv[:2] == ["ps", "--format"]:
        print("brainsos-telemetry-clickhouse")
        sys.exit(0)

    if argv[:2] == ["inspect", "--format"]:
        print("clickhouse/clickhouse-server:26.2")
        sys.exit(0)

    if argv[:2] == ["compose", "up"]:
        sys.exit(0)

    if argv and argv[0] == "exec":
        joined = " ".join(argv)
        if "/etc/clickhouse-server/config.d/lens-keeper.xml" in argv:
            sys.exit(0)
        if "/etc/clickhouse-server/config.d/low-memory.xml" in argv:
            sys.exit(0 if os.environ.get("FAKE_CH_LOW_MEMORY_PRESENT") == "1" else 1)
        if "/etc/clickhouse-server/users.d/default-user.xml" in argv:
            sys.exit(0)
        if "wget " in joined:
            sys.exit(0)
        if "KeeperMap" in joined:
            print("KeeperMap")
            sys.exit(0)
        if "clickhouse-client" in joined and "--multiquery" in joined:
            # Must check FROM system.tables BEFORE DROP TABLE because the SELECT
            # query template itself contains the string "DROP TABLE IF EXISTS system.".
            if "FROM system.tables" in stdin_data:
                for tbl in json.loads(os.environ["FAKE_STALE_TABLES_JSON"]):
                    print(f"DROP TABLE IF EXISTS system.{{tbl}} SYNC;")
                sys.exit(0)
            if "DROP TABLE IF EXISTS system." in stdin_data:
                with PRUNED_PATH.open("a", encoding="utf-8") as pf:
                    pf.write(stdin_data)
                sys.exit(0)
            sys.exit(0)

    sys.stderr.write(f"unexpected docker invocation: {{argv!r}}\\n")
    sys.exit(1)


if __name__ == "__main__":
    main()
"""
    docker_shim.write_text(shim_code, encoding="utf-8")
    docker_shim.chmod(0o755)

    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("BRAINSOS_") and not k.startswith("LENS_") and k != "LITELLM_LENS_SERVICE_TOKEN"
    }
    env.update(
        {
            "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/local/bin:/usr/bin:/bin')}",
            "BRAINSOS_ENV_FILE": str(env_file),
            "FAKE_DOCKER_LOG": str(docker_log),
            "FAKE_PRUNED_SQL": str(pruned_sql),
            "FAKE_CH_LOW_MEMORY_PRESENT": "1" if low_memory_present else "0",
            "FAKE_STALE_TABLES_JSON": json.dumps(stale_tables),
        }
    )
    return {
        "env": env,
        "docker_log": docker_log,
        "pruned_sql": pruned_sql,
    }


@pytest.mark.tier1
def test_c3_setup_lens_recreates_clickhouse_when_low_memory_xml_missing(tmp_path: Path) -> None:
    """C3: ``setup-lens.sh --pre-up`` runs ``docker compose up -d clickhouse`` when ``low-memory.xml`` is absent."""
    ctx = _setup_fake_lens_env(
        tmp_path,
        low_memory_present=False,
        stale_tables=["trace_log", "query_log_1"],
    )

    proc = subprocess.run(
        ["bash", str(SETUP_LENS), "--pre-up"],
        cwd=REPO_ROOT,
        env=ctx["env"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=15,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert "Updating brainsos-telemetry-clickhouse" in clean_stdout

    calls = _read_docker_calls(ctx["docker_log"])
    argvs = [c["argv"] for c in calls]
    assert ["exec", "brainsos-telemetry-clickhouse", "test", "-f", "/etc/clickhouse-server/config.d/low-memory.xml"] in argvs
    assert ["compose", "up", "-d", "clickhouse"] in argvs


@pytest.mark.tier1
def test_c3_setup_lens_skips_recreate_when_present_and_prunes_stale_tables(tmp_path: Path) -> None:
    """C3: ``setup-lens.sh --pre-up`` skips recreate when present and drops stale MergeTree diagnostic tables."""
    stale = ["trace_log", "text_log_0", "background_schedule_pool_log", "query_log_1"]
    ctx = _setup_fake_lens_env(
        tmp_path,
        low_memory_present=True,
        stale_tables=stale,
    )

    proc = subprocess.run(
        ["bash", str(SETUP_LENS), "--pre-up"],
        cwd=REPO_ROOT,
        env=ctx["env"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=15,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert "Pruned disabled ClickHouse diagnostic system-log tables (low-memory profile)." in clean_stdout

    calls = _read_docker_calls(ctx["docker_log"])
    argvs = [c["argv"] for c in calls]
    assert ["exec", "brainsos-telemetry-clickhouse", "test", "-f", "/etc/clickhouse-server/config.d/low-memory.xml"] in argvs
    assert ["compose", "up", "-d", "clickhouse"] not in argvs

    query_calls = [c for c in calls if "FROM system.tables" in c.get("stdin", "")]
    assert len(query_calls) == 1
    stale_sql = query_calls[0]["stdin"]
    for log_name in C3_DISABLED_SYSTEM_LOGS:
        assert f"match(name, '^{log_name}(_[0-9]+)?$')" in stale_sql
    assert "match(name, '^query_log_[0-9]+$')" in stale_sql
    assert stale_sql.count("engine LIKE '%MergeTree'") == 19

    pruned_lines = ctx["pruned_sql"].read_text(encoding="utf-8").splitlines()
    assert pruned_lines == [
        "DROP TABLE IF EXISTS system.trace_log SYNC;",
        "DROP TABLE IF EXISTS system.text_log_0 SYNC;",
        "DROP TABLE IF EXISTS system.background_schedule_pool_log SYNC;",
        "DROP TABLE IF EXISTS system.query_log_1 SYNC;",
    ]


# ---------------------------------------------------------------------------
# C4 Helpers & Tests: setup-portal.sh & reload-env.sh ProxyProvider redirect_uris
# ---------------------------------------------------------------------------


def _extract_ak_shell_python(script_path: Path, required_symbol: str = "ProxyProvider") -> str:
    # Extract the inline Python block passed to `ak shell -c '...'` so unit tests can
    # execute the exact production script logic in-process without a live Django container.
    txt = script_path.read_text(encoding="utf-8")
    blocks = re.findall(r"ak shell -c '(.*?)\n'", txt, flags=re.S)
    matches = [b for b in blocks if required_symbol in b]
    assert len(matches) == 1, f"Expected 1 ak shell block with {required_symbol} in {script_path}, found {len(matches)}"
    return matches[0]


def _build_authentik_stubs() -> tuple[dict[str, types.ModuleType], dict[str, Any]]:
    """Create minimal in-process ``authentik.*`` module stubs for executing ``ak shell`` blocks.

    Injected into ``sys.modules`` during the test so Django ORM calls inside the
    extracted ``ak shell`` script mutate ``state`` cleanly offline.
    """
    state: dict[str, Any] = {
        "outposts": [],
        "proxy_providers": [],
        "applications": [],
        "oauth2_providers": [],
    }

    class _QuerySet:
        def __init__(self, items: list[Any]):
            self._items = items

        def all(self) -> list[Any]:
            return list(self._items)

        def filter(self, **kwargs: Any) -> _QuerySet:
            return _QuerySet([])

        def first(self) -> Any:
            return self._items[0] if self._items else None

        def get_or_create(self, **kwargs: Any) -> tuple[Any, bool]:
            obj = types.SimpleNamespace(**kwargs)
            return obj, True

    class Outpost:
        def __init__(self) -> None:
            self._config: dict[str, Any] = {}
            self.saved = 0

        def save(self) -> None:
            self.saved += 1

    class ProxyProvider:
        def __init__(self) -> None:
            self.external_host = ""
            self.cookie_domain = ""
            self.access_token_validity = ""
            self.refresh_token_validity = ""
            self.redirect_uris = ""
            self.saved = 0

        def save(self) -> None:
            self.saved += 1

    class Application:
        def __init__(self, slug: str) -> None:
            self.slug = slug
            self.meta_launch_url = ""
            self.saved = 0

        def save(self) -> None:
            self.saved += 1

    class User:
        objects = _QuerySet([])

    class Group:
        objects = _QuerySet([])

    class OAuth2Provider:
        def __init__(self, client_id: str) -> None:
            self.client_id = client_id
            self.client_secret = ""
            self.redirect_uris = ""
            self.saved = 0

        def save(self) -> None:
            self.saved += 1

    class _NullModel:
        objects = _QuerySet([])

    outpost = Outpost()
    proxy = ProxyProvider()
    apps = [Application(s) for s in ("brainsos-portal", "litellm", "langfuse", "openbao-vault")]
    oauth2s = [OAuth2Provider(c) for c in ("litellm-proxy", "langfuse-trace", "openbao-vault")]

    state["outposts"].append(outpost)
    state["proxy_providers"].append(proxy)
    state["applications"].extend(apps)
    state["oauth2_providers"].extend(oauth2s)

    Outpost.objects = _QuerySet(state["outposts"])
    ProxyProvider.objects = _QuerySet(state["proxy_providers"])
    Application.objects = _QuerySet(state["applications"])
    OAuth2Provider.objects = _QuerySet(state["oauth2_providers"])

    def _mod(name: str, **attrs: Any) -> types.ModuleType:
        m = types.ModuleType(name)
        for k, v in attrs.items():
            setattr(m, k, v)
        return m

    modules = {
        "authentik": _mod("authentik"),
        "authentik.outposts": _mod("authentik.outposts"),
        "authentik.outposts.models": _mod("authentik.outposts.models", Outpost=Outpost),
        "authentik.providers": _mod("authentik.providers"),
        "authentik.providers.proxy": _mod("authentik.providers.proxy"),
        "authentik.providers.proxy.models": _mod("authentik.providers.proxy.models", ProxyProvider=ProxyProvider),
        "authentik.providers.oauth2": _mod("authentik.providers.oauth2"),
        "authentik.providers.oauth2.models": _mod("authentik.providers.oauth2.models", OAuth2Provider=OAuth2Provider),
        "authentik.core": _mod("authentik.core"),
        "authentik.core.models": _mod("authentik.core.models", Application=Application, User=User, Group=Group),
        "authentik.flows": _mod("authentik.flows"),
        "authentik.flows.models": _mod("authentik.flows.models", Flow=_NullModel),
        "authentik.sources": _mod("authentik.sources"),
        "authentik.sources.oauth": _mod("authentik.sources.oauth"),
        "authentik.sources.oauth.models": _mod(
            "authentik.sources.oauth.models",
            OAuthSource=_NullModel,
            OAuthSourcePropertyMapping=_NullModel,
        ),
        "authentik.stages": _mod("authentik.stages"),
        "authentik.stages.identification": _mod("authentik.stages.identification"),
        "authentik.stages.identification.models": _mod(
            "authentik.stages.identification.models",
            IdentificationStage=_NullModel,
        ),
    }
    return modules, state


def _exec_ak_block(code: str, monkeypatch: pytest.MonkeyPatch, domain: str) -> dict[str, Any]:
    modules, state = _build_authentik_stubs()
    for name, mod in modules.items():
        monkeypatch.setitem(sys.modules, name, mod)
    monkeypatch.setenv("AK_EFFECTIVE_DOMAIN", domain)
    monkeypatch.setenv("AK_OPERATOR_PASSWORD", "")
    monkeypatch.setenv("AK_LITELLM_CLIENT_SECRET", "")
    monkeypatch.setenv("AK_LANGFUSE_CLIENT_SECRET", "")
    monkeypatch.setenv("AK_OPENBAO_CLIENT_SECRET", "")
    monkeypatch.setenv("AK_COGNITO_ENABLED", "false")
    ns: dict[str, Any] = {"__name__": "__main__"}
    exec(compile(code, "<ak_shell>", "exec"), ns)
    return state


@pytest.mark.tier1
def test_c4_setup_portal_ast_and_escaped_proxy_redirect_uris(monkeypatch: pytest.MonkeyPatch) -> None:
    """C4: ``setup-portal.sh`` wraps all 4 ``ProxyProvider.redirect_uris`` URLs in ``re.escape(u)``."""
    code = _extract_ak_shell_python(SETUP_PORTAL, "ProxyProvider")
    tree = ast.parse(code)

    imported_re = any(
        isinstance(node, ast.Import) and any(alias.name == "re" for alias in node.names)
        for node in ast.walk(tree)
    )
    assert imported_re, "setup-portal.sh ak shell block must import re"

    re_escape_calls = [
        node
        for node in ast.walk(tree)
        if isinstance(node, ast.Call)
        and isinstance(node.func, ast.Attribute)
        and isinstance(node.func.value, ast.Name)
        and node.func.value.id == "re"
        and node.func.attr == "escape"
    ]
    assert len(re_escape_calls) >= 1, "setup-portal.sh must call re.escape(...) for ProxyProvider.redirect_uris"

    for domain in ("demo.brainsos.ai", "local.brainsos.ai"):
        state = _exec_ak_block(code, monkeypatch, domain)
        proxy = state["proxy_providers"][0]
        assert proxy.saved == 1
        assert proxy.external_host == f"https://{domain}"
        expected_cookie_dom = "local.brainsos.ai" if domain.endswith("local.brainsos.ai") else ""
        assert proxy.cookie_domain == expected_cookie_dom

        expected_urls = [
            f"https://{domain}/outpost.goauthentik.io/callback?X-authentik-auth-callback=true",
            f"https://{domain}?X-authentik-auth-callback=true",
            "https://local.brainsos.ai/outpost.goauthentik.io/callback?X-authentik-auth-callback=true",
            "https://local.brainsos.ai?X-authentik-auth-callback=true",
        ]
        patterns = proxy.redirect_uris.splitlines()
        assert len(patterns) == 4
        assert patterns == [re.escape(u) for u in expected_urls]

        for pat, literal_url in zip(patterns, expected_urls):
            assert r"\?X\-authentik\-auth\-callback=true" in pat
            assert re.search(r"(?<!\\)\?", pat) is None
            assert re.fullmatch(pat, literal_url) is not None
            # Reject unescaped regex ambiguity: missing '?' or unescaped '.' wildcard or omitted char before '?'
            assert re.fullmatch(pat, literal_url.replace("?", "")) is None
            assert re.fullmatch(pat, literal_url.replace(".brainsos.ai", "XbrainsosXai")) is None
            assert re.fullmatch(pat, re.sub(r".\?", "?", literal_url)) is None
            # Contrast: unescaped literal URL fails Authentik's regex fullmatch
            assert re.fullmatch(literal_url, literal_url) is None


@pytest.mark.tier1
def test_c4_setup_portal_and_reload_env_proxy_redirect_parity(monkeypatch: pytest.MonkeyPatch) -> None:
    """C4: ``setup-portal.sh`` and ``reload-env.sh`` generate identical escaped ``ProxyProvider.redirect_uris``."""
    portal_code = _extract_ak_shell_python(SETUP_PORTAL, "ProxyProvider")
    reload_code = _extract_ak_shell_python(RELOAD_ENV, "ProxyProvider")
    ast.parse(reload_code)

    for domain in ("demo.brainsos.ai", "local.brainsos.ai"):
        portal_proxy = _exec_ak_block(portal_code, monkeypatch, domain)["proxy_providers"][0]
        reload_proxy = _exec_ak_block(reload_code, monkeypatch, domain)["proxy_providers"][0]

        assert reload_proxy.redirect_uris == portal_proxy.redirect_uris
        assert reload_proxy.external_host == portal_proxy.external_host
        assert reload_proxy.cookie_domain == portal_proxy.cookie_domain
        assert reload_proxy.access_token_validity == "days=7"
        assert reload_proxy.refresh_token_validity == "days=30"


@pytest.mark.tier1
@pytest.mark.parametrize(
    ("domain", "expected_cookie_domain"),
    [("demo.brainsos.ai", ""), ("local.brainsos.ai", "local.brainsos.ai")],
)
def test_c4_setup_portal_fake_docker_execution(
    tmp_path: Path,
    domain: str,
    expected_cookie_domain: str,
) -> None:
    """C4: Behavioral ``fake_bin/docker`` execution of ``setup-portal.sh`` (``BRAINSOS_APPLIANCE=true``)."""
    # Copy the production script and assets into an isolated tmp_path workspace so relative
    # path lookups resolve inside tmp_path without mutating the live repository tree.
    ws = tmp_path / "ws"
    (ws / "scripts" / "setup").mkdir(parents=True)
    shutil.copy2(SETUP_PORTAL, ws / "scripts" / "setup" / "setup-portal.sh")
    (ws / "scripts" / "setup" / "setup-portal.sh").chmod(0o755)

    theme_dst = ws / "config" / "authentik" / "themes" / "brainsos"
    theme_dst.mkdir(parents=True)
    shutil.copy2(AUTHENTIK_THEME_DIR / "login.html", theme_dst / "login.html")
    shutil.copy2(AUTHENTIK_THEME_DIR / "theme.css", theme_dst / "theme.css")

    bp_dst = ws / "config" / "authentik" / "blueprints"
    bp_dst.mkdir(parents=True)
    shutil.copy2(AUTHENTIK_BLUEPRINT, bp_dst / "brainsos-portal.yaml")

    dist_dir = ws / "packages" / "brainsOS-portal" / "dist"
    dist_dir.mkdir(parents=True)
    (dist_dir / "index.html").write_text("<html><body>portal</body></html>\n", encoding="utf-8")

    (ws / ".env").write_text(
        "BRAINSOS_APPLIANCE=true\n"
        f"BRAINSOS_DOMAIN={domain}\n"
        f"BRAINSOS_DATA_DIR={ws / 'data'}\n",
        encoding="utf-8",
    )

    stubs_dir = tmp_path / "stubs"
    for pkg in (
        "authentik",
        "authentik/outposts",
        "authentik/providers",
        "authentik/providers/proxy",
        "authentik/providers/oauth2",
        "authentik/core",
    ):
        d = stubs_dir / pkg
        d.mkdir(parents=True, exist_ok=True)
        (d / "__init__.py").write_text("", encoding="utf-8")

    (stubs_dir / "authentik" / "outposts" / "models.py").write_text(
        "class Outpost:\n"
        "    class _Mgr:\n"
        "        def all(self): return [Outpost()]\n"
        "    objects = _Mgr()\n"
        "    def __init__(self): self._config = {}\n"
        "    def save(self): pass\n",
        encoding="utf-8",
    )
    (stubs_dir / "authentik" / "providers" / "proxy" / "models.py").write_text(
        "import json, os\n"
        "from pathlib import Path\n"
        "class ProxyProvider:\n"
        "    class _Mgr:\n"
        "        def all(self): return [ProxyProvider()]\n"
        "    objects = _Mgr()\n"
        "    def __init__(self):\n"
        "        self.external_host = ''\n"
        "        self.cookie_domain = ''\n"
        "        self.redirect_uris = ''\n"
        "    def save(self):\n"
        "        Path(os.environ['FAKE_PORTAL_CAPTURE']).write_text(json.dumps({\n"
        "            'external_host': self.external_host,\n"
        "            'cookie_domain': self.cookie_domain,\n"
        "            'redirect_uris': self.redirect_uris,\n"
        "        }), encoding='utf-8')\n",
        encoding="utf-8",
    )
    (stubs_dir / "authentik" / "providers" / "oauth2" / "models.py").write_text(
        "class OAuth2Provider:\n"
        "    class _Mgr:\n"
        "        def all(self):\n"
        "            return [OAuth2Provider(c) for c in ('litellm-proxy', 'langfuse-trace', 'openbao-vault')]\n"
        "    objects = _Mgr()\n"
        "    def __init__(self, cid):\n"
        "        self.client_id = cid\n"
        "        self.client_secret = ''\n"
        "        self.redirect_uris = ''\n"
        "    def save(self): pass\n",
        encoding="utf-8",
    )
    (stubs_dir / "authentik" / "core" / "models.py").write_text(
        "class Application:\n"
        "    class _Mgr:\n"
        "        def all(self):\n"
        "            return [Application(s) for s in ('brainsos-portal', 'litellm', 'langfuse', 'openbao-vault')]\n"
        "    objects = _Mgr()\n"
        "    def __init__(self, slug):\n"
        "        self.slug = slug\n"
        "        self.meta_launch_url = ''\n"
        "    def save(self): pass\n"
        "class User:\n"
        "    class _Mgr:\n"
        "        def filter(self, **kw): return self\n"
        "        def first(self): return None\n"
        "    objects = _Mgr()\n",
        encoding="utf-8",
    )

    capture_path = tmp_path / "proxy_provider_capture.json"
    fake_bin = tmp_path / "fake_bin"
    fake_bin.mkdir()
    docker_shim = fake_bin / "docker"
    docker_shim.write_text(
        f"""#!{sys.executable}
import os
import subprocess
import sys

argv = sys.argv[1:]

if argv and argv[0] == "ps":
    print("brainsos-auth-server")
    sys.exit(0)

if argv and argv[0] == "exec":
    child_env = os.environ.copy()
    i = 1
    while i < len(argv):
        tok = argv[i]
        if tok == "-i":
            i += 1
        elif tok == "-e" and i + 1 < len(argv):
            k, _, v = argv[i + 1].partition("=")
            child_env[k] = v
            i += 2
        else:
            break
    # argv[i] is container name; argv[i+1:] is container command
    cmd = argv[i + 1 :]
    if cmd[:2] == ["ak", "apply_blueprint"]:
        sys.exit(0)
    if cmd[:3] == ["ak", "shell", "-c"] and len(cmd) >= 4:
        child_env["PYTHONPATH"] = os.environ["FAKE_STUBS_DIR"]
        res = subprocess.run([sys.executable, "-c", cmd[3]], env=child_env, check=False)
        sys.exit(res.returncode)

sys.stderr.write(f"unexpected docker invocation: {{argv!r}}\\n")
sys.exit(1)
""",
        encoding="utf-8",
    )
    docker_shim.chmod(0o755)

    env = {
        "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/local/bin:/usr/bin:/bin')}",
        "HOME": str(tmp_path),
        "FAKE_STUBS_DIR": str(stubs_dir),
        "FAKE_PORTAL_CAPTURE": str(capture_path),
    }

    proc = subprocess.run(
        ["bash", str(ws / "scripts" / "setup" / "setup-portal.sh")],
        cwd=ws,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=15,
    )

    clean_stdout = ANSI_ESCAPE_RE.sub("", proc.stdout)
    assert proc.returncode == 0, f"stderr={proc.stderr}\nstdout={clean_stdout}"
    assert capture_path.exists()

    captured = json.loads(capture_path.read_text(encoding="utf-8"))
    expected_urls = [
        f"https://{domain}/outpost.goauthentik.io/callback?X-authentik-auth-callback=true",
        f"https://{domain}?X-authentik-auth-callback=true",
        "https://local.brainsos.ai/outpost.goauthentik.io/callback?X-authentik-auth-callback=true",
        "https://local.brainsos.ai?X-authentik-auth-callback=true",
    ]
    assert captured["external_host"] == f"https://{domain}"
    assert captured["cookie_domain"] == expected_cookie_domain
    assert captured["redirect_uris"].splitlines() == [re.escape(u) for u in expected_urls]


# ---------------------------------------------------------------------------
# C5 Test: config/authentik/blueprints/brainsos-portal.yaml session_duration
# ---------------------------------------------------------------------------


class _AuthentikBlueprintLoader(yaml.SafeLoader):
    """YAML SafeLoader supporting Authentik blueprint tags (!Find, !Format, !Env, !KeyOf)."""


def _construct_authentik_tag(loader: yaml.SafeLoader, tag_suffix: str, node: yaml.Node) -> tuple[str, Any]:
    if isinstance(node, yaml.ScalarNode):
        return (f"!{tag_suffix}", loader.construct_scalar(node))
    if isinstance(node, yaml.SequenceNode):
        return (f"!{tag_suffix}", loader.construct_sequence(node))
    if isinstance(node, yaml.MappingNode):
        return (f"!{tag_suffix}", loader.construct_mapping(node))
    return (f"!{tag_suffix}", None)


_AuthentikBlueprintLoader.add_multi_constructor("!", _construct_authentik_tag)


@pytest.mark.tier1
def test_c5_authentik_blueprint_persists_login_session_duration() -> None:
    """C5: ``default-authentication-login`` persists ``session_duration: days=7`` matching ProxyProvider."""
    data = yaml.load(AUTHENTIK_BLUEPRINT.read_text(encoding="utf-8"), Loader=_AuthentikBlueprintLoader)
    assert data["version"] == 1
    entries = data["entries"]
    assert isinstance(entries, list)

    login_entries = [
        e
        for e in entries
        if e.get("model") == "authentik_stages_user_login.userloginstage"
        and e.get("identifiers", {}).get("name") == "default-authentication-login"
    ]
    assert len(login_entries) == 1
    session_duration = login_entries[0]["attrs"]["session_duration"]
    assert session_duration == "days=7"

    proxy_entries = [
        e
        for e in entries
        if e.get("model") == "authentik_providers_proxy.proxyprovider"
        and e.get("identifiers", {}).get("name") == "brainsOS Portal Ingress"
    ]
    assert len(proxy_entries) == 1
    assert proxy_entries[0]["attrs"]["access_token_validity"] == session_duration == "days=7"


# ---------------------------------------------------------------------------
# C2 Defense-in-Depth Guard: reload-env.sh Caddy single-restart + ViewportFrame
# ---------------------------------------------------------------------------


@pytest.mark.tier1
def test_c2_reload_env_single_caddy_restart_and_viewport_retry() -> None:
    """C2: ``reload-env.sh`` avoids double Caddy restarts and ``ViewportFrame.tsx`` self-heals transient loads."""
    reload_txt = RELOAD_ENV.read_text(encoding="utf-8")
    for marker in ("CADDY_CID_BEFORE", "CADDY_STARTED_BEFORE", "CADDY_CID_AFTER", "CADDY_STARTED_AFTER"):
        assert marker in reload_txt
    assert "docker compose up -d caddy" in reload_txt
    assert "docker compose restart caddy" in reload_txt

    viewport_txt = PORTAL_VIEWPORT_FRAME.read_text(encoding="utf-8")
    assert "chrome-error://" in viewport_txt
    assert "dataset.retryCount" in viewport_txt
    assert "brainsos:iframe-auth-redirect-at" in viewport_txt
    assert "window.top?.location.assign(" in viewport_txt
