"""Worker-side Langfuse observation for each email run (Tickets #295, #299).

Hermes' ``observability/langfuse`` plugin owns the agent timeline: it records one ``Hermes turn``
per run (LLM calls, tool calls) on a trace whose id is derived deterministically from the session
(``create_trace_id(seed=f"{session_id}::{task_id}")``; the ``/v1/runs`` API sets
``task_id = session_id``). Every email in a thread therefore lands on the same **thread trace**.

Hermes does not know *who sent the email*, *which persona* handled it, or whether the worker had to
send a failure reply, and a run that fails before any LLM call leaves no trace at all. This module
adds exactly one ``email-run`` span per inbound email to that same thread trace so the Langfuse
timeline shows the full email -> run -> reply sequence in one place, with:

* ``user.id`` = sender, ``session.id`` = canonical thread session, agent/status tags,
* the email body / reply recorded once (on the span, not repeated at trace level),
* ``ERROR`` level + status message when the run did not complete.

Spans are exported as OTLP/HTTP JSON to ``/api/public/otel/v1/traces`` with
``x-langfuse-ingestion-version: 4`` (Langfuse v4 native ingestion). The legacy
``/api/public/ingestion`` batch API is intentionally not used. No SDK dependency; never raises.
"""

from __future__ import annotations

import base64
import logging
import os
import secrets
import time
from typing import Any

import httpx
from brainsos_telemetry.tracing import resolve_active_backends

from ._otlp import (
    SCOPE_NAME as _SCOPE_NAME,
)
from ._otlp import (
    SERVICE_NAME as _SERVICE_NAME,
)
from ._otlp import (
    SPAN_KIND_INTERNAL as _SPAN_KIND_INTERNAL,
)
from ._otlp import (
    STATUS_ERROR as _STATUS_ERROR,
)
from ._otlp import (
    STATUS_UNSET as _STATUS_UNSET,
)
from ._otlp import (
    local_domain as _local_domain,
)
from ._otlp import (
    otlp_attr,
    post_otlp_json,
    thread_trace_id,
)
from ._otlp import (
    to_unix_nano as _to_unix_nano,
)
from ._otlp import (
    truncate_text as _truncate,
)

logger = logging.getLogger("brainsos_agent.langfuse")

_OTLP_TRACES_PATH = "/api/public/otel/v1/traces"
_INGESTION_VERSION_HEADER = "x-langfuse-ingestion-version"


def is_langfuse_enabled() -> bool:
    """Returns True when Langfuse is active via ``BRAINSOS_TELEMETRY_BACKEND`` and ``LANGFUSE_ENABLED``."""
    _, langfuse_active = resolve_active_backends()
    return langfuse_active


def langfuse_settings() -> tuple[str, str, str] | None:
    """Returns (base_url, public_key, secret_key) or None when Langfuse is disabled or not configured."""
    if not is_langfuse_enabled():
        return None
    public_key = os.getenv("LANGFUSE_PUBLIC_KEY", "").strip()
    secret_key = os.getenv("LANGFUSE_SECRET_KEY", "").strip()
    if not public_key or not secret_key or os.getenv("BRAINSOS_MAIL_TRACE_ENABLED", "true").lower() == "false":
        return None
    from brainsos_agent.adapters.hermes import resolve_runner_endpoint

    base_url = resolve_runner_endpoint(
        None,
        "BRAINSOS_LANGFUSE_URL",
        int(os.getenv("LANGFUSE_PORT", "3001")),
        ("brainsos-telemetry-langfuse-web", "brainsos-langfuse-web"),
        3000,
    )
    return base_url, public_key, secret_key


def _attr(key: str, value: Any) -> dict[str, Any] | None:
    """One OTLP KeyValue; ``None`` values are dropped, lists become string arrays."""
    return otlp_attr(key, value, encode_ints=False)


