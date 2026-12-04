"""brainsOS Unified Asynchronous Agent Queue Worker Daemon.

Consumes inbound email tasks from SQLite WorkQueue with thread-partition
concurrency locking and routes them through the warm stateless Hermes runner
or deterministic auto-responder adapters.
Also hosts the high-performance non-blocking HTTP ingress receiver on port 8000
(POST /api/v1/mail/inbound) and provides zero-loss disk spool ingestion.
"""

from __future__ import annotations

import asyncio

try:
    import fcntl
except ImportError:  # pragma: no cover
    fcntl = None  # type: ignore
import hmac
import ipaddress
import logging
import os
import platform
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from aiohttp import web
from brainsos_mail.client import BrainsOSMailClient
from brainsos_mail.models import ParsedInboundEmail
from brainsos_mail.parser import parse_inbound_mime
from brainsos_queue import FIFOQueueWorker, Task, WorkQueue
from brainsos_telemetry.tracing import OTelTraceDispatcher

from brainsos_agent.adapters import get_runtime_adapter
from brainsos_agent.adapters.hermes import HermesMailAdapter, RunContext
from brainsos_agent.config import get_comms_dir, get_control_plane_dir, get_data_dir
from brainsos_agent.mail_runs import (
    RUN_UNREACHABLE,
    canonical_session_id,
    compose_reply_body,
    failure_email_body,
    reply_subject,
)
from brainsos_agent.models import AgentProfile, OutboundEmail

logger = logging.getLogger("brainsos_agent.worker")


def _load_runtime_dotenv() -> None:
    """Load .env when running the worker daemon entrypoint (never at import time)."""
    try:
        from dotenv import load_dotenv

        load_dotenv()
    except ImportError:
        pass


def _iface_ipv4(iface: str) -> str:
    try:
        res = subprocess.run(["ip", "-4", "addr", "show", iface], capture_output=True, text=True, timeout=2)
        if res.returncode == 0:
            for line in res.stdout.splitlines():
                line = line.strip()
                if line.startswith("inet "):
                    ip = line.split()[1].split("/")[0]
                    if ip:
                        return ip
    except Exception as err:
        logger.debug("Interface IP lookup failed for %s: %s", iface, err)
    return ""


def _normalize_host_candidate(host: str) -> str | None:
    """Strip whitespace and surrounding brackets; return None on empty, NUL, or wildcard."""
    candidate = host.strip()
    if not candidate or "\x00" in candidate or candidate in ("*", "0"):
        return None
    if candidate.startswith("[") and candidate.endswith("]"):
        candidate = candidate[1:-1].strip()
        if not candidate or candidate in ("*", "0"):
            return None
    return candidate


def _is_unspecified_host(host: str) -> bool:
    """Return True if *host* is empty or an unspecified/wildcard bind address."""
    # Defense against parser-differential bind-address bypasses:
    # Binding port 8000 to an unspecified wildcard address would expose the mail webhook
    # on public interfaces. Checking IDNA (catches full-width Unicode digits), NUL bytes,
    # ipaddress + ipv4_mapped (catches '::ffff:0.0.0.0'), and socket.inet_aton (catches
    # shorthand IPv4 like '0.0' or '0x0') blocks all wildcard equivalents.
    candidate = _normalize_host_candidate(host)
    if candidate is None:
        return True
    if not candidate.isascii():
        try:
            candidate = candidate.encode("idna").decode("ascii")
        except UnicodeError:
            return True
        candidate = _normalize_host_candidate(candidate)
        if candidate is None:
            return True
    try:
        ip = ipaddress.ip_address(candidate)
    except ValueError:
        try:
            packed = socket.inet_aton(candidate)
        except (OSError, ValueError):
            return False
        return ipaddress.IPv4Address(packed).is_unspecified
    mapped = getattr(ip, "ipv4_mapped", None)
    return ip.is_unspecified or (mapped is not None and mapped.is_unspecified)


def _normalize_bind_host(host: str) -> str:
    """Return a socket-bindable host string, stripping brackets from IPv6 literals."""
    candidate = host.strip()
    if candidate.startswith("[") and candidate.endswith("]"):
        inner = candidate[1:-1].strip()
        try:
            ipaddress.IPv6Address(inner)
            return inner
        except ValueError:
            pass
    return candidate


