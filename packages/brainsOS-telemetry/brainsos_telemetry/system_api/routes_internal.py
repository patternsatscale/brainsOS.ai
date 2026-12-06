"""Internal control-plane routes for tenant-scoped Memory MCP (#432) and write-only OTLP fan-out (#433).

Security boundaries (AGENTS.md Rules 1, 2, 6, 9):
- Memory bridge (`POST /api/v1/internal/memory/{read,write}`):
  Requires `Authorization: Bearer <RUNNER_AUTH_TOKEN>` (constant-time compare).
  Validates `agent_id` (`SAFE_TENANT_ID_RE`) and confines all reads/writes strictly
  inside `<BRAINSOS_DATA_DIR>/agents/<agent_id>/memories/` via `OKFEngine` (Markdown only).
- Write-only OTLP fan-out (`POST /api/v1/internal/otlp/v1/{traces,logs}`):
  Write-only `POST` (zero read/query/delete endpoints). Keeps `LANGFUSE_SECRET_KEY`
  strictly on the host control plane while fanning out Hermes tool-call spans to both
  LiteLLM Lens and Langfuse v4 OTLP (`/api/public/otel/v1/{traces,logs}`).
"""

from __future__ import annotations

import base64
import hmac
import logging
import os
import re
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from typing import Any, Literal

from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel, Field

from brainsos_telemetry.tracing import _resolve_langfuse_base_url, _resolve_lens_endpoint

from . import AppContext
from ._compat import resolve_repo_root
from .env_utils import parse_env_file

logger = logging.getLogger("brainsos.system_api.internal")

_SAFE_TENANT_ID_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$")
_MAX_OTLP_BODY_BYTES = 10 * 1024 * 1024  # 10 MiB safety cap per OTLP batch


class MemoryReadRequest(BaseModel):
    agent_id: str = Field(..., min_length=1, max_length=64)
    rel_path: str = Field(..., min_length=1, max_length=512)


class MemoryWriteRequest(BaseModel):
    agent_id: str = Field(..., min_length=1, max_length=64)
    rel_path: str = Field(..., min_length=1, max_length=512)
    content: str = Field(..., max_length=2 * 1024 * 1024)
    title: str = Field(default="", max_length=256)


def _extract_bearer_token(request: Request) -> str:
    """Return the Bearer token from the Authorization header, or empty string."""
    auth = (request.headers.get("authorization") or "").strip()
    if auth.lower().startswith("bearer "):
        return auth[7:].strip()
    return ""


def _require_runner_auth(request: Request, env: dict[str, str]) -> None:
    """Enforce fail-closed Bearer RUNNER_AUTH_TOKEN authentication on internal memory calls."""
    expected = (env.get("RUNNER_AUTH_TOKEN") or "").strip()
    if not expected:
        raise HTTPException(status_code=503, detail="RUNNER_AUTH_TOKEN is not configured on host")
    presented = _extract_bearer_token(request)
    if not presented or not hmac.compare_digest(presented, expected):
        raise HTTPException(status_code=401, detail="Unauthorized: invalid runner bearer token")


def _require_otlp_auth(request: Request, env: dict[str, str]) -> None:
    """Validate Bearer LITELLM_TRACING_KEY when configured on the host."""
    expected = (env.get("LITELLM_TRACING_KEY") or "").strip()
    if not expected:
        return
    presented = _extract_bearer_token(request)
    if not presented or not hmac.compare_digest(presented, expected):
        raise HTTPException(status_code=401, detail="Unauthorized: invalid OTLP tracing token")


def _resolve_tenant_memories_dir(repo_root: str, env: dict[str, str], agent_id: str) -> str:
    """Resolve and validate `<BRAINSOS_DATA_DIR>/agents/<agent_id>/memories` with symlink containment."""
    clean_agent = agent_id.strip()
    if not _SAFE_TENANT_ID_RE.match(clean_agent):
        raise HTTPException(status_code=400, detail=f"Invalid tenant agent_id: '{agent_id}'")

    raw_data_dir = (env.get("BRAINSOS_DATA_DIR") or "").strip() or os.path.join(repo_root, "data")
    if not os.path.isabs(raw_data_dir):
        raw_data_dir = os.path.abspath(os.path.join(repo_root, raw_data_dir))

    agents_root = os.path.realpath(os.path.join(raw_data_dir, "agents"))
    agent_dir = os.path.realpath(os.path.join(agents_root, clean_agent))
    if os.path.commonpath([agents_root, agent_dir]) != agents_root or agent_dir == agents_root:
        raise HTTPException(status_code=403, detail="Forbidden: tenant directory escapes agents root")

    memories_dir = os.path.realpath(os.path.join(agent_dir, "memories"))
    if os.path.commonpath([agent_dir, memories_dir]) != agent_dir or memories_dir == agent_dir:
        raise HTTPException(status_code=403, detail="Forbidden: memories directory escapes tenant root")

    os.makedirs(memories_dir, exist_ok=True)
    return memories_dir


def _post_otlp_target(url: str, body: bytes, headers: dict[str, str], timeout: float = 5.0) -> tuple[bool, int]:
    """Forward a raw OTLP HTTP payload to a single backend and return `(ok, status_code)`."""
    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = int(getattr(resp, "status", 200))
            return (200 <= status < 300), status
    except urllib.error.HTTPError as exc:
        logger.debug("OTLP fan-out target %s returned HTTP %s", url, exc.code)
        return False, int(exc.code)
    except Exception as exc:
        logger.debug("OTLP fan-out target %s unreachable: %s", url, exc)
        return False, 0


