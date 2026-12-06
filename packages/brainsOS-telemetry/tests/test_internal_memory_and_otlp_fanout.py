"""Unit tests for tenant-scoped Memory MCP bridge (#432) and write-only OTLP fan-out (#433)."""

from __future__ import annotations

import base64
import json
import sqlite3
from pathlib import Path
from typing import Any

from brainsos_telemetry import system as sys_mod
from fastapi.testclient import TestClient


def _make_client(tmp_path: Path, monkeypatch: Any, env_text: str) -> TestClient:
    (tmp_path / ".env").write_text(env_text, encoding="utf-8")
    monkeypatch.setenv("BRAINSOS_REPO_ROOT", str(tmp_path))
    monkeypatch.setattr(sys_mod, "get_repo_root", lambda: str(tmp_path))
    app = sys_mod.create_system_api_app()
    return TestClient(app)


# ------------------------------------------------------------------------------
# Issue #432: Tenant-scoped Memory MCP bridge
# ------------------------------------------------------------------------------


def test_memory_bridge_requires_valid_runner_bearer_token(tmp_path: Path, monkeypatch: Any) -> None:
    client = _make_client(tmp_path, monkeypatch, "RUNNER_AUTH_TOKEN=tok-secret-123\n")
    r_missing = client.post(
        "/api/v1/internal/memory/write",
        json={"agent_id": "bawtford", "rel_path": "research/test.md", "content": "hello"},
    )
    assert r_missing.status_code == 401

    r_wrong = client.post(
        "/api/v1/internal/memory/write",
        headers={"Authorization": "Bearer wrong-token"},
        json={"agent_id": "bawtford", "rel_path": "research/test.md", "content": "hello"},
    )
    assert r_wrong.status_code == 401


def test_memory_bridge_write_and_read_roundtrip_and_isolation(tmp_path: Path, monkeypatch: Any) -> None:
    data_dir = tmp_path / "data"
    client = _make_client(
        tmp_path,
        monkeypatch,
        f"RUNNER_AUTH_TOKEN=tok-secret-123\nBRAINSOS_DATA_DIR={data_dir}\n",
    )
    hdrs = {"Authorization": "Bearer tok-secret-123"}

    w = client.post(
        "/api/v1/internal/memory/write",
        headers=hdrs,
        json={
            "agent_id": "bawtford",
            "rel_path": "research/justin.md",
            "content": "Research findings on Justin.",
            "title": "Justin Research",
        },
    )
    assert w.status_code == 200, w.text
    assert w.json()["success"] is True
    written_file = data_dir / "agents" / "bawtford" / "memories" / "research" / "justin.md"
    assert written_file.is_file()

    r = client.post(
        "/api/v1/internal/memory/read",
        headers=hdrs,
        json={"agent_id": "bawtford", "rel_path": "research/justin.md"},
    )
    assert r.status_code == 200, r.text
    assert "Research findings on Justin." in r.json()["body"]

    # Cross-tenant isolation: marvin cannot read bawtford's note
    r_cross = client.post(
        "/api/v1/internal/memory/read",
        headers=hdrs,
        json={"agent_id": "marvin", "rel_path": "research/justin.md"},
    )
    assert r_cross.status_code == 404

    # Path traversal & non-Markdown (Rule 1) rejected
    r_trav = client.post(
        "/api/v1/internal/memory/write",
        headers=hdrs,
        json={"agent_id": "../etc", "rel_path": "research/x.md", "content": "bad"},
    )
    assert r_trav.status_code == 400

    r_db = client.post(
        "/api/v1/internal/memory/write",
        headers=hdrs,
        json={"agent_id": "bawtford", "rel_path": "research/evil.sqlite", "content": "bad"},
    )
    assert r_db.status_code == 400