def _is_loopback_host(host: str) -> bool:
    """Return True if *host* canonically refers to a loopback address."""
    candidate = _normalize_bind_host(host)
    if not candidate:
        return False
    if not candidate.isascii():
        try:
            candidate = candidate.encode("idna").decode("ascii")
        except UnicodeError:
            return False
        candidate = _normalize_bind_host(candidate)
    if candidate.rstrip(".").lower() == "localhost":
        return True
    try:
        ip = ipaddress.ip_address(candidate)
    except ValueError:
        try:
            packed = socket.inet_aton(candidate)
        except (OSError, ValueError):
            return False
        return ipaddress.IPv4Address(packed).is_loopback
    mapped = getattr(ip, "ipv4_mapped", None)
    return ip.is_loopback or (mapped is not None and mapped.is_loopback)


def get_default_ingress_host() -> str:
    """Resolve the host IP address for the Mail Ingress HTTP receiver (port 8000).

    Binds strictly to the brainsos-mail-net bridge gateway (`br-mail`) or loopback, never 0.0.0.0.
    """
    env_host = (os.getenv("BRAINSOS_INGRESS_HOST") or "").strip()
    if env_host:
        if _is_unspecified_host(env_host):
            logger.error("Refusing wildcard BRAINSOS_INGRESS_HOST=%r; falling back to mail bridge gateway.", env_host)
        else:
            return env_host

    if platform.system() != "Linux":
        return "127.0.0.1"

    mail_bridge = (os.getenv("BRAINSOS_MAIL_BRIDGE") or "br-mail").strip() or "br-mail"
    ip = _iface_ipv4(mail_bridge)
    if ip:
        return ip

    docker0_ip = _iface_ipv4("docker0")
    if docker0_ip:
        return docker0_ip

    return "127.0.0.1"


