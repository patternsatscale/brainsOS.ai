"""Single-flight detached subprocess job manager and SSE log streamers."""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import secrets
import time
from datetime import datetime, timezone
from typing import Any, AsyncGenerator, Dict, Optional

from fastapi.responses import JSONResponse, StreamingResponse

from ._compat import resolve_repo_root

logger = logging.getLogger("brainsos_telemetry.system")


class JobManager:
    """Manages single-flight execution, detached subprocesses, and job log streaming."""

    def __init__(self, repo_root: str):
        self.repo_root = repo_root
        self.jobs_dir = os.path.join(repo_root, "data", "system_jobs")
        os.makedirs(self.jobs_dir, exist_ok=True)
        self.active_job: Optional[Dict[str, Any]] = None
        # `asyncio.Lock` serializes `start_job()` checks so two simultaneous HTTP requests
        # cannot both see `active_job is None` and launch overlapping updates/setups.
        self._lock = asyncio.Lock()

    def get_job(self, job_id: str) -> Optional[Dict[str, Any]]:
        """Retrieve job status, exit code, and execution logs."""
        if job_id in ("latest", "active"):
            if self.active_job:
                return self._format_job(self.active_job)
            try:
                candidates = [
                    os.path.join(self.jobs_dir, fn)
                    for fn in os.listdir(self.jobs_dir)
                    if fn.startswith("job-") and fn.endswith(".json")
                ]
                if candidates:
                    newest_meta = max(candidates, key=os.path.getmtime)
                    job_id = os.path.basename(newest_meta)[:-5]
                else:
                    return None
            except Exception:
                return None

        if not re.match(r"^job-[0-9]+-[0-9a-f]{8,32}$", job_id):
            return None

        if self.active_job and self.active_job["id"] == job_id:
            return self._format_job(self.active_job)

        meta_file = os.path.join(self.jobs_dir, f"{job_id}.json")
        log_file = os.path.join(self.jobs_dir, f"{job_id}.log")
        if os.path.isfile(meta_file):
            try:
                with open(meta_file, "r", encoding="utf-8") as f:
                    meta: Dict[str, Any] = json.load(f)
                if os.path.isfile(log_file):
                    with open(log_file, "r", encoding="utf-8", errors="replace") as f:
                        meta["logs"] = [line.rstrip("\r\n") for line in f]
                else:
                    meta["logs"] = []
                return meta
            except Exception as e:
                logger.warning(f"Error reading job metadata {meta_file}: {e}")
        return None

    def _format_job(self, job: Dict[str, Any]) -> Dict[str, Any]:
        log_file = job["log_file"]
        logs = []
        if os.path.isfile(log_file):
            try:
                with open(log_file, "r", encoding="utf-8", errors="replace") as f:
                    logs = [line.rstrip("\r\n") for line in f]
            except Exception:
                pass
        return {
            "id": job["id"],
            "type": job["type"],
            "cmd": job["cmd"],
            "status": job["status"],
            "exit_code": job["exit_code"],
            "started_at": job["started_at"],
            "completed_at": job.get("completed_at"),
            "logs": logs,
        }

    async def start_job(
        self,
        job_type: str,
        cmd: list[str],
        extra_env: Optional[Dict[str, str]] = None,
    ) -> Dict[str, Any]:
        """Attempt to start a single-flight job. Returns 409 conflict if already busy."""
        async with self._lock:
            if self.active_job is not None:
                task: Optional[asyncio.Task[Any]] = self.active_job.get("task")
                if task and not task.done():
                    return {
                        "error": "conflict",
                        "active_job_id": self.active_job["id"],
                        "type": self.active_job["type"],
                    }

            job_id = f"job-{int(time.time())}-{secrets.token_hex(12)}"
            log_file = os.path.join(self.jobs_dir, f"{job_id}.log")

            with open(log_file, "w", encoding="utf-8") as f:
                f.write(f"--- Job {job_id} ({job_type}) started at {datetime.now(timezone.utc).isoformat()} ---\n")
                f.write(f"Command: {' '.join(cmd)}\n\n")

            job_record: Dict[str, Any] = {
                "id": job_id,
                "type": job_type,
                "cmd": cmd,
                "extra_env": extra_env or {},
                "status": "running",
                "exit_code": None,
                "started_at": datetime.now(timezone.utc).isoformat(),
                "completed_at": None,
                "log_file": log_file,
            }

            # `asyncio.create_task` decouples job lifetime from the HTTP/SSE connection so
            # a Caddy reload or browser refresh never kills a mid-flight setup/update script.
            task = asyncio.create_task(self._run_detached(job_record))
            job_record["task"] = task
            self.active_job = job_record
            return job_record

    async def _run_detached(self, job_record: Dict[str, Any]) -> None:
        """Runs the subprocess decoupled from any HTTP request/client lifecycle."""
        log_file = job_record["log_file"]
        cmd = job_record["cmd"]
        extra_env = job_record.get("extra_env") or {}
        meta_file = os.path.join(self.jobs_dir, f"{job_record['id']}.json")

        try:
            proc = await asyncio.create_subprocess_exec(
                *cmd,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.STDOUT,
                cwd=self.repo_root,
                env={**os.environ, "PYTHONUNBUFFERED": "1", **extra_env},
            )

            assert proc.stdout is not None
            with open(log_file, "a", encoding="utf-8", buffering=1) as f:
                while True:
                    line_bytes = await proc.stdout.readline()
                    if not line_bytes:
                        break
                    line = line_bytes.decode(errors="replace").rstrip("\r\n")
                    f.write(line + "\n")

            await proc.wait()
            exit_code = proc.returncode if proc.returncode is not None else 0
            job_record["exit_code"] = exit_code
            job_record["status"] = "success" if exit_code == 0 else "failed"
            job_record["completed_at"] = datetime.now(timezone.utc).isoformat()

            with open(log_file, "a", encoding="utf-8") as f:
                f.write(
                    f"\n--- Job {job_record['id']} completed with status {job_record['status']} (exit code {exit_code}) at {job_record['completed_at']} ---\n"
                )

        except Exception as e:
            logger.error(f"Error executing detached job {job_record['id']}: {e}")
            job_record["status"] = "failed"
            job_record["exit_code"] = 1
            job_record["completed_at"] = datetime.now(timezone.utc).isoformat()
            with open(log_file, "a", encoding="utf-8") as f:
                f.write(f"\n[ERROR] Exception executing job: {e}\n")
        finally:
            meta = {
                "id": job_record["id"],
                "type": job_record["type"],
                "cmd": job_record["cmd"],
                "status": job_record["status"],
                "exit_code": job_record["exit_code"],
                "started_at": job_record["started_at"],
                "completed_at": job_record["completed_at"],
            }
            try:
                with open(meta_file, "w", encoding="utf-8") as mf:
                    json.dump(meta, mf, indent=2)
            except Exception as e:
                logger.warning(f"Failed writing meta file {meta_file}: {e}")

            async with self._lock:
                if self.active_job and self.active_job["id"] == job_record["id"]:
                    self.active_job = None