def test_mcp_memory_module_delegates_to_remote_bridge_when_unmounted(tmp_path: Path, monkeypatch: Any) -> None:
    from brainsos_mcp.modules import memory as mcp_mem

    # Create a Hermes state.db with an anchored mail-bawtford-... session
    hermes_home = tmp_path / "hermes_home"
    hermes_home.mkdir()
    con = sqlite3.connect(hermes_home / "state.db")
    con.execute("CREATE TABLE sessions (id TEXT, started_at INTEGER, last_activity_at INTEGER)")
    con.execute("INSERT INTO sessions VALUES ('mail-bawtford-1-abc123', 100, 200)")
    con.commit()
    con.close()

    monkeypatch.setenv("HERMES_HOME", str(hermes_home))
    monkeypatch.setenv("BRAINSOS_MEMORY_API_URL", "http://sandbox-gateway:4319")
    monkeypatch.setenv("BRAINSOS_MEMORY_ROOT", str(tmp_path / "nonexistent_mount"))
    monkeypatch.delenv("BRAINSOS_AGENT_ID", raising=False)
    monkeypatch.delenv("AGENT_ID", raising=False)
    monkeypatch.delenv("HERMES_AGENT_ID", raising=False)
    monkeypatch.delenv("TENANT_ID", raising=False)

    assert mcp_mem._use_remote_memory_api() == "http://sandbox-gateway:4319"
    agent_id, clean_path = mcp_mem._resolve_remote_tenant_and_path("research/justin.md")
    assert agent_id == "bawtford"
    assert clean_path == "research/justin.md"


# ------------------------------------------------------------------------------
# Issue #433: Write-only control-plane OTLP fan-out to Lens + Langfuse
# ------------------------------------------------------------------------------


def test_otlp_fanout_forwards_to_both_lens_and_langfuse_without_leaking_secrets(
    tmp_path: Path, monkeypatch: Any
) -> None:
    from brainsos_telemetry.system_api import routes_internal

    client = _make_client(
        tmp_path,
        monkeypatch,
        (
            "BRAINSOS_TELEMETRY_BACKEND=dual\n"
            "LANGFUSE_ENABLED=true\n"
            "LANGFUSE_HOST=http://127.0.0.1:3001\n"
            "LANGFUSE_PUBLIC_KEY=pk-lf-test\n"
            "LANGFUSE_SECRET_KEY=sk-lf-super-secret\n"
            "LENS_OTLP_ENDPOINT=http://127.0.0.1:4318/v1/traces\n"
            "LITELLM_TRACING_KEY=lens-tok-xyz\n"
        ),
    )

    recorded: list[tuple[str, bytes, dict[str, str]]] = []

    def fake_post(url: str, body: bytes, headers: dict[str, str], timeout: float = 5.0) -> tuple[bool, int]:
        recorded.append((url, body, headers))
        return True, 200

    monkeypatch.setattr(routes_internal, "_post_otlp_target", fake_post)
    monkeypatch.setattr(routes_internal, "_resolve_lens_endpoint", lambda _env: "http://127.0.0.1:4318/v1/traces")
    monkeypatch.setattr(routes_internal, "_resolve_langfuse_base_url", lambda _env: "http://127.0.0.1:3001")

    # Write-only: GET must not be allowed
    assert client.get("/api/v1/internal/otlp/v1/traces").status_code == 405

    # Missing/wrong token rejected
    assert client.post("/api/v1/internal/otlp/v1/traces", content=b"proto-bytes").status_code == 401

    resp = client.post(
        "/api/v1/internal/otlp/v1/traces",
        headers={
            "Authorization": "Bearer lens-tok-xyz",
            "Content-Type": "application/x-protobuf",
        },
        content=b"\x0a\x04tool",
    )
    assert resp.status_code == 200, resp.text
    data = resp.json()
    assert data["ok"] is True
    assert data["targets"]["lens"]["ok"] is True
    assert data["targets"]["langfuse"]["ok"] is True
    assert "sk-lf-super-secret" not in json.dumps(data)

    by_url = {u: (b, h) for u, b, h in recorded}
    assert "http://127.0.0.1:4318/v1/traces" in by_url
    assert "http://127.0.0.1:3001/api/public/otel/v1/traces" in by_url

    expected_basic = base64.b64encode(b"pk-lf-test:sk-lf-super-secret").decode("ascii")
    lf_body, lf_headers = by_url["http://127.0.0.1:3001/api/public/otel/v1/traces"]
    assert lf_body == b"\x0a\x04tool"
    assert lf_headers["Authorization"] == f"Basic {expected_basic}"
    assert lf_headers["x-langfuse-ingestion-version"] == "4"