class SingleInstanceLock:
    """Kernel-level file lock (fcntl.flock) ensuring a singleton daemon process.

    If another process holds the flock on lock_path, acquire() fails immediately
    with non-blocking semantics and identifies the active PID holding the lock.
    """

    def __init__(self, lock_path: str | Path) -> None:
        self.lock_path = Path(lock_path).resolve()
        self.file_handle: Any = None
        self._acquired = False

    def acquire(self) -> bool:
        """Attempts non-blocking exclusive lock acquisition. Returns True if acquired, False otherwise."""
        # Why kernel-level flock(LOCK_EX | LOCK_NB) instead of a plain PID file:
        # The OS kernel automatically releases the lock if the daemon crashes (even on SIGKILL),
        # preventing stale lockfiles, and LOCK_NB fails immediately instead of hanging.
        self.lock_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            self.file_handle = open(self.lock_path, "a+")
            if fcntl:
                fcntl.flock(self.file_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.file_handle.seek(0)
            self.file_handle.truncate()
            self.file_handle.write(f"{os.getpid()}\n")
            self.file_handle.flush()
            self._acquired = True
            return True
        except (BlockingIOError, OSError):
            existing_pid = "unknown"
            try:
                if self.lock_path.exists():
                    existing_pid = self.lock_path.read_text(encoding="utf-8").strip() or "unknown"
            except Exception:
                pass
            logger.error(
                "CRITICAL: Another instance of AgentQueueWorkerDaemon is already running (PID: %s, lockfile: %s). Exiting.",
                existing_pid,
                self.lock_path,
            )
            if self.file_handle:
                try:
                    self.file_handle.close()
                except Exception:
                    pass
                self.file_handle = None
            return False

    def release(self) -> None:
        """Releases the lock and removes the lockfile."""
        if not self._acquired:
            return
        if self.file_handle:
            try:
                if fcntl:
                    fcntl.flock(self.file_handle.fileno(), fcntl.LOCK_UN)
                self.file_handle.close()
            except Exception:
                pass
            self.file_handle = None
        try:
            if self.lock_path.exists():
                self.lock_path.unlink()
        except Exception:
            pass
        self._acquired = False

    def __enter__(self) -> SingleInstanceLock:
        if not self.acquire():
            sys.exit(1)
        return self

    def __exit__(self, exc_type: Any, exc_val: Any, exc_tb: Any) -> None:
        self.release()



class AgentQueueWorkerDaemon:
    """Daemon running FIFOQueueWorker hooked to dynamic runtime adapters and HTTP mail ingress."""

    def __init__(
        self,
        manifest_path: str | Path | None = None,
        queue_db_path: str | Path | None = None,
        concurrency: int = 1,
        ingress_host: str | None = None,
        ingress_port: int = 8000,
        spool_dir: str | Path | None = None,
        mail_webhook_secret: str | None = None,
    ) -> None:
        from brainsos_agent.config import resolve_manifest_path

        self.manifest_path = resolve_manifest_path(manifest_path)
        self.mail_webhook_secret = mail_webhook_secret
        self.queue_db_path = Path(queue_db_path) if queue_db_path else (get_data_dir() / "queue" / "tasks.db")
        self.concurrency = concurrency
        if ingress_host is None or _is_unspecified_host(ingress_host):
            if ingress_host and ingress_host.strip():
                logger.error("Refusing wildcard ingress_host=%r; binding to mail bridge gateway.", ingress_host)
            self.ingress_host = get_default_ingress_host()
        else:
            self.ingress_host = ingress_host.strip()
        self.ingress_port = ingress_port
        self.spool_dir = Path(spool_dir) if spool_dir else (get_comms_dir() / "spool")
        self.spool_dir.mkdir(parents=True, exist_ok=True)

        from brainsos_queue.backends.sqlite import SQLiteQueueBackend

        self.backend = SQLiteQueueBackend(db_path=str(self.queue_db_path))
        self.queue = WorkQueue("inbound_emails", backend=self.backend)
        self.worker: FIFOQueueWorker | None = None
        self._stop_event = asyncio.Event()
        self._http_runner: web.AppRunner | None = None
        self._processed_spool_files: set[str] = set()
        self._processed_message_ids: set[str] = set()

        if self.spool_dir.exists():
            for done_file in self.spool_dir.glob("*.done"):
                self._processed_spool_files.add(done_file.with_suffix(".eml").name)

    def load_profiles(self) -> list[AgentProfile]:
        """Loads agent profiles from manifest."""
        try:
            profiles = AgentProfile.from_manifest_yaml(self.manifest_path)
            return profiles if isinstance(profiles, list) else [profiles]
        except Exception as e:
            logger.error("Failed to load agent profiles from %s: %s", self.manifest_path, e)
            return []

    def find_profile_for_recipient(self, recipient: str, profiles: list[AgentProfile]) -> AgentProfile | None:
        """Finds matching active AgentProfile for recipient email address."""
        from email.utils import parseaddr

        _, clean_addr = parseaddr(recipient)
        clean_recip = (clean_addr or recipient).lower().strip()
        for p in profiles:
            p_email = p.email.lower()
            if (
                p_email == clean_recip
                or clean_recip.startswith(f"{p.id}@")
                or f"<{p_email}>" in recipient.lower()
                or f"{p.id}@" in recipient.lower()
            ):
                return p
        return None

    async def handle_inbound_http(self, request: web.Request) -> web.Response:
        """HTTP endpoint receiving streamed raw RFC 822 emails (POST /api/v1/mail/inbound)."""
        try:
            # Constant-time hmac.compare_digest prevents byte-by-byte timing attacks on
            # X-Mail-Webhook-Secret; normal '==' short-circuits on the first mismatched byte.
            expected_secret = (
                self.mail_webhook_secret
                if self.mail_webhook_secret is not None
                else os.getenv("MAIL_WEBHOOK_SECRET", "")
            ).strip()
            provided_secret = request.headers.get("X-Mail-Webhook-Secret", "").strip()
            if not expected_secret or not hmac.compare_digest(provided_secret, expected_secret):
                return web.Response(status=401, text="Unauthorized: invalid or missing X-Mail-Webhook-Secret")

            raw_mime = await request.read()
            if not raw_mime:
                return web.Response(status=400, text="Empty RFC 822 payload")

            # Parse MIME to extract thread_id, message_id, and recipient
            try:
                inbound_email = parse_inbound_mime(raw_mime)
                partition_key = inbound_email.thread_id
                recipient = inbound_email.recipient
                msg_id = inbound_email.message_id
            except Exception as pe:
                logger.warning("Failed to parse MIME headers for partition key: %s", pe)
                partition_key = "default"
                recipient = request.headers.get("X-Envelope-To", "unknown@brainsos.local")
                msg_id = None

            # Deduplication: check if message ID was already ingested recently
            if msg_id and msg_id in self._processed_message_ids:
                logger.info("Ignoring duplicate inbound email with Message-ID %s", msg_id)
                return web.json_response(
                    {
                        "status": "ignored",
                        "reason": "duplicate_message_id",
                        "message_id": msg_id,
                    }
                )

            # Strip any directory prefix via os.path.basename() and verify is_relative_to()
            # so untrusted X-Spool-Filename values cannot traverse outside spool_dir.
            raw_spool_filename = request.headers.get("X-Spool-Filename")
            spool_filename = os.path.basename(raw_spool_filename.replace("\\", "/")) if raw_spool_filename else ""
            if spool_filename and spool_filename not in (".", ".."):
                candidate_spool = (self.spool_dir / spool_filename).resolve()
                spool_root = self.spool_dir.resolve()
                if not candidate_spool.is_relative_to(spool_root):
                    return web.Response(status=400, text="Invalid X-Spool-Filename")
                self._processed_spool_files.add(spool_filename)
                if candidate_spool.exists():
                    spool_file = candidate_spool
                else:
                    spool_file = self.spool_dir / f"{time.time_ns()}.eml"
                    spool_file.write_bytes(raw_mime)
            else:
                spool_file = self.spool_dir / f"{time.time_ns()}.eml"
                spool_file.write_bytes(raw_mime)
            self._processed_spool_files.add(spool_file.name)

            if msg_id:
                self._processed_message_ids.add(msg_id)

            # Ignore non-agent deliveries (e.g. human user or system notifications)
            profiles = self.load_profiles()
            target_profile = self.find_profile_for_recipient(recipient, profiles)
            if not target_profile:
                logger.debug("Skipping inbound email for non-agent recipient '%s'", recipient)
                return web.json_response(
                    {
                        "status": "ignored",
                        "reason": "non_agent_recipient",
                        "recipient": recipient,
                    }
                )

            task = await self.queue.enqueue(
                payload={
                    "spool_path": str(spool_file),
                    "raw_mime": raw_mime.decode("utf-8", errors="replace"),
                    "recipient": recipient,
                    "message_id": msg_id,
                },
                partition_key=partition_key,
            )
            logger.info(
                "Ingested inbound email task %s for '%s' (%s, partition: %s)",
                task.id,
                target_profile.name,
                recipient,
                partition_key,
            )
            return web.json_response(
                {
                    "status": "enqueued",
                    "task_id": task.id,
                    "thread_id": partition_key,
                    "recipient": recipient,
                }
            )
        except Exception as e:
            logger.error("Ingress error processing inbound email: %s", e)
            return web.Response(status=500, text=f"Ingress error: {e}")

    async def handle_health(self, request: web.Request) -> web.Response:
        """Health check endpoint (GET /health/liveness)."""
        return web.json_response(
            {
                "status": "ok",
                "service": "brainsos-agent-worker",
                "queue": self.queue.name,
            }
        )

    async def _spool_scanner_loop(self) -> None:
        """Background fallback scanner ingesting spooled .eml files not received via HTTP."""
        while not self._stop_event.is_set():
            try:
                if self.spool_dir.exists():
                    for eml_file in sorted(self.spool_dir.glob("*.eml")):
                        if eml_file.name in self._processed_spool_files:
                            continue
                        done_marker = eml_file.with_suffix(".done")
                        if done_marker.exists():
                            self._processed_spool_files.add(eml_file.name)
                            continue

                        try:
                            raw_mime = eml_file.read_bytes()
                            inbound = parse_inbound_mime(raw_mime)
                            partition_key = inbound.thread_id
                            recipient = inbound.recipient
                            msg_id = inbound.message_id
                        except Exception as parse_err:
                            logger.warning("Spool scanner parse error on %s: %s", eml_file, parse_err)
                            partition_key = "default"
                            recipient = "unknown@brainsos.local"
                            msg_id = None

                        # Deduplication check against recently processed HTTP or scanner messages
                        if msg_id and msg_id in self._processed_message_ids:
                            self._processed_spool_files.add(eml_file.name)
                            try:
                                eml_file.with_suffix(".done").touch()
                            except OSError as touch_err:
                                logger.debug("Could not write .done marker for %s: %s", eml_file, touch_err)
                            continue

                        profiles = self.load_profiles()
                        if not self.find_profile_for_recipient(recipient, profiles):
                            self._processed_spool_files.add(eml_file.name)
                            continue

                        if msg_id:
                            self._processed_message_ids.add(msg_id)

                        task = await self.queue.enqueue(
                            payload={
                                "spool_path": str(eml_file),
                                "recipient": recipient,
                                "message_id": msg_id,
                            },
                            partition_key=partition_key,
                        )
                        self._processed_spool_files.add(eml_file.name)
                        logger.info("Spool scanner enqueued pending email %s as task %s", eml_file.name, task.id)
            except Exception as e:
                logger.error("Error in spool scanner loop: %s", e)

            try:
                await asyncio.wait_for(self._stop_event.wait(), timeout=2.0)
            except asyncio.TimeoutError:
                pass

    async def handle_task(self, task: Task) -> None:
        """Processes a single dequeued email task: one email -> one agent run -> one reply."""
        payload: dict[str, Any] = task.payload if isinstance(task.payload, dict) else {}
        raw_mime: bytes = b""
        spool_file: Path | None = Path(payload["spool_path"]) if payload.get("spool_path") else None

        # 1. Extract raw MIME bytes from payload or spool file path
        if "raw_mime" in payload:
            raw = payload["raw_mime"]
            raw_mime = raw.encode("utf-8") if isinstance(raw, str) else bytes(raw)
        elif "spool_path" in payload:
            assert spool_file is not None
            if spool_file.exists():
                raw_mime = spool_file.read_bytes()
            else:
                raise FileNotFoundError(f"Spool file not found: {spool_file}")
        elif "body" in payload and "sender" in payload:
            # Synthetic task fallback
            from email.message import EmailMessage

            em = EmailMessage()
            em["From"] = payload.get("sender", "unknown@brainsos.local")
            em["To"] = payload.get("recipient", "agent@brainsos.local")
            em["Subject"] = payload.get("subject", "Task Notification")
            em["Message-ID"] = payload.get("message_id", f"<{task.id}@brainsos.local>")
            em.set_content(payload.get("body", ""))
            raw_mime = em.as_bytes()
        else:
            raise ValueError(f"Task payload missing raw_mime or spool_path: {payload.keys()}")

        # 2. Parse MIME structure
        inbound_email = parse_inbound_mime(raw_mime)

        # 3. Resolve target AgentProfile from manifest
        profiles = self.load_profiles()
        profile = self.find_profile_for_recipient(inbound_email.recipient, profiles)
        if not profile:
            logger.info("Ignoring task for non-agent recipient '%s'", inbound_email.recipient)
            self._mark_spool_done(spool_file)
            return

        logger.info(
            "Processing email thread '%s' for agent '%s' (%s)",
            inbound_email.thread_id,
            profile.name,
            profile.email,
        )

        # 4. Resend a reply that was produced before a crash/SMTP failure (never re-run the agent).
        pending = payload.get("pending_reply")
        if isinstance(pending, dict):
            outbound = OutboundEmail(**pending)
            logger.info("Resending checkpointed reply for thread '%s'", inbound_email.thread_id)
        else:
            outbound = await self._run_agent(task, payload, inbound_email, profile)
            payload["pending_reply"] = outbound.model_dump(mode="json")
            await self.queue.update_task(task)

        # 5. Exactly one reply (result or failure email) via SMTP & IMAP Sent folder
        self._send_reply(profile, inbound_email, outbound)
        logger.info(
            "Completed email run for thread '%s' (status=%s) - replied to '%s'",
            inbound_email.thread_id,
            outbound.metadata.get("run_status", "completed"),
            outbound.to,
        )
        if not payload.get("trace_recorded"):
            await self._record_trace(profile, inbound_email, outbound)
            payload["trace_recorded"] = True

        self._mark_spool_done(spool_file)
        if payload.get("message_id"):
            self._processed_message_ids.add(payload["message_id"])

    async def _run_agent(
        self,
        task: Task,
        payload: dict[str, Any],
        inbound_email: ParsedInboundEmail,
        profile: AgentProfile,
    ) -> OutboundEmail:
        """Dispatches through the runtime adapter.

        Infrastructure exceptions propagate so the queue retries; on the final attempt a plain
        failure email is sent and the spool file is marked done before the task dead-letters.
        """
        adapter = get_runtime_adapter(profile.runtime)
        try:
            if isinstance(adapter, HermesMailAdapter):

                async def _checkpoint(run_id: str, submitted_at: float) -> None:
                    payload["hermes_run_id"] = run_id
                    payload["hermes_run_submitted_at"] = submitted_at
                    await self.queue.update_task(task)

                ctx = RunContext(
                    run_id=payload.get("hermes_run_id"),
                    submitted_at=payload.get("hermes_run_submitted_at"),
                    on_run_submitted=_checkpoint,
                )
                return await adapter.process_message(inbound_email, profile, run_context=ctx)
            return await adapter.process_message(inbound_email, profile)
        except Exception as e:
            final_attempt = task.retries + 1 >= task.max_retries
            if not final_attempt:
                raise
            logger.error("Email run for thread '%s' failed on final attempt: %s", inbound_email.thread_id, e)
            clean_subj = reply_subject(inbound_email.subject)
            fail_text = failure_email_body(RUN_UNREACHABLE, agent_name=profile.name, reference=task.id)
            plain_body, html_body = compose_reply_body(fail_text, inbound_email)
            failure = OutboundEmail(
                to=inbound_email.sender,
                subject=clean_subj,
                body=plain_body,
                html_body=html_body,
                thread_id=inbound_email.thread_id,
                in_reply_to=inbound_email.message_id,
                references=inbound_email.message_id,
                metadata={
                    "agent_id": profile.id,
                    "session_id": canonical_session_id(profile.id or profile.name, inbound_email.thread_id),
                    "run_id": payload.get("hermes_run_id"),
                    "run_status": RUN_UNREACHABLE,
                    "run_error": str(e),
                    "input": inbound_email.clean_body,
                },
            )
            try:
                self._send_reply(profile, inbound_email, failure)
                await self._record_trace(profile, inbound_email, failure)
            except Exception as send_err:  # pragma: no cover - best effort
                logger.error("Could not send failure email for thread '%s': %s", inbound_email.thread_id, send_err)
            spool = Path(payload["spool_path"]) if payload.get("spool_path") else None
            self._mark_spool_done(spool)
            raise

    def _mark_spool_done(self, spool_file: Path | None) -> None:
        """Marks an email as finished so the spool scanner never replays it.

        The queue DB is the authoritative replay ledger (``_load_known_tasks`` seeds the dedup
        sets from it on startup). The ``.done`` marker is best-effort: the spool directory is
        owned by the mail container and is usually not writable by the host worker.
        """
        if not spool_file:
            return
        self._processed_spool_files.add(spool_file.name)
        try:
            if spool_file.exists():
                spool_file.with_suffix(".done").touch()
        except PermissionError:
            logger.debug("Spool dir not writable for %s; relying on queue DB as replay ledger", spool_file)
        except Exception as e:
            logger.warning("Could not write .done marker for %s: %s", spool_file, e)

    async def _record_trace(
        self, profile: AgentProfile, inbound_email: ParsedInboundEmail, outbound: OutboundEmail
    ) -> None:
        meta = outbound.metadata or {}
        status = meta.get("run_status", "completed")
        trace_kwargs = {
            "session_id": meta.get("session_id")
            or canonical_session_id(profile.id or profile.name, inbound_email.thread_id),
            "agent_id": profile.id or profile.name,
            "agent_name": profile.name,
            "sender": inbound_email.sender,
            "subject": inbound_email.subject,
            "run_id": meta.get("run_id"),
            "status": status,
            "input_text": meta.get("input") or inbound_email.clean_body,
            "output_text": outbound.body,
            "error": meta.get("run_error"),
            "usage": meta.get("usage"),
            "started_at": meta.get("started_at"),
            "ended_at": meta.get("ended_at"),
        }
        await OTelTraceDispatcher.from_env().record_workflow_run(**trace_kwargs)

    def _send_reply(self, profile: AgentProfile, inbound_email: ParsedInboundEmail, outbound: OutboundEmail) -> None:
        """Dual-dispatches a reply via SMTP & IMAP Sent folder from the agent's identity."""
        client = BrainsOSMailClient.from_env()
        # Set agent identity for sender
        client.username = profile.email
        # Resolve password for specific agent from environment
        agent_pass = (os.getenv(f"{profile.id.upper()}_MAIL_PASSWORD") if profile.id else None) or os.getenv(
            "AGENT_MAIL_PASSWORD"
        )
        if agent_pass:
            client.password = agent_pass

        # Select the From: domain to match the destination: internal recipients
        # (*.local / localhost / local.brainsos.ai) stay on the appliance's local domain,
        # while external recipients use the public SES-verified domain so SPF/DKIM pass.
        sender_email = profile.email
        to_domain = outbound.to.split("@")[-1].lower() if "@" in outbound.to else ""
        local_domain_env = os.getenv("BRAINSOS_LOCAL_DOMAIN", "").strip().lower()
        is_internal_dest = (
            to_domain.endswith(".local")
            or to_domain == "localhost"
            or "local.brainsos.ai" in to_domain
            or to_domain == "brainsos.local"
            or (bool(local_domain_env) and to_domain == local_domain_env)
            or to_domain == os.getenv("BRAINSOS_DOMAIN", "").lower()
            or to_domain == os.getenv("BRAINSOS_MAIL_DOMAIN", "").lower()
        )
        is_external_dest = not is_internal_dest

        if "dgx.local.brainsos.ai" in to_domain or (
            os.getenv("BRAINSOS_DOMAIN") and "dgx.local.brainsos.ai" in os.getenv("BRAINSOS_DOMAIN", "")
        ):
            sender_email = f"{profile.id}@dgx.local.brainsos.ai"
        elif is_internal_dest and to_domain and to_domain in (
            local_domain_env,
            os.getenv("BRAINSOS_DOMAIN", "").lower(),
            os.getenv("BRAINSOS_MAIL_DOMAIN", "").lower(),
        ):
            sender_email = f"{profile.id}@{to_domain}"
        elif is_internal_dest and local_domain_env:
            sender_email = f"{profile.id}@{local_domain_env}"
        elif is_external_dest:
            configured_public_domain = (
                os.getenv("BRAINSOS_EMAIL_DOMAIN", "").split(",")[0].strip()
                or os.getenv("BRAINSOS_EXTERNAL_EMAIL_DOMAIN", "").split(",")[0].strip()
                or (f"{os.getenv('BRAINSOS_STAGE')}.public.brainsos.ai" if os.getenv("BRAINSOS_STAGE") else None)
            )
            if configured_public_domain and not configured_public_domain.endswith(".example.com"):
                sender_email = f"{profile.id}@{configured_public_domain}"
            elif inbound_email and "@" in inbound_email.recipient:
                inbound_dom = inbound_email.recipient.split("@")[-1].strip().lower()
                if not inbound_dom.endswith(".local") and not inbound_dom.startswith("local."):
                    sender_email = f"{profile.id}@{inbound_dom}"

        client.send_mail(
            to=outbound.to,
            subject=outbound.subject,
            body=outbound.body,
            html_body=outbound.html_body,
            from_addr=sender_email,
            in_reply_to=outbound.in_reply_to,
            references=outbound.references,
            sync_imap=True,
        )

    async def _load_known_tasks(self) -> None:
        """Seeds dedup sets from the queue DB so a restart never re-enqueues known emails."""
        try:
            tasks = await self.queue.list_tasks()
        except Exception as e:
            logger.warning("Could not load existing tasks for spool dedup: %s", e)
            return
        for t in tasks:
            p = t.payload if isinstance(t.payload, dict) else {}
            if p.get("message_id"):
                self._processed_message_ids.add(p["message_id"])
            if p.get("spool_path"):
                self._processed_spool_files.add(Path(p["spool_path"]).name)
        if tasks:
            logger.info("Loaded %d known tasks from queue DB for spool dedup", len(tasks))

    async def run(self) -> None:
        """Starts the queue worker loop and HTTP ingress server."""
        await self._load_known_tasks()
        self.worker = FIFOQueueWorker(
            queue=self.queue,
            handler=self.handle_task,
            concurrency=self.concurrency,
            poll_interval=0.5,
            backoff_base=float(os.getenv("BRAINSOS_QUEUE_RETRY_BACKOFF_SEC", "20")),
        )
        self.worker.start()
        logger.info("AgentQueueWorkerDaemon started on queue '%s'", self.queue.name)

        # Start HTTP Ingress Server
        app = web.Application()
        app.router.add_post("/api/v1/mail/inbound", self.handle_inbound_http)
        app.router.add_get("/health/liveness", self.handle_health)
        self._http_runner = web.AppRunner(app)
        await self._http_runner.setup()
        bind_host = _normalize_bind_host(self.ingress_host)
        site = web.TCPSite(self._http_runner, host=bind_host, port=self.ingress_port)
        await site.start()
        if not _is_loopback_host(bind_host):
            loopback_site = web.TCPSite(self._http_runner, host="127.0.0.1", port=self.ingress_port)
            await loopback_site.start()
        logger.info(
            "Mail Ingress HTTP endpoint listening on http://%s:%d/api/v1/mail/inbound",
            self.ingress_host,
            self.ingress_port,
        )

        # Start spool scanner loop
        scanner_task = asyncio.create_task(self._spool_scanner_loop())

        await self._stop_event.wait()

        # Shutdown gracefully
        scanner_task.cancel()
        try:
            await scanner_task
        except asyncio.CancelledError:
            pass

        if self._http_runner:
            await self._http_runner.cleanup()
        await self.worker.stop(drain=True)
        logger.info("AgentQueueWorkerDaemon stopped cleanly.")

    def stop(self) -> None:
        """Signals daemon to stop."""
        self._stop_event.set()


async def main() -> None:
    _load_runtime_dotenv()
    logging.basicConfig(
        level=os.getenv("LOG_LEVEL", "INFO"),
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    manifest = os.getenv("BRAINSOS_AGENTS_MANIFEST")
    db_path = os.getenv("BRAINSOS_QUEUE_DB", str(get_data_dir() / "queue" / "tasks.db"))
    concurrency = int(os.getenv("BRAINSOS_QUEUE_CONCURRENCY", "1"))
    ingress_host = get_default_ingress_host()
    ingress_port = int(os.getenv("BRAINSOS_INGRESS_PORT", "8000"))
    spool_dir = os.getenv("BRAINSOS_SPOOL_DIR", str(get_comms_dir() / "spool"))
    lock_path = os.getenv("BRAINSOS_QUEUE_LOCK_FILE", str(get_control_plane_dir() / "queue_worker.lock"))

    lock = SingleInstanceLock(lock_path)
    if not lock.acquire():
        sys.exit(1)

    daemon = AgentQueueWorkerDaemon(
        manifest_path=manifest,
        queue_db_path=db_path,
        concurrency=concurrency,
        ingress_host=ingress_host,
        ingress_port=ingress_port,
        spool_dir=spool_dir,
    )

    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, daemon.stop)
        except NotImplementedError:
            pass

    try:
        await daemon.run()
    finally:
        lock.release()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
    except SystemExit as exc:
        sys.exit(exc.code)