async def stream_job_logs(job_record: Dict[str, Any]) -> AsyncGenerator[str, None]:
    """Streams SSE logs by tailing the persistent job log file."""
    log_file = job_record["log_file"]
    job_id = job_record["id"]

    yield f"data: {json.dumps({'type': 'start', 'job_id': job_id, 'cmd': ' '.join(job_record['cmd']), 'status': 'running'})}\n\n"

    for _ in range(20):
        if os.path.exists(log_file):
            break
        await asyncio.sleep(0.05)

    last_pos = 0
    idle_ticks = 0
    while True:
        emitted_any = False
        if os.path.exists(log_file):
            with open(log_file, "r", encoding="utf-8", errors="replace") as f:
                f.seek(last_pos)
                new_data = f.read()
                last_pos = f.tell()

            if new_data:
                for line in new_data.splitlines():
                    if line:
                        emitted_any = True
                        yield f"data: {json.dumps({'type': 'log', 'job_id': job_id, 'line': line, 'status': 'running'})}\n\n"

        if emitted_any:
            idle_ticks = 0
        else:
            idle_ticks += 1
            if idle_ticks >= 15:
                idle_ticks = 0
                # SSE comment heartbeat (`: keepalive`) prevents reverse proxies from closing quiet long-running streams.
                yield ": keepalive\n\n"

        task = job_record.get("task")
        if (task and task.done()) or job_record["status"] in ("success", "failed"):
            if os.path.exists(log_file):
                with open(log_file, "r", encoding="utf-8", errors="replace") as f:
                    f.seek(last_pos)
                    remaining = f.read()
                if remaining:
                    for line in remaining.splitlines():
                        if line:
                            yield f"data: {json.dumps({'type': 'log', 'job_id': job_id, 'line': line, 'status': 'running'})}\n\n"

            status = job_record.get("status", "success")
            exit_code = job_record.get("exit_code", 0)
            yield f"data: {json.dumps({'type': 'complete', 'job_id': job_id, 'exit_code': exit_code, 'status': status})}\n\n"
            break

        await asyncio.sleep(0.2)