def _is_langfuse_fanout_enabled(env: dict[str, str]) -> bool:
    """Return True when Langfuse OTLP fan-out should receive mirrored agent spans."""
    backend = (env.get("BRAINSOS_TELEMETRY_BACKEND") or "dual").strip().lower()
    if backend in {"lens", "none", "off", "disabled"}:
        return False
    if (env.get("LANGFUSE_ENABLED") or "true").strip().lower() in {"false", "0", "no", "off"}:
        return False
    pk = (env.get("LANGFUSE_PUBLIC_KEY") or "").strip()
    sk = (env.get("LANGFUSE_SECRET_KEY") or "").strip()
    return bool(pk and sk)


def _fanout_otlp_payload(
    signal: Literal["traces", "logs"],
    body: bytes,
    content_type: str,
    incoming_auth: str,
    env: dict[str, str],
) -> dict[str, Any]:
    """Fan out an OTLP payload in parallel to LiteLLM Lens and (when enabled) Langfuse v4."""
    targets: list[tuple[str, str, dict[str, str]]] = []

    lens_traces_url = _resolve_lens_endpoint(env)
    if lens_traces_url:
        if signal == "logs" and lens_traces_url.endswith("/v1/traces"):
            lens_url = lens_traces_url[: -len("/v1/traces")] + "/v1/logs"
        else:
            lens_url = lens_traces_url
        lens_headers = {"Content-Type": content_type}
        if incoming_auth:
            lens_headers["Authorization"] = incoming_auth
        elif env.get("LITELLM_TRACING_KEY"):
            lens_headers["Authorization"] = f"Bearer {env['LITELLM_TRACING_KEY'].strip()}"
        targets.append(("lens", lens_url, lens_headers))

    if _is_langfuse_fanout_enabled(env):
        lf_base = _resolve_langfuse_base_url(env).rstrip("/")
        if lf_base:
            pk = env["LANGFUSE_PUBLIC_KEY"].strip()
            sk = env["LANGFUSE_SECRET_KEY"].strip()
            basic = base64.b64encode(f"{pk}:{sk}".encode("utf-8")).decode("ascii")
            lf_headers = {
                "Content-Type": content_type,
                "Authorization": f"Basic {basic}",
                "x-langfuse-ingestion-version": "4",
            }
            targets.append(("langfuse", f"{lf_base}/api/public/otel/v1/{signal}", lf_headers))

    if not targets:
        raise HTTPException(status_code=503, detail="No OTLP telemetry targets configured")

    results: dict[str, dict[str, Any]] = {}
    with ThreadPoolExecutor(max_workers=len(targets)) as pool:
        futures = {
            name: pool.submit(_post_otlp_target, url, body, headers)
            for name, url, headers in targets
        }
        for name, fut in futures.items():
            ok, status = fut.result()
            results[name] = {"ok": ok, "status": status}

    if not any(r["ok"] for r in results.values()):
        raise HTTPException(status_code=502, detail={"error": "All OTLP fan-out targets failed", "targets": results})
    return {"ok": True, "signal": signal, "targets": results}


def register_internal_routes(app: FastAPI, ctx: AppContext) -> None:
    """Register internal tenant-scoped Memory API (#432) and write-only OTLP fan-out (#433)."""

    @app.post("/api/v1/internal/memory/read")
    def internal_memory_read(payload: MemoryReadRequest, request: Request) -> dict[str, Any]:
        repo_root = ctx.repo_root or resolve_repo_root()
        env = parse_env_file(repo_root)
        _require_runner_auth(request, env)
        memories_dir = _resolve_tenant_memories_dir(repo_root, env, payload.agent_id)
        try:
            from brainsos_memory.okf.engine import OKFEngine

            engine = OKFEngine(root_dir=memories_dir)
            note = engine.read_note(payload.rel_path)
            return {
                "success": True,
                "agent_id": payload.agent_id,
                "rel_path": payload.rel_path,
                "title": note.title,
                "body": note.body,
                "metadata": note.metadata,
            }
        except FileNotFoundError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except (PermissionError, ValueError) as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/v1/internal/memory/write")
    def internal_memory_write(payload: MemoryWriteRequest, request: Request) -> dict[str, Any]:
        repo_root = ctx.repo_root or resolve_repo_root()
        env = parse_env_file(repo_root)
        _require_runner_auth(request, env)
        memories_dir = _resolve_tenant_memories_dir(repo_root, env, payload.agent_id)
        try:
            from brainsos_memory.okf.engine import OKFEngine

            engine = OKFEngine(root_dir=memories_dir)
            note = engine.write_note(rel_path=payload.rel_path, content=payload.content, title=payload.title)
            return {
                "success": True,
                "agent_id": payload.agent_id,
                "rel_path": payload.rel_path,
                "title": note.title,
                "size_bytes": len(note.serialize()),
            }
        except (PermissionError, ValueError) as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/v1/internal/otlp/v1/{signal}")
    async def internal_otlp_fanout(signal: Literal["traces", "logs"], request: Request) -> dict[str, Any]:
        repo_root = ctx.repo_root or resolve_repo_root()
        env = parse_env_file(repo_root)
        _require_otlp_auth(request, env)
        body = await request.body()
        if len(body) > _MAX_OTLP_BODY_BYTES:
            raise HTTPException(status_code=413, detail="OTLP payload exceeds 10 MiB limit")
        content_type = request.headers.get("content-type") or "application/x-protobuf"
        incoming_auth = request.headers.get("authorization") or ""
        return _fanout_otlp_payload(signal, body, content_type, incoming_auth, env)
