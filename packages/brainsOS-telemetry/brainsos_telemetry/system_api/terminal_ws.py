"""Interactive host terminal HTTP fallback and PTY WebSocket routes."""

from __future__ import annotations

import asyncio
import fcntl
import getpass
import json
import os
import pty
import pwd
import signal
import socket
import struct
import subprocess
import termios
from typing import Any, Dict, Optional

from fastapi import Depends, FastAPI, HTTPException, WebSocket, WebSocketDisconnect
from fastapi.responses import JSONResponse

from . import AppContext
from .schemas import TerminalExecRequest
from .security import (
    _is_allowed_origin,
    _is_authorized_admin,
    _resolve_authenticated_identity_from_headers,
    is_valid_internal_token,
    verify_internal_auth,
    verify_state_change_security,
)
from .status import get_appliance_identity


def _resolve_privilege_drop_user(ident: Dict[str, Any]) -> Optional[pwd.struct_passwd]:
    """When the System API daemon runs as root (UID 0), drop shell/PTY privileges to the operator OS user."""
    if os.geteuid() != 0:
        return None
    for candidate in (ident.get("superuser_username") or "", "admin", "ubuntu"):
        if not candidate:
            continue
        try:
            return pwd.getpwnam(candidate)
        except KeyError:
            continue
    return None


def _build_sanitized_terminal_env(
    work_dir: str,
    data_dir: str,
    target_pw: Optional[pwd.struct_passwd],
) -> Dict[str, str]:
    """Construct operator console environment without leaking control-plane master tokens.

    Security boundary: starts from a minimal allowlisted dictionary rather than inheriting
    ``os.environ`` so ``SYSTEM_API_TOKEN`` and control-plane secrets never leak into PTY shells.
    """
    env = {
        "PATH": os.environ.get("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"),
        "LANG": os.environ.get("LANG", "C.UTF-8"),
        "TERM": "xterm-256color",
        "HUSHLOGIN": "TRUE",
        "BASH_SILENCE_DEPRECATION_WARNING": "1",
        "PYTHONWARNINGS": "ignore",
        "BRAINSOS_HOME": str(work_dir),
        "BRAINSOS_DATA_DIR": str(data_dir),
        "PWD": str(work_dir),
    }
    if target_pw is not None:
        env["HOME"] = target_pw.pw_dir
        env["USER"] = target_pw.pw_name
        env["LOGNAME"] = target_pw.pw_name
    else:
        env["HOME"] = os.environ.get("HOME", str(work_dir))
        env["USER"] = os.environ.get("USER", getpass.getuser())
        env["LOGNAME"] = env["USER"]
    return env


