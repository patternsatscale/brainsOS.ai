"""Job status, update, log prune, runner config, OS upgrade, and reboot routes."""

from __future__ import annotations

import logging
import os
import re
import subprocess
from typing import Dict

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from starlette.responses import Response

from brainsos_telemetry.openbao_client import (
    DUMMY_PLACEHOLDER as OPENBAO_DUMMY_PLACEHOLDER,
)
from brainsos_telemetry.openbao_client import (
    TOOL_SECRET_KEYS as OPENBAO_TOOL_SECRET_KEYS,
)
from brainsos_telemetry.openbao_client import (
    put_tool_secrets,
)

from . import AppContext
from ._compat import resolve_repo_root
from .env_utils import (
    ALLOWED_HERMES_TOOL_KEYS,
    HERMES_CUSTOM_KEY_RE,
    _upsert_env_keys,
    parse_env_file_only,
)
from .jobs import job_conflict_response, job_sse_response
from .schemas import (
    ALLOWED_SERVICES,
    HermesConfigRequest,
    OsUpgradeRequest,
    PruneRequest,
    RebootRequest,
    UpdateRequest,
)
from .security import (
    verify_admin_read_security,
    verify_internal_auth,
    verify_state_change_security,
)
from .status import get_runners_status

logger = logging.getLogger("brainsos_telemetry.system")