def job_conflict_response(job: Dict[str, Any]) -> JSONResponse:
    """Return a standard HTTP 409 JSON response when a single-flight job is already running."""
    return JSONResponse(
        status_code=409,
        content={
            "detail": "A system job is already in progress",
            "active_job_id": job["active_job_id"],
            "type": job["type"],
        },
    )


def job_sse_response(job: Dict[str, Any], *, include_job_id_header: bool = True) -> StreamingResponse:
    """Wrap ``stream_job_logs(job)`` in a proxy-unbuffered SSE ``StreamingResponse``."""
    headers: Dict[str, str] = {
        "Cache-Control": "no-cache",
        "Connection": "keep-alive",
        "X-Accel-Buffering": "no",
    }
    if include_job_id_header:
        headers["X-Job-ID"] = job["id"]
    return StreamingResponse(
        stream_job_logs(job),
        media_type="text/event-stream",
        headers=headers,
    )


async def stream_system_update(
    service: Optional[str] = None,
    version: Optional[str] = None,
    reset_version: bool = False,
    containers_only: bool = False,
    full: bool = False,
    branch: Optional[str] = None,
) -> AsyncGenerator[str, None]:
    """Execute update.sh and stream output lines as Server-Sent Events (SSE)."""
    repo_root = resolve_repo_root()
    update_script = os.path.join(repo_root, "scripts/control/update.sh")

    if not os.path.isfile(update_script):
        err_msg = json.dumps({"type": "error", "line": "scripts/control/update.sh not found", "status": "failed"})
        yield f"data: {err_msg}\n\n"
        return

    cmd = [update_script, "--unattended"]
    if service:
        cmd.extend(["--service", service])
        if reset_version:
            cmd.append("--reset-version")
        elif version:
            cmd.extend(["--version", version.strip()])
    elif containers_only:
        cmd.append("--containers-only")
    elif full:
        cmd.append("--full")
        if branch:
            cmd.extend(["--branch", branch.strip()])

    manager = JobManager(repo_root)
    job = await manager.start_job("update", cmd)
    if "error" in job and job["error"] == "conflict":
        err_msg = json.dumps({"type": "error", "line": "Job already in progress", "status": "failed"})
        yield f"data: {err_msg}\n\n"
        return

    async for chunk in stream_job_logs(job):
        yield chunk


async def stream_prune_logs(
    dry_run: bool = False,
    check: bool = False,
    retention_days: Optional[int] = None,
) -> AsyncGenerator[str, None]:
    """Execute prune-logs.sh and stream output lines as Server-Sent Events (SSE)."""
    repo_root = resolve_repo_root()
    prune_script = os.path.join(repo_root, "scripts/control/prune-logs.sh")

    if not os.path.isfile(prune_script):
        err_msg = json.dumps({"type": "error", "line": "scripts/control/prune-logs.sh not found", "status": "failed"})
        yield f"data: {err_msg}\n\n"
        return

    cmd = [prune_script]
    if check:
        cmd.append("--check")
    elif dry_run:
        cmd.append("--dry-run")
    if retention_days:
        cmd.extend(["--retention-days", str(retention_days)])

    manager = JobManager(repo_root)
    job = await manager.start_job("prune", cmd)
    if "error" in job and job["error"] == "conflict":
        err_msg = json.dumps({"type": "error", "line": "Job already in progress", "status": "failed"})
        yield f"data: {err_msg}\n\n"
        return

    async for chunk in stream_job_logs(job):
        yield chunk