def register_terminal_routes(app: FastAPI, ctx: AppContext) -> None:
    """Register HTTP exec fallback and WebSocket PTY host console routes."""
    repo_root = ctx.repo_root

    @app.post(
        "/api/v1/system/terminal/exec",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def terminal_exec(req: TerminalExecRequest) -> JSONResponse:
        cmd_str = (req.command or "").strip()
        if not cmd_str:
            raise HTTPException(status_code=400, detail="Command cannot be empty")
        work_dir = repo_root
        if req.cwd and os.path.isdir(req.cwd):
            work_dir = os.path.abspath(req.cwd)

        ident = get_appliance_identity(repo_root)
        data_dir = ident.get("data_dir") or os.path.join(work_dir, "data")
        target_pw = _resolve_privilege_drop_user(ident)
        env = _build_sanitized_terminal_env(work_dir, str(data_dir), target_pw)
        exec_kwargs: Dict[str, Any] = {}
        spawn_cwd = work_dir
        if target_pw is not None:
            exec_kwargs["user"] = target_pw.pw_uid
            exec_kwargs["group"] = target_pw.pw_gid
            try:
                exec_kwargs["extra_groups"] = os.getgrouplist(target_pw.pw_name, target_pw.pw_gid)
            except Exception:
                pass
            if not os.access(work_dir, os.R_OK | os.X_OK):
                spawn_cwd = target_pw.pw_dir if os.path.isdir(target_pw.pw_dir) else "/"

        try:
            proc = await asyncio.create_subprocess_exec(
                "/bin/bash",
                "-c",
                f"{cmd_str}\nprintf '\\n__BRAINSOS_CWD__=%s\\n' \"$(pwd)\"",
                cwd=spawn_cwd,
                env=env,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                **exec_kwargs,
            )
            stdout_b, stderr_b = await asyncio.wait_for(proc.communicate(), timeout=30.0)
            stdout_txt = stdout_b.decode("utf-8", errors="replace")
            stderr_txt = stderr_b.decode("utf-8", errors="replace")
            new_cwd = spawn_cwd
            if "__BRAINSOS_CWD__=" in stdout_txt:
                parts = stdout_txt.rsplit("__BRAINSOS_CWD__=", 1)
                stdout_txt = parts[0].rstrip("\n")
                detected = parts[1].strip()
                if detected and os.path.isdir(detected):
                    new_cwd = detected
            return JSONResponse(
                content={
                    "stdout": stdout_txt,
                    "stderr": stderr_txt,
                    "exit_code": proc.returncode or 0,
                    "cwd": new_cwd,
                }
            )
        except asyncio.TimeoutError:
            return JSONResponse(
                status_code=408,
                content={"stdout": "", "stderr": "Command timed out after 30 seconds.", "exit_code": 124, "cwd": spawn_cwd},
            )
        except Exception as e:
            raise HTTPException(status_code=500, detail=f"Terminal execution failed: {e}")

    @app.websocket("/api/v1/system/terminal/ws")
    async def terminal_ws(websocket: WebSocket) -> None:
        ok, _reason = is_valid_internal_token(websocket.headers.get("X-BrainsOS-Internal"), repo_root)
        if not ok:
            await websocket.close(code=1008)
            return

        # Cross-Site WebSocket Hijacking (CSWSH) defense: browsers skip CORS preflight on
        # WebSocket upgrades, so enforce an explicit Origin allowlist on the handshake.
        ws_origin = websocket.headers.get("Origin")
        if ws_origin:
            if not _is_allowed_origin(ws_origin, repo_root):
                await websocket.close(code=1008)
                return
        elif os.environ.get("BRAINSOS_STAGE") != "test":
            await websocket.close(code=1008)
            return

        username = _resolve_authenticated_identity_from_headers(websocket.headers)
        if not username or not _is_authorized_admin(websocket.headers, username, repo_root):
            await websocket.close(code=1008)
            return

        await websocket.accept()
        ident = get_appliance_identity(repo_root)
        work_dir = repo_root if os.path.isdir(repo_root) else ("/opt/brainsos" if os.path.isdir("/opt/brainsos") else "/")
        data_dir = ident.get("data_dir") or os.path.join(work_dir, "data")
        console_user = ident.get("console_user") or username

        # Allocate a pseudo-terminal pair: `master_fd` stays in Python to stream I/O over
        # WebSocket, while `slave_fd` becomes stdin/stdout/stderr for the interactive shell.
        master_fd, slave_fd = pty.openpty()
        try:
            fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 120, 0, 0))
        except OSError:
            pass
        shell_bin = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
        target_pw = _resolve_privilege_drop_user(ident)
        env = _build_sanitized_terminal_env(work_dir, str(data_dir), target_pw)
        env["PS1"] = r"\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ "

        if target_pw is not None:
            console_user = target_pw.pw_name
            try:
                os.fchown(slave_fd, target_pw.pw_uid, target_pw.pw_gid)
            except OSError:
                pass

            def _preexec() -> None:
                # Start a new session and claim `slave_fd` as the controlling TTY (TIOCSCTTY)
                # so job control (Ctrl-C / SIGINT) works properly inside the shell.
                os.setsid()
                try:
                    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
                except OSError:
                    pass
                os.initgroups(target_pw.pw_name, target_pw.pw_gid)
                os.setgid(target_pw.pw_gid)
                os.setuid(target_pw.pw_uid)
        else:

            def _preexec() -> None:
                os.setsid()
                try:
                    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
                except OSError:
                    pass

        spawn_cwd = work_dir
        if target_pw is not None and not os.access(work_dir, os.R_OK | os.X_OK):
            spawn_cwd = target_pw.pw_dir if os.path.isdir(target_pw.pw_dir) else "/"

        shell_cmd = [shell_bin, "--norc", "--noprofile", "-i"] if shell_bin.endswith("bash") else [shell_bin, "-i"]
        proc = subprocess.Popen(
            shell_cmd,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            cwd=spawn_cwd,
            env=env,
            preexec_fn=_preexec,
            close_fds=True,
        )
        os.close(slave_fd)

        fl = fcntl.fcntl(master_fd, fcntl.F_GETFL)
        fcntl.fcntl(master_fd, fcntl.F_SETFL, fl | os.O_NONBLOCK)

        stop_event = asyncio.Event()

        async def _pty_reader() -> None:
            while not stop_event.is_set():
                try:
                    data = os.read(master_fd, 4096)
                    if not data:
                        break
                    await websocket.send_text(
                        json.dumps({"type": "output", "data": data.decode("utf-8", errors="replace")})
                    )
                except BlockingIOError:
                    if proc.poll() is not None:
                        break
                    await asyncio.sleep(0.03)
                except Exception:
                    break

        reader_task: Optional[asyncio.Task[None]] = None
        try:
            await websocket.send_text(
                json.dumps(
                    {
                        "type": "ready",
                        "cwd": work_dir,
                        "user": username,
                        "console_user": console_user,
                        "hostname": ident.get("local_domain") or socket.getfqdn(),
                    }
                )
            )
            banner = (
                "\x1b[2J\x1b[H\x1b[3J"
                "\x1b[1;32m● brainsOS Appliance Host Console\x1b[0m"
                f" \x1b[90m({spawn_cwd})\x1b[0m\r\n"
                f"\x1b[90m  Source: \x1b[32m{work_dir}\x1b[90m • Data: \x1b[32m{data_dir}\x1b[0m\r\n"
                "\x1b[90m  Helpful commands: \x1b[36mdocker compose ps\x1b[90m • "
                "\x1b[36m./scripts/control/start-control-plane.sh status\x1b[90m • "
                "\x1b[36mclear\x1b[0m\r\n\r\n"
            )
            await websocket.send_text(json.dumps({"type": "output", "data": banner}))
            reader_task = asyncio.create_task(_pty_reader())
            while True:
                raw_msg = await websocket.receive_text()
                try:
                    msg = json.loads(raw_msg)
                except Exception:
                    msg = {"type": "input", "data": raw_msg}

                mtype = msg.get("type", "input")
                if mtype == "input":
                    inp = str(msg.get("data", ""))
                    if inp:
                        os.write(master_fd, inp.encode("utf-8"))
                elif mtype == "resize":
                    cols = max(20, min(500, int(msg.get("cols", 120))))
                    rows = max(5, min(200, int(msg.get("rows", 32))))
                    winsize = struct.pack("HHHH", rows, cols, 0, 0)
                    fcntl.ioctl(master_fd, termios.TIOCSWINSZ, winsize)
                elif mtype == "ping":
                    await websocket.send_text(json.dumps({"type": "pong"}))
        except WebSocketDisconnect:
            pass
        except Exception:
            pass
        finally:
            stop_event.set()
            if reader_task is not None:
                reader_task.cancel()
            try:
                os.close(master_fd)
            except Exception:
                pass
            if proc.poll() is None:
                try:
                    os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
                except Exception:
                    try:
                        proc.terminate()
                    except Exception:
                        pass
