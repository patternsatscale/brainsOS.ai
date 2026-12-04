"""Shared internal OTLP/HTTP JSON helpers for worker-side Langfuse and Lens traces."""

from __future__ import annotations

import json
import logging
import os
import time
from typing import Any

import httpx
from brainsos_telemetry.tracing import deterministic_trace_id

MAX_TEXT = 8000
SCOPE_NAME = "brainsos-agent"
SERVICE_NAME = "brainsos-agent-worker"

# OTLP enums (opentelemetry-proto): SpanKind INTERNAL = 1; StatusCode UNSET = 0, ERROR = 2.
SPAN_KIND_INTERNAL = 1
STATUS_UNSET = 0
STATUS_ERROR = 2

thread_trace_id = deterministic_trace_id


def truncate_text(value: str | None) -> str | None:
    """Truncate long trace fields so oversized email payloads stay within OTLP span limits."""
    if value is None:
        return None
    return value if len(value) <= MAX_TEXT else value[:MAX_TEXT] + "…[truncated]"


def to_unix_nano(ts: float | None) -> str:
    """Convert Unix epoch seconds to the string-encoded nanosecond timestamp OTLP JSON expects."""
    ts = ts if ts is not None else time.time()
    return str(int(ts * 1_000_000_000))


def otlp_attr(key: str, value: Any, *, encode_ints: bool = True) -> dict[str, Any] | None:
    """Build one OTLP KeyValue attribute; drops None values.

    `encode_ints=True` emits `{"intValue": str(value)}` (for Lens GenAI attributes),
    while `encode_ints=False` serializes integers via JSON `stringValue` (for Langfuse v4).
    """
    if value is None:
        return None
    if isinstance(value, bool):
        return {"key": key, "value": {"boolValue": value}}
    if encode_ints and isinstance(value, int):
        return {"key": key, "value": {"intValue": str(value)}}
    if isinstance(value, (list, tuple)):
        return {"key": key, "value": {"arrayValue": {"values": [{"stringValue": str(v)} for v in value]}}}
    if not isinstance(value, str):
        value = json.dumps(value, default=str)
    return {"key": key, "value": {"stringValue": value}}


def local_domain() -> str:
    """Return the configured local mail/appliance domain for span resource & metadata tags."""
    return (
        os.getenv("BRAINSOS_LOCAL_DOMAIN")
        or os.getenv("BRAINSOS_MAIL_DOMAIN")
        or os.getenv("BRAINSOS_DOMAIN")
        or "brainsos.local"
    ).strip()


async def post_otlp_json(
    url: str,
    payload: dict[str, Any],
    headers: dict[str, str],
    *,
    http_client: httpx.AsyncClient | None,
    logger: logging.Logger,
    backend_label: str,
    trust_env: bool = True,
) -> bool:
    """Best-effort POST of an OTLP JSON ExportTraceServiceRequest. Returns True on 2xx, never raises."""
    try:
        client = http_client or httpx.AsyncClient(trust_env=trust_env)
        try:
            resp = await client.post(url, json=payload, headers=headers, timeout=10.0)
        finally:
            if http_client is None:
                await client.aclose()
        if 200 <= resp.status_code < 300:
            return True
        logger.warning("%s OTLP export returned HTTP %s: %s", backend_label, resp.status_code, resp.text[:200])
    except Exception as e:
        logger.warning("Failed to record email-run span in %s: %s", backend_label, e)
    return False