def build_email_run_otlp(
    *,
    session_id: str,
    agent_id: str,
    agent_name: str,
    sender: str,
    subject: str,
    run_id: str | None,
    status: str,
    input_text: str | None,
    output_text: str | None,
    error: str | None,
    usage: dict[str, Any] | None,
    started_at: float | None,
    ended_at: float | None,
) -> dict[str, Any]:
    """Builds the OTLP/JSON ``ExportTraceServiceRequest`` with one ``email-run`` span on the thread trace."""
    failed = status != "completed"
    end_ts = ended_at if ended_at is not None else time.time()
    start_ts = started_at if started_at is not None else end_ts
    clean_subj = (subject or "").strip()
    trace_name = f"brainsos: email: {clean_subj[:120]}" if clean_subj else f"brainsos: email: {agent_id}"
    local_domain = _local_domain()
    candidates = [
        # Trace-level attributes (names the root trace after the brainsOS event).
        _attr("langfuse.trace.name", trace_name),
        _attr("session.id", session_id),
        _attr("user.id", sender),
        _attr("langfuse.trace.tags", ["brainsos-mail", f"agent:{agent_id}", f"status:{status}"]),
        _attr("langfuse.trace.metadata.agent_id", agent_id),
        _attr("langfuse.trace.metadata.agent_name", agent_name),
        _attr("langfuse.trace.metadata.local_domain", local_domain),
        # Observation-level attributes (this email only).
        _attr("langfuse.observation.type", "span"),
        _attr("langfuse.observation.level", "ERROR" if failed else "DEFAULT"),
        _attr("langfuse.observation.status_message", _truncate(error) if failed else None),
        _attr("langfuse.observation.input", _truncate(input_text)),
        _attr("langfuse.observation.output", _truncate(output_text)),
        _attr("langfuse.observation.metadata.run_id", run_id),
        _attr("langfuse.observation.metadata.status", status),
        _attr("langfuse.observation.metadata.subject", subject),
        _attr("langfuse.observation.metadata.sender", sender),
        _attr("langfuse.observation.metadata.local_domain", local_domain),
        _attr("langfuse.observation.metadata.usage", usage or {}),
    ]
    span = {
        "traceId": thread_trace_id(session_id),
        "spanId": secrets.token_hex(8),
        "name": f"email-run {agent_id}",
        "kind": _SPAN_KIND_INTERNAL,
        "startTimeUnixNano": _to_unix_nano(start_ts),
        "endTimeUnixNano": _to_unix_nano(end_ts),
        "attributes": [a for a in candidates if a is not None],
        "status": (
            {"code": _STATUS_ERROR, "message": _truncate(error) or status} if failed else {"code": _STATUS_UNSET}
        ),
    }
    return {
        "resourceSpans": [
            {
                "resource": {
                    "attributes": [
                        a
                        for a in (
                            _attr("service.name", _SERVICE_NAME),
                            _attr("host.name", local_domain),
                        )
                        if a is not None
                    ]
                },
                "scopeSpans": [{"scope": {"name": _SCOPE_NAME}, "spans": [span]}],
            }
        ]
    }


async def record_mail_run_trace(http_client: httpx.AsyncClient | None = None, **kwargs: Any) -> bool:
    """Best-effort export of the ``email-run`` span to Langfuse via native OTel v4. Returns True on 2xx, never raises."""
    settings = langfuse_settings()
    if settings is None:
        return False
    base_url, public_key, secret_key = settings
    try:
        payload = build_email_run_otlp(**kwargs)
        token = base64.b64encode(f"{public_key}:{secret_key}".encode()).decode("ascii")
        headers = {
            "Authorization": f"Basic {token}",
            "Content-Type": "application/json",
            _INGESTION_VERSION_HEADER: "4",
        }
    except Exception as e:
        logger.warning("Failed to build email-run span for Langfuse: %s", e)
        return False
    return await post_otlp_json(
        f"{base_url}{_OTLP_TRACES_PATH}",
        payload,
        headers,
        http_client=http_client,
        logger=logger,
        backend_label="Langfuse",
        trust_env=True,
    )


build_mail_run_otlp_payload = build_email_run_otlp

__all__ = [
    "build_email_run_otlp",
    "build_mail_run_otlp_payload",
    "is_langfuse_enabled",
    "langfuse_settings",
    "record_mail_run_trace",
    "thread_trace_id",
]