def register_ops_routes(app: FastAPI, ctx: AppContext) -> None:
    """Register jobs, update, prune-logs, runner config, os-upgrade, and reboot endpoints."""
    repo_root = ctx.repo_root
    job_manager = ctx.job_manager

    @app.get("/api/v1/system/jobs/{job_id}", dependencies=[Depends(verify_internal_auth)])
    async def get_job_status(job_id: str, request: Request) -> JSONResponse:
        ctx.require_wizard_or_admin_read(request)
        job = job_manager.get_job(job_id)
        if not job:
            raise HTTPException(status_code=404, detail=f"Job '{job_id}' not found")
        return JSONResponse(content=job)

    @app.get("/api/v1/system/jobs/{job_id}/stream", dependencies=[Depends(verify_internal_auth)])
    async def stream_job_reattach(job_id: str, request: Request) -> Response:
        ctx.require_wizard_or_admin_read(request)
        job = job_manager.get_job(job_id)
        if not job:
            raise HTTPException(status_code=404, detail=f"Job '{job_id}' not found")

        resolved_id = job["id"]
        job_record = {
            "id": resolved_id,
            "log_file": os.path.join(job_manager.jobs_dir, f"{resolved_id}.log"),
            "cmd": job.get("cmd", []),
            "status": job.get("status", "running"),
            "exit_code": job.get("exit_code"),
            "task": None,
        }
        return job_sse_response(job_record, include_job_id_header=False)

    @app.post(
        "/api/v1/system/update",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def trigger_update(req: UpdateRequest) -> Response:
        if req.service is not None and req.service.lower() not in ALLOWED_SERVICES:
            raise HTTPException(
                status_code=400,
                detail=f"Invalid service '{req.service}'. Must be one of declared compose services: {sorted(list(ALLOWED_SERVICES))}",
            )

        if req.version is not None:
            ver = req.version.strip()
            if not ver or ver.startswith("-") or not re.match(r"^[A-Za-z0-9._-]+$", ver):
                raise HTTPException(
                    status_code=400,
                    detail=f"Invalid version tag '{req.version}'. Must be a valid alphanumeric version identifier.",
                )

        if req.branch is not None:
            br = req.branch.strip()
            if not br or br.startswith("-") or ".." in br or not re.match(r"^[A-Za-z0-9._/-]+$", br):
                raise HTTPException(
                    status_code=400,
                    detail=f"Invalid branch name '{req.branch}'. Must be a valid git branch identifier.",
                )

        update_script = os.path.join(repo_root, "scripts/control/update.sh")
        if not os.path.isfile(update_script):
            raise HTTPException(status_code=500, detail="scripts/control/update.sh not found")

        cmd = [update_script, "--unattended"]
        if req.service:
            cmd.extend(["--service", req.service.lower()])
            if req.reset_version:
                cmd.append("--reset-version")
            elif req.version:
                cmd.extend(["--version", req.version.strip()])
        elif req.containers_only:
            cmd.append("--containers-only")
        elif req.source_only:
            cmd.append("--source-only")
            if req.branch:
                cmd.extend(["--branch", req.branch.strip()])
        elif req.full:
            cmd.append("--full")
            if req.branch:
                cmd.extend(["--branch", req.branch.strip()])

        job = await job_manager.start_job("update", cmd)
        if "error" in job and job["error"] == "conflict":
            return job_conflict_response(job)

        return job_sse_response(job)

    @app.post(
        "/api/v1/system/prune-logs",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def trigger_prune(req: PruneRequest) -> Response:
        prune_script = os.path.join(repo_root, "scripts/control/prune-logs.sh")
        if not os.path.isfile(prune_script):
            raise HTTPException(status_code=500, detail="scripts/control/prune-logs.sh not found")

        cmd = [prune_script]
        if req.check:
            cmd.append("--check")
        elif req.dry_run:
            cmd.append("--dry-run")
        if req.retention_days:
            cmd.extend(["--retention-days", str(req.retention_days)])

        job = await job_manager.start_job("prune", cmd)
        if "error" in job and job["error"] == "conflict":
            return job_conflict_response(job)

        return job_sse_response(job)

    @app.get(
        "/api/v1/system/runners",
        dependencies=[Depends(verify_internal_auth), Depends(verify_admin_read_security)],
    )
    async def list_runners() -> JSONResponse:
        return JSONResponse(content=get_runners_status(repo_root))

    @app.post(
        "/api/v1/system/runners/hermes/config",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def update_hermes_config(req: HermesConfigRequest) -> JSONResponse:
        updates: Dict[str, str] = {}
        key_map = {
            "FIRECRAWL_API_KEY": req.firecrawl_api_key,
            "TAVILY_API_KEY": req.tavily_api_key,
            "EXA_API_KEY": req.exa_api_key,
            "BRAVE_SEARCH_API_KEY": (
                req.brave_search_api_key if req.brave_search_api_key is not None else req.brave_api_key
            ),
            "GITHUB_TOKEN": req.github_token,
        }
        for env_key, raw_val in key_map.items():
            if raw_val is not None:
                val = raw_val.strip()
                if "\n" in val or "\r" in val:
                    raise HTTPException(status_code=400, detail=f"Invalid value for {env_key}")
                updates[env_key] = val

        if req.keys:
            for env_key, raw_val in req.keys.items():
                if raw_val is None:
                    continue
                k = env_key.strip()
                if k not in ALLOWED_HERMES_TOOL_KEYS and not HERMES_CUSTOM_KEY_RE.match(k):
                    raise HTTPException(
                        status_code=400,
                        detail=f"Disallowed runner key '{env_key}'. Use standard tool keys or HERMES_CUSTOM_* prefix.",
                    )
                val = str(raw_val).strip()
                if any(ch in val for ch in ("\n", "\r", "\x00", "'")):
                    raise HTTPException(status_code=400, detail=f"Invalid value for {k}")
                updates[k] = val

        if req.extra_env:
            for env_key, raw_val in req.extra_env.items():
                if raw_val is None:
                    continue
                k = env_key.strip()
                if not HERMES_CUSTOM_KEY_RE.match(k):
                    raise HTTPException(
                        status_code=400,
                        detail=f"Disallowed extra_env key '{env_key}'. Custom overrides must use HERMES_CUSTOM_* prefix.",
                    )
                val = str(raw_val).strip()
                if any(ch in val for ch in ("\n", "\r", "\x00", "'")):
                    raise HTTPException(status_code=400, detail=f"Invalid value for {k}")
                updates[k] = val

        if not updates:
            raise HTTPException(status_code=400, detail="No runner tool keys provided to update")

        env_file = os.path.join(repo_root, ".env")
        try:
            file_env = parse_env_file_only(repo_root)
            stored_in_openbao = put_tool_secrets(repo_root, updates, file_env=file_env)

            env_updates: Dict[str, str] = {}
            runner_env_updates: Dict[str, str] = {}
            for k, val in updates.items():
                if k in OPENBAO_TOOL_SECRET_KEYS:
                    placeholder = OPENBAO_DUMMY_PLACEHOLDER if val else ""
                    runner_env_updates[k] = placeholder
                    # Only retain real keys in host .env when OpenBao isn't active yet
                    env_updates[k] = placeholder if stored_in_openbao else val
                else:
                    env_updates[k] = val
                    runner_env_updates[k] = val

            _upsert_env_keys(repo_root, env_file, env_updates)
            data_dir = file_env.get("BRAINSOS_DATA_DIR") or os.path.join(repo_root, "data")
            if not os.path.isabs(data_dir):
                data_dir = os.path.join(repo_root, data_dir.lstrip("./"))
            hermes_env_path = os.path.join(data_dir, "runners", "hermes", ".env")
            _upsert_env_keys(repo_root, hermes_env_path, runner_env_updates)
        except ValueError as e:
            raise HTTPException(status_code=400, detail=str(e))

        if (req.restart_runner is not False) and os.environ.get("BRAINSOS_STAGE") != "test":
            try:
                subprocess.Popen(
                    ["docker", "compose", "up", "-d", "runner-hermes"],
                    cwd=repo_root,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            except Exception as e:
                logger.warning(f"Failed restarting runner-hermes: {e}")

        return JSONResponse(
            content={
                "status": "updated",
                "stored_in_openbao": stored_in_openbao,
                "runners": get_runners_status(repo_root),
            }
        )

    @app.post(
        "/api/v1/system/os-upgrade",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def trigger_os_upgrade(req: OsUpgradeRequest) -> Response:
        update_script = os.path.join(repo_root, "scripts/control/update.sh")
        if not os.path.isfile(update_script):
            raise HTTPException(status_code=500, detail="scripts/control/update.sh not found")

        cmd = [update_script, "--os-only", "--unattended"]
        if req.dry_run:
            cmd.append("--dry-run")

        job = await job_manager.start_job("os-upgrade", cmd)
        if "error" in job and job["error"] == "conflict":
            return job_conflict_response(job)

        return job_sse_response(job)

    @app.post(
        "/api/v1/system/reboot",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def trigger_reboot(req: RebootRequest) -> Response:
        if not req.confirm:
            raise HTTPException(status_code=400, detail="Reboot confirmation required")

        reboot_script = os.path.join(repo_root, "scripts/control/reboot-appliance.sh")
        if not os.path.isfile(reboot_script):
            fallback_script = os.path.join(resolve_repo_root(), "scripts/control/reboot-appliance.sh")
            if os.path.isfile(fallback_script):
                reboot_script = fallback_script
            else:
                raise HTTPException(status_code=500, detail="scripts/control/reboot-appliance.sh not found")

        cmd = [reboot_script, "--unattended"]
        if req.dry_run or os.environ.get("BRAINSOS_STAGE") == "test":
            cmd.append("--dry-run")

        job = await job_manager.start_job("reboot", cmd)
        if "error" in job and job["error"] == "conflict":
            return job_conflict_response(job)

        return job_sse_response(job)
