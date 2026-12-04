#!/usr/bin/env python3
"""Pure-stdlib headless Chromium CDP verification helper for brainsOS Tier 3 E2E.

Zero external pip/npm dependencies: communicates directly with Chrome DevTools
Protocol over HTTP + RFC 6455 WebSocket on 127.0.0.1.

Pure evaluation functions are exposed at module top-level with zero import-time
side effects so offline pytest suites can validate every invariant directly.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import http.client
import io
import json
import math
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from collections.abc import Iterable, Mapping, Sequence
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

DEFAULT_BENIGN_404_PATTERNS: tuple[str, ...] = (
    "/favicon.ico",
    "/ui/sw.js",
    "/ui/sw-first-time.js",
    "/ui/sw",
)

CONNECTION_ERROR_MARKERS: tuple[str, ...] = (
    "ERR_CONNECTION_REFUSED",
    "ERR_CONNECTION_RESET",
    "ERR_CONNECTION_ABORTED",
    "ERR_TIMED_OUT",
    "ERR_NAME_NOT_RESOLVED",
    "ERR_FAILED",
    "ERR_SSL_PROTOCOL_ERROR",
)

FRAME_ERROR_TEXT_MARKERS: tuple[str, ...] = (
    "refused to connect",
    "ERR_CONNECTION_REFUSED",
    "This site can't be reached",
    "502 Bad Gateway",
    "503 Service",
)

UNSETTLED_AUTH_PATH_PREFIXES: tuple[str, ...] = (
    "/if/flow/",
    "/flows/-/",
    "/sso/key/generate",
    "/auth/sign-in",
    "/application/o/authorize/",
)


def _is_executable_file(path_str: str) -> str | None:
    """Return expanded string path if path_str points to an executable file, else None."""
    cand = path_str.strip()
    if not cand:
        return None
    p = Path(cand).expanduser()
    if p.is_file() and os.access(p, os.X_OK):
        return str(p)
    return None


def find_chromium_binary(explicit_path: str | None = None) -> str | None:
    """Discover a local Chrome/Chromium binary without invoking Playwright."""
    if explicit_path is not None:
        return _is_executable_file(explicit_path)

    env_bin = _is_executable_file(os.environ.get("BRAINSOS_CHROMIUM_BIN", ""))
    if env_bin:
        return env_bin

    for name in ("google-chrome", "chromium", "chromium-browser", "chrome"):
        found = shutil.which(name)
        if found:
            return found

    pw_root = Path.home() / ".cache" / "ms-playwright"
    if pw_root.is_dir():
        for pattern in (
            "chromium-*/chrome-linux/chrome",
            "chromium_headless_shell-*/chrome-linux/headless_shell",
        ):
            for match in sorted(pw_root.glob(pattern), reverse=True):
                exe = _is_executable_file(str(match))
                if exe:
                    return exe
    return None


def filter_persistent_cookies(
    cookies: Sequence[Mapping[str, Any]],
    now_epoch: float | None = None,
    *,
    now: float | None = None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Split CDP cookies into (persistent_cookies, dropped_session_or_expired).

    Why: Simulating a browser restart drops session-only (`session=True`) and
    expired (`expires <= 0` or `<= now`) cookies so we verify Authentik's
    `session_duration: "days=7"` (C5) keeps users signed in across restarts.
    """
    effective_now = now_epoch if now_epoch is not None else now
    persistent: list[dict[str, Any]] = []
    dropped: list[dict[str, Any]] = []
    for raw in cookies:
        cookie = dict(raw)
        is_session = cookie.get("session") is True
        expires = cookie.get("expires")
        if is_session or expires is None:
            dropped.append(cookie)
            continue
        try:
            exp_val = float(expires)
        except (TypeError, ValueError):
            dropped.append(cookie)
            continue
        if exp_val <= 0:
            dropped.append(cookie)
            continue
        if effective_now is not None and exp_val <= effective_now:
            dropped.append(cookie)
            continue
        persistent.append(cookie)
    return persistent, dropped


def has_persistent_auth_cookie(persistent_cookies: Sequence[Mapping[str, Any]]) -> bool:
    """Return True if at least one retained persistent cookie is an auth/session cookie."""
    for cookie in persistent_cookies:
        name = str(cookie.get("name", "")).lower()
        val = str(cookie.get("value", ""))
        if not val:
            continue
        if "authentik" in name or "session" in name or "_oauth2_proxy" in name:
            return True
    return False


def _matches_benign_404(url: str, patterns: Iterable[str]) -> bool:
    path = urlparse(url).path or url
    return any(path == pat or path.endswith(pat) or pat in path for pat in patterns)


def inspect_network_events(
    responses: Sequence[Mapping[str, Any]],
    failures: Sequence[Mapping[str, Any]],
    allow_404_patterns: Iterable[str] = DEFAULT_BENIGN_404_PATTERNS,
) -> dict[str, Any]:
    """Classify CDP Network.responseReceived & Network.loadingFailed events."""
    patterns = tuple(allow_404_patterns)
    connection_errors: list[dict[str, Any]] = []
    unexpected_403_500: list[dict[str, Any]] = []
    auth_redirects: list[dict[str, Any]] = []
    benign_404s: list[dict[str, Any]] = []
    unexpected_404s: list[dict[str, Any]] = []

    for fail in failures:
        err_text = str(fail.get("errorText", ""))
        canceled = bool(fail.get("canceled", False))
        has_conn_marker = any(marker in err_text for marker in CONNECTION_ERROR_MARKERS)
        if has_conn_marker or not canceled:
            connection_errors.append(
                {
                    "url": str(fail.get("url", "")),
                    "errorText": err_text,
                    "canceled": canceled,
                    "type": str(fail.get("type", "")),
                }
            )

    for resp in responses:
        url = str(resp.get("url", ""))
        try:
            status = int(resp.get("status", 0))
        except (TypeError, ValueError):
            status = 0
        entry = {
            "url": url,
            "status": status,
            "resourceType": str(resp.get("resourceType", "")),
            "mimeType": str(resp.get("mimeType", "")),
        }
        if status == 403 or 500 <= status < 600:
            unexpected_403_500.append(entry)
        elif status in (301, 302, 303, 307, 308):
            auth_redirects.append(entry)
        elif status == 404:
            if _matches_benign_404(url, patterns):
                benign_404s.append(entry)
            else:
                unexpected_404s.append(entry)

    ok = len(connection_errors) == 0 and len(unexpected_403_500) == 0
    return {
        "ok": ok,
        "connection_errors": connection_errors,
        "unexpected_403_500": unexpected_403_500,
        "auth_redirects": auth_redirects,
        "benign_404s": benign_404s,
        "unexpected_404s": unexpected_404s,
        "response_count": len(responses),
        "failure_count": len(failures),
    }


def evaluate_network_events(
    responses: Sequence[Mapping[str, Any]],
    failures: Sequence[Mapping[str, Any]],
    allow_404_patterns: Iterable[str] = DEFAULT_BENIGN_404_PATTERNS,
) -> dict[str, Any]:
    """Alias for inspect_network_events."""
    return inspect_network_events(responses, failures, allow_404_patterns=allow_404_patterns)


def _collect_frame_route_reasons(
    url: str,
    frame: Mapping[str, Any],
    expected_path_prefixes: Sequence[str] | None,
    expected_query_substr: str | None,
) -> list[str]:
    """Check parsed URL path/query and rendered error markers for a single iframe snapshot."""
    reasons: list[str] = []
    parsed = urlparse(url)
    u_path = parsed.path or ""
    u_query = parsed.query or ""
    if any(u_path.startswith(pfx) or pfx in u_path for pfx in UNSETTLED_AUTH_PATH_PREFIXES):
        reasons.append(f"landed on auth/SSO route: {url}")

    prefixes = (
        expected_path_prefixes
        if expected_path_prefixes is not None
        else frame.get("expected_path_prefixes")
    )
    if prefixes and not any(u_path.startswith(pfx) for pfx in prefixes):
        reasons.append(
            f"url path {u_path!r} did not match expected prefixes {list(prefixes)!r}"
        )

    q_substr = (
        expected_query_substr
        if expected_query_substr is not None
        else frame.get("expected_query_substr")
    )
    if q_substr and q_substr not in u_query:
        reasons.append(f"url query {u_query!r} missing expected {q_substr!r}")

    lowered_body = str(frame.get("body_text", "")).lower()
    for marker in FRAME_ERROR_TEXT_MARKERS:
        if marker.lower() in lowered_body:
            reasons.append(f"error text marker: {marker}")
    return reasons


def _safe_retry_count(raw: Any) -> int:
    """Coerce a frame retryCount value to int, defaulting to 0 on None/non-numeric."""
    if isinstance(raw, bool):
        return 0
    try:
        return int(raw)
    except (TypeError, ValueError, OverflowError):
        return 0


def _evaluate_single_frame(
    frame: Mapping[str, Any],
    expected_path_prefixes: Sequence[str] | None = None,
    expected_query_substr: str | None = None,
) -> dict[str, Any] | None:
    """Validate one Portal iframe snapshot and return an error record if invalid.

    Why: An HTTP 200 inside an iframe can still represent a broken tab (e.g., an
    Authentik `/if/flow/` redirect, `/sso/key/generate`, or ViewportFrame
    exhausting its 8 `chrome-error://` retries). Checking path prefixes, query
    params (catching Caddy `@proxy_ui_defaults` stripping `?page=lens`), and
    rendered body markers together catches silent UI failures.
    """
    url = str(frame.get("url", ""))
    unreachable_url = str(frame.get("unreachable_url", ""))
    retry_count = _safe_retry_count(frame.get("retry_count", 0))

    reasons: list[str] = []
    if url.startswith("chrome-error://") or bool(unreachable_url):
        reasons.append("chrome-error or unreachable_url")
    if url in ("", "about:blank"):
        reasons.append(f"unsettled frame url: {url!r}")
    if frame.get("reached_target") is False:
        reasons.append("timed out before reaching expected target")
    if retry_count >= 8:
        reasons.append(f"exhausted ViewportFrame retries ({retry_count})")

    reasons.extend(
        _collect_frame_route_reasons(
            url, frame, expected_path_prefixes, expected_query_substr
        )
    )

    if not reasons:
        return None
    return {
        "tab_id": str(frame.get("tab_id", "")),
        "iframe_name": str(frame.get("iframe_name", "")),
        "url": url,
        "unreachable_url": unreachable_url,
        "retry_count": retry_count,
        "reasons": reasons,
    }


def inspect_frame_states(
    frames: Sequence[Mapping[str, Any]],
    expected_path_prefixes: Sequence[str] | None = None,
    expected_query_substr: str | None = None,
) -> dict[str, Any]:
    """Inspect collected Portal iframe snapshots for errors, auth redirects, or missed targets."""
    error_frames: list[dict[str, Any]] = []
    for frame in frames:
        err = _evaluate_single_frame(
            frame,
            expected_path_prefixes=expected_path_prefixes,
            expected_query_substr=expected_query_substr,
        )
        if err is not None:
            error_frames.append(err)

    return {
        "ok": len(error_frames) == 0,
        "error_frames": error_frames,
        "frame_count": len(frames),
    }


def evaluate_tab_result(
    frame: Mapping[str, Any],
    responses: Sequence[Mapping[str, Any]],
    failures: Sequence[Mapping[str, Any]],
    expected_path_prefixes: Sequence[str] | None = None,
    expected_query_substr: str | None = None,
) -> dict[str, Any]:
    """Combined per-tab evaluator for frame state + network events."""
    frame_res = inspect_frame_states(
        [frame],
        expected_path_prefixes=expected_path_prefixes,
        expected_query_substr=expected_query_substr,
    )
    net_res = inspect_network_events(responses, failures)
    return {
        "ok": bool(frame_res["ok"] and net_res["ok"]),
        "frame": frame_res,
        "network": net_res,
    }


def parse_css_rgb(color_str: str | None) -> tuple[int, int, int, float] | None:
    """Parse rgb/rgba/#rrggbb/#rgb into (r, g, b, alpha), or None if transparent/empty."""
    if not color_str:
        return None
    raw = color_str.strip().lower()
    if raw in ("", "transparent", "none", "inherit", "initial"):
        return None

    m_rgba = re.fullmatch(
        r"rgba?\(\s*([0-9]{1,3})\s*[,\s]\s*([0-9]{1,3})\s*[,\s]\s*([0-9]{1,3})"
        r"(?:\s*[,/]\s*([0-9]*\.?[0-9]+%?))?\s*\)",
        raw,
    )
    if m_rgba:
        r = min(255, int(m_rgba.group(1)))
        g = min(255, int(m_rgba.group(2)))
        b = min(255, int(m_rgba.group(3)))
        alpha_raw = m_rgba.group(4)
        if alpha_raw is None:
            alpha = 1.0
        elif alpha_raw.endswith("%"):
            alpha = float(alpha_raw[:-1]) / 100.0
        else:
            alpha = float(alpha_raw)
        if alpha <= 0.0:
            return None
        return (r, g, b, alpha)

    if raw.startswith("#"):
        hex_part = raw[1:]
        if len(hex_part) == 3 and all(c in "0123456789abcdef" for c in hex_part):
            r = int(hex_part[0] * 2, 16)
            g = int(hex_part[1] * 2, 16)
            b = int(hex_part[2] * 2, 16)
            return (r, g, b, 1.0)
        if len(hex_part) == 6 and all(c in "0123456789abcdef" for c in hex_part):
            r = int(hex_part[0:2], 16)
            g = int(hex_part[2:4], 16)
            b = int(hex_part[4:6], 16)
            return (r, g, b, 1.0)

    return None


def relative_luminance(rgb: Sequence[int | float]) -> float:
    """Compute WCAG 2.x relative luminance in [0.0, 1.0] for an (r, g, b[, a]) tuple."""

    def _lin(channel: float) -> float:
        srgb = max(0.0, min(255.0, float(channel))) / 255.0
        if srgb <= 0.03928:
            return srgb / 12.92
        return ((srgb + 0.055) / 1.055) ** 2.4

    r, g, b = _lin(rgb[0]), _lin(rgb[1]), _lin(rgb[2])
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def evaluate_openbao_dark_theme(
    inspection: Mapping[str, Any],
    max_luminance: float = 0.15,
) -> dict[str, Any]:
    """Validate OpenBao Obsidian dark theme CSS, stylesheet link, luminance, and non-inversion.

    Why: Checking both WCAG relative luminance (<= 0.15) and the absence of CSS
    `filter: invert(...)` guarantees OpenBao uses the real Obsidian stylesheet
    rather than a browser-level color-inversion hack.
    """
    reasons: list[str] = []
    css_status = inspection.get("css_status")
    if css_status != 200:
        reasons.append(f"brainsos-openbao-dark.css HTTP status={css_status!r} (expected 200)")

    if inspection.get("link_present") is not True:
        reasons.append("OpenBao document missing brainsos-openbao-dark.css <link> element")

    parsed_bg = parse_css_rgb(inspection.get("body_background")) or parse_css_rgb(
        inspection.get("html_background")
    )
    luminance: float | None = None
    if parsed_bg is None:
        reasons.append("Could not parse non-transparent body/html background color")
    else:
        luminance = relative_luminance(parsed_bg[:3])
        if luminance > max_luminance:
            reasons.append(
                f"Background luminance {luminance:.4f} exceeds dark threshold {max_luminance:.4f}"
            )

    for key in ("body_filter", "html_filter", "iframe_filter"):
        flt = str(inspection.get(key, "") or "")
        if "invert" in flt.lower():
            reasons.append(f"CSS filter invert detected in {key}: {flt!r}")

    return {
        "ok": len(reasons) == 0,
        "luminance": luminance,
        "background_rgb": parsed_bg[:3] if parsed_bg else None,
        "reasons": reasons,
    }


def detect_login_bounce_loop(
    visited_urls: Sequence[str],
    max_authorize_hops: int = 1,
) -> tuple[bool, str | None]:
    """Return (True, reason) if post-restart navigation hit a login prompt or OIDC bounce loop."""
    authorize_hops = 0
    for url in visited_urls:
        path = urlparse(url).path or url
        if path.startswith("/if/flow/default-authentication-flow") or path.startswith(
            "/flows/-/default/authentication"
        ):
            return True, f"Redirected to Authentik sign-in flow: {url}"
        if "/application/o/authorize/" in path:
            authorize_hops += 1
            if authorize_hops > max_authorize_hops:
                return (
                    True,
                    f"OIDC authorize bounce loop detected ({authorize_hops} hops > {max_authorize_hops})",
                )
    return False, None


def build_portal_tab_specs() -> list[dict[str, Any]]:
    """Return the canonical 8 Portal subsystem tabs verified in Tier 3."""
    return [
        {
            "id": "mail",
            "label": "Mail",
            "spine_selector": "#spine-btn-mail",
            "iframe_name": "subsystem-frame-mail",
            "expected_path_prefixes": ["/SOGo", "/mail/"],
            "url_override": None,
        },
        {
            "id": "gateway",
            "label": "LiteLLM",
            "spine_selector": "#spine-btn-gateway",
            "iframe_name": "subsystem-frame-gateway",
            "expected_path_prefixes": ["/ui/", "/proxy/ui/"],
            "url_override": None,
        },
        {
            "id": "telemetry",
            "label": "Langfuse",
            "spine_selector": "#spine-btn-telemetry",
            "iframe_name": "subsystem-frame-telemetry",
            "expected_path_prefixes": ["/project/brainsos", "/proxy/ui/"],
            "url_override": None,
        },
        {
            "id": "secrets",
            "label": "OpenBao",
            "spine_selector": "#spine-btn-secrets",
            "iframe_name": "subsystem-frame-secrets",
            "expected_path_prefixes": ["/ui/vault/", "/secrets/"],
            "url_override": None,
        },
        {
            "id": "egress",
            "label": "Egress",
            "spine_selector": "#spine-btn-egress",
            "iframe_name": "subsystem-frame-egress",
            "expected_path_prefixes": ["/efw/"],
            "url_override": None,
        },
        {
            "id": "editor",
            "label": "Editor",
            "spine_selector": "#spine-btn-editor",
            "iframe_name": "subsystem-frame-editor",
            "expected_path_prefixes": ["/editor/"],
            "url_override": None,
        },
        {
            "id": "git",
            "label": "GitLeaf",
            "spine_selector": "#spine-btn-git",
            "iframe_name": "subsystem-frame-git",
            "expected_path_prefixes": ["/git/"],
            "url_override": None,
        },
        {
            "id": "lens",
            "label": "Lens",
            "spine_selector": None,
            "iframe_name": None,
            "expected_path_prefixes": ["/ui/", "/proxy/ui/"],
            "expected_query_substr": "page=lens",
            "url_override": "/ui/?page=lens",
        },
    ]


class _MinimalWebSocket:
    """Minimal RFC 6455 WebSocket client using Python stdlib sockets only."""

    _GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def __init__(self, ws_url: str, timeout: float = 15.0) -> None:
        parsed = urlparse(ws_url)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"

        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._sock.settimeout(timeout)
        self._buf = bytearray()

        ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
        handshake = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {ws_key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self._sock.sendall(handshake.encode("ascii"))

        while b"\r\n\r\n" not in self._buf:
            chunk = self._sock.recv(4096)
            if not chunk:
                raise ConnectionError("WebSocket handshake closed prematurely")
            self._buf.extend(chunk)

        hdr_end = self._buf.index(b"\r\n\r\n") + 4
        hdr_bytes = bytes(self._buf[:hdr_end])
        del self._buf[:hdr_end]

        hdr_text = hdr_bytes.decode("latin1")
        if "101" not in hdr_text.splitlines()[0]:
            raise ConnectionError(f"WebSocket upgrade failed: {hdr_text.splitlines()[0]}")

        expected_accept = base64.b64encode(
            hashlib.sha1((ws_key + self._GUID).encode("ascii")).digest()
        ).decode("ascii")
        if expected_accept not in hdr_text:
            raise ConnectionError("Invalid Sec-WebSocket-Accept from CDP endpoint")

    def _read_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self._sock.recv(max(4096, n - len(self._buf)))
            if not chunk:
                raise EOFError("WebSocket closed")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def _send_frame(self, opcode: int, payload: bytes) -> None:
        # RFC 6455 §5.3 requires every client-to-server WebSocket frame to carry
        # a fresh 4-byte random XOR masking key (`0x80` mask bit set in header).
        mask_key = os.urandom(4)
        length = len(payload)
        header = bytearray([0x80 | (opcode & 0x0F)])
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask_key)
        masked = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))
        self._sock.sendall(bytes(header) + masked)

    def send_text(self, text: str) -> None:
        self._send_frame(0x1, text.encode("utf-8"))

    def recv_text(self, timeout: float | None = None) -> str | None:
        if timeout is not None:
            self._sock.settimeout(timeout)
        fragments: list[bytes] = []
        while True:
            b1, b2 = self._read_exact(2)
            fin = bool(b1 & 0x80)
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._read_exact(8))[0]
            mask_key = self._read_exact(4) if masked else b""
            payload = self._read_exact(length)
            if masked:
                payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))

            if opcode == 0x8:  # Close
                return None
            if opcode == 0x9:  # Ping
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # Pong
                continue
            fragments.append(payload)
            if fin:
                return b"".join(fragments).decode("utf-8", errors="replace")

    def close(self) -> None:
        with contextlib.suppress(OSError):
            self._send_frame(0x8, b"")
        with contextlib.suppress(OSError):
            self._sock.close()


class CDPClient:
    """Thin Chrome DevTools Protocol client over _MinimalWebSocket."""

    def __init__(self, ws_url: str, timeout: float = 15.0) -> None:
        self._ws = _MinimalWebSocket(ws_url, timeout=timeout)
        self._next_id = 1
        self.events: list[dict[str, Any]] = []

    def call(
        self, method: str, params: dict[str, Any] | None = None, timeout: float = 20.0
    ) -> dict[str, Any]:
        """Send a CDP JSON-RPC command and buffer async events until its `id` arrives."""
        req_id = self._next_id
        self._next_id += 1
        msg = {"id": req_id, "method": method, "params": params or {}}
        self._ws.send_text(json.dumps(msg))

        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            remaining = max(0.2, deadline - time.monotonic())
            raw = self._ws.recv_text(timeout=remaining)
            if raw is None:
                raise ConnectionError(f"CDP WebSocket closed while waiting for {method}")
            data = json.loads(raw)
            # Asynchronous CDP notifications (Network.*, Page.*) carry no `id`;
            # queue them so `drain_events()` can inspect them later without losing
            # events that raced ahead of our command reply.
            if "id" not in data:
                self.events.append(data)
                continue
            if data["id"] == req_id:
                if "error" in data:
                    raise RuntimeError(f"CDP error for {method}: {data['error']}")
                return data.get("result", {})
        raise TimeoutError(f"Timed out waiting for CDP response to {method}")

    def drain_events(self, wait_seconds: float = 0.1) -> list[dict[str, Any]]:
        """Read pending asynchronous CDP events for up to `wait_seconds` and return all buffered events."""
        deadline = time.monotonic() + wait_seconds
        while time.monotonic() < deadline:
            try:
                raw = self._ws.recv_text(timeout=0.05)
            except TimeoutError:
                break
            if raw is None:
                break
            self.events.append(json.loads(raw))
        out = list(self.events)
        self.events.clear()
        return out

    def evaluate(
        self, expression: str, await_promise: bool = True, timeout: float = 20.0
    ) -> Any:
        """Evaluate a JavaScript expression in the active page via Runtime.evaluate."""
        res = self.call(
            "Runtime.evaluate",
            {
                "expression": expression,
                "returnByValue": True,
                "awaitPromise": await_promise,
            },
            timeout=timeout,
        )
        if "exceptionDetails" in res:
            details = res["exceptionDetails"]
            raise RuntimeError(f"JS exception: {details}")
        return res.get("result", {}).get("value")

    def close(self) -> None:
        """Close the underlying CDP WebSocket connection."""
        self._ws.close()


class ChromiumSession:
    """Launch and manage an ephemeral headless Chromium instance with DevTools."""

    def __init__(self, chromium_bin: str, timeout: float = 20.0) -> None:
        self.chromium_bin = chromium_bin
        self.timeout = timeout
        self.profile_dir = tempfile.mkdtemp(prefix="brainsos-cdp-")
        self.proc: subprocess.Popen[bytes] | None = None
        self.cdp: CDPClient | None = None
        self.port: int = 0

    def __enter__(self) -> ChromiumSession:
        # Why: Python does NOT call `__exit__` if `__enter__` raises. Wrapping
        # startup in try/except guarantees any spawned Chromium process and
        # temporary profile directory are always cleaned up on startup timeout.
        try:
            cmd = [
                self.chromium_bin,
                "--headless=new",
                "--remote-debugging-port=0",
                f"--user-data-dir={self.profile_dir}",
                "--ignore-certificate-errors",
                "--no-first-run",
                "--no-default-browser-check",
                "--disable-background-networking",
                "--disable-gpu",
                "--window-size=1440,900",
                "about:blank",
            ]
            self.proc = subprocess.Popen(
                cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            )
            dt_port_file = Path(self.profile_dir) / "DevToolsActivePort"
            deadline = time.monotonic() + self.timeout
            while time.monotonic() < deadline:
                if dt_port_file.is_file():
                    lines = dt_port_file.read_text(encoding="utf-8").splitlines()
                    if lines and lines[0].strip().isdigit():
                        self.port = int(lines[0].strip())
                        break
                if self.proc.poll() is not None:
                    raise RuntimeError(
                        f"Chromium exited prematurely with code {self.proc.returncode}"
                    )
                time.sleep(0.1)
            if not self.port:
                raise TimeoutError("Timed out waiting for Chromium DevToolsActivePort")

            ws_url = self._discover_page_ws()
            self.cdp = CDPClient(ws_url, timeout=self.timeout)
            self.cdp.call("Page.enable")
            self.cdp.call("Network.enable")
            self.cdp.call("Runtime.enable")
            return self
        except Exception:
            self.__exit__(None, None, None)
            raise

    def _discover_page_ws(self) -> str:
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            conn: http.client.HTTPConnection | None = None
            try:
                conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3.0)
                conn.request("GET", "/json/list")
                resp = conn.getresponse()
                targets = json.loads(resp.read().decode("utf-8"))
                for tgt in targets:
                    if tgt.get("type") == "page" and tgt.get("webSocketDebuggerUrl"):
                        return str(tgt["webSocketDebuggerUrl"])
            except (OSError, json.JSONDecodeError, http.client.HTTPException):
                pass
            finally:
                if conn is not None:
                    conn.close()
            time.sleep(0.15)
        raise TimeoutError("Timed out discovering Chromium CDP page target")

    def __exit__(self, *_exc: Any) -> None:
        if self.cdp is not None:
            self.cdp.close()
        if self.proc is not None and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        shutil.rmtree(self.profile_dir, ignore_errors=True)


def _collect_cdp_events(
    events: Sequence[dict[str, Any]],
    responses: list[dict[str, Any]],
    failures: list[dict[str, Any]],
    navigations: list[str],
) -> None:
    for ev in events:
        method = ev.get("method")
        params = ev.get("params") or {}
        if method == "Network.responseReceived":
            resp = params.get("response") or {}
            responses.append(
                {
                    "url": resp.get("url", ""),
                    "status": resp.get("status", 0),
                    "resourceType": params.get("type", ""),
                    "mimeType": resp.get("mimeType", ""),
                }
            )
        elif method == "Network.loadingFailed":
            failures.append(
                {
                    "url": params.get("url", ""),
                    "errorText": params.get("errorText", ""),
                    "canceled": params.get("canceled", False),
                    "type": params.get("type", ""),
                }
            )
        elif method == "Page.frameNavigated":
            frame = params.get("frame") or {}
            if not frame.get("parentId") and frame.get("url"):
                navigations.append(str(frame["url"]))


def _wait_for_navigation_idle(cdp: CDPClient, seconds: float = 1.0) -> None:
    time.sleep(seconds)
    cdp.drain_events(0.1)


def sign_in_authentik(
    cdp: CDPClient,
    base_url: str,
    username: str,
    password: str,
    timeout: float = 45.0,
) -> dict[str, Any]:
    """Navigate to base_url and complete Authentik login (Shadow DOM + fallback HTML)."""
    cdp.call("Page.navigate", {"url": base_url})
    deadline = time.monotonic() + timeout
    submitted_user = False
    submitted_pass = False

    # Why: Authentik renders its login stages inside Lit web-component Shadow DOMs
    # where standard `document.querySelectorAll()` stops at shadow boundaries.
    # Reactive inputs also ignore direct `.value = ...` assignment unless set via
    # HTMLInputElement's native descriptor and followed by composed input/change events.
    deep_helpers = """
    const deepQueryAll = (sel, root = document) => {
      const out = [];
      try { out.push(...root.querySelectorAll(sel)); } catch {}
      const walk = (node) => {
        if (!node) return;
        if (node.shadowRoot) {
          try { out.push(...node.shadowRoot.querySelectorAll(sel)); } catch {}
          for (const child of node.shadowRoot.querySelectorAll('*')) walk(child);
        }
        for (const child of node.children || []) walk(child);
      };
      walk(root.documentElement || root);
      return out;
    };
    const setNativeVal = (el, val) => {
      const desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
      if (desc && desc.set) desc.set.call(el, val);
      else el.value = val;
      el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      el.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
    };
    """

    while time.monotonic() < deadline:
        state = cdp.evaluate(
            """(() => {
              return {
                href: window.location.href,
                path: window.location.pathname,
                hasPortal: Boolean(document.querySelector('#spine-btn-mail')),
                text: (document.body && document.body.innerText || '').slice(0, 400)
              };
            })()"""
        )
        if state.get("hasPortal"):
            me_ok = cdp.evaluate(
                """(async () => {
                  for (const ep of ['/api/v3/core/users/me/', '/api/v1/system/me']) {
                    try {
                      const r = await fetch(ep, { credentials: 'include' });
                      if (r.ok) return { ok: true, endpoint: ep, status: r.status };
                    } catch {}
                  }
                  return { ok: false };
                })()""",
                await_promise=True,
            )
            return {
                "signed_in": True,
                "url": state.get("href"),
                "me_check": me_ok,
            }

        if "Initializing" in state.get("text", ""):
            time.sleep(2.0)
            continue

        fill_res = cdp.evaluate(
            f"""(() => {{
              {deep_helpers}
              const user = {json.dumps(username)};
              const pass = {json.dumps(password)};
              const userInputs = deepQueryAll('input[name="uidField"], input[name="uid"], input#username, input[autocomplete="username"], input[type="text"]');
              const passInputs = deepQueryAll('input[name="password"], input[type="password"]');
              const rememberBoxes = deepQueryAll('input[name="remember_me"]');
              for (const rb of rememberBoxes) {{
                if (!rb.checked) rb.click();
              }}
              let action = 'waiting';
              if (userInputs.length > 0 && passInputs.length > 0 && !{json.dumps(submitted_user and submitted_pass)}) {{
                setNativeVal(userInputs[0], user);
                setNativeVal(passInputs[0], pass);
                const submitBtn = deepQueryAll('button[type="submit"], #btn-submit, .pf-c-button.pf-m-primary')[0];
                if (submitBtn) submitBtn.click();
                action = 'submitted_combined';
              }} else if (passInputs.length > 0 && !{json.dumps(submitted_pass)}) {{
                setNativeVal(passInputs[0], pass);
                const submitBtn = deepQueryAll('button[type="submit"], #btn-submit, .pf-c-button.pf-m-primary')[0];
                if (submitBtn) submitBtn.click();
                action = 'submitted_password';
              }} else if (userInputs.length > 0 && !{json.dumps(submitted_user)}) {{
                setNativeVal(userInputs[0], user);
                const submitBtn = deepQueryAll('button[type="submit"], #btn-submit, .pf-c-button.pf-m-primary')[0];
                if (submitBtn) submitBtn.click();
                action = 'submitted_username';
              }}
              return {{ action, userCount: userInputs.length, passCount: passInputs.length }};
            }})()"""
        )
        act = fill_res.get("action")
        if act == "submitted_combined":
            submitted_user = True
            submitted_pass = True
        elif act == "submitted_username":
            submitted_user = True
        elif act == "submitted_password":
            submitted_pass = True
        time.sleep(0.8)

    raise TimeoutError(f"Timed out waiting for Authentik sign-in to land on Portal at {base_url}")


def _inspect_openbao_frame_dom(cdp: CDPClient, iframe_name: str) -> dict[str, Any]:
    return cdp.evaluate(
        f"""(() => {{
          const iframe = document.querySelector('iframe[name="{iframe_name}"]');
          if (!iframe) return {{ error: 'iframe not found' }};
          const doc = iframe.contentDocument;
          const win = iframe.contentWindow;
          if (!doc || !win) return {{ error: 'contentDocument inaccessible' }};
          const links = Array.from(doc.querySelectorAll('link[rel="stylesheet"]'));
          const darkLink = links.find((l) => (l.getAttribute('href') || '').includes('brainsos-openbao-dark.css'));
          const bodyStyle = doc.body ? win.getComputedStyle(doc.body) : null;
          const htmlStyle = win.getComputedStyle(doc.documentElement);
          const iframeStyle = window.getComputedStyle(iframe);
          return {{
            href: win.location.href,
            path: win.location.pathname || '',
            readyState: doc.readyState || '',
            link_present: Boolean(darkLink),
            link_href: darkLink ? darkLink.getAttribute('href') : '',
            body_background: bodyStyle ? bodyStyle.backgroundColor : '',
            html_background: htmlStyle ? htmlStyle.backgroundColor : '',
            body_filter: bodyStyle ? bodyStyle.filter : '',
            html_filter: htmlStyle ? htmlStyle.filter : '',
            iframe_filter: iframeStyle ? iframeStyle.filter : '',
          }};
        }})()"""
    )


def _is_transient_auth_url(url: str) -> bool:
    """Return True if URL is an unsettled blank or OIDC/Authentik redirect hop."""
    return any(marker in url for marker in ("about:blank", *UNSETTLED_AUTH_PATH_PREFIXES))


def _verify_top_level_tab(
    cdp: CDPClient,
    spec: Mapping[str, Any],
    base_url: str,
    timeout: float,
    tab_responses: list[dict[str, Any]],
    tab_failures: list[dict[str, Any]],
    tab_navs: list[str],
) -> dict[str, Any]:
    """Navigate directly to a top-level Portal route (e.g. Lens `/ui/?page=lens`) and poll until settled."""
    target = base_url.rstrip("/") + str(spec["url_override"])
    cdp.call("Page.navigate", {"url": target})
    deadline = time.monotonic() + timeout
    reached_target = False
    snap: dict[str, Any] = {
        "tab_id": spec["id"],
        "iframe_name": "top-level",
        "url": "",
        "unreachable_url": "",
        "retry_count": 0,
        "body_text": "",
        "title": "",
        "expected_path_prefixes": spec["expected_path_prefixes"],
        "expected_query_substr": spec.get("expected_query_substr"),
        "reached_target": False,
    }
    while time.monotonic() < deadline:
        _collect_cdp_events(cdp.drain_events(0.25), tab_responses, tab_failures, tab_navs)
        cur = (
            cdp.evaluate(
                """(() => ({
                  url: window.location.href,
                  title: document.title || '',
                  body_text: (document.body && document.body.innerText || '').slice(0, 600),
                  readyState: document.readyState
                }))()"""
            )
            or {}
        )
        snap["url"] = str(cur.get("url", ""))
        snap["title"] = str(cur.get("title", ""))
        snap["body_text"] = str(cur.get("body_text", ""))

        u_parsed = urlparse(snap["url"])
        u_path = u_parsed.path or ""
        u_query = u_parsed.query or ""
        q_req = spec.get("expected_query_substr")
        if (
            cur.get("readyState") == "complete"
            and snap["url"]
            and not snap["url"].startswith("chrome-error://")
            and not _is_transient_auth_url(snap["url"])
            and any(u_path.startswith(pfx) for pfx in spec["expected_path_prefixes"])
            and (not q_req or q_req in u_query)
        ):
            reached_target = True
            break
        time.sleep(0.5)
    snap["reached_target"] = reached_target
    return snap


def _verify_iframe_tab(
    cdp: CDPClient,
    spec: Mapping[str, Any],
    timeout: float,
    tab_responses: list[dict[str, Any]],
    tab_failures: list[dict[str, Any]],
    tab_navs: list[str],
) -> tuple[dict[str, Any], float]:
    """Click a Portal spine tab button and poll its iframe until settled or timed out."""
    clicked = cdp.evaluate(
        f"""(() => {{
          const btn = document.querySelector({json.dumps(spec['spine_selector'])});
          if (!btn) return false;
          btn.click();
          return true;
        }})()"""
    )
    if not clicked:
        raise RuntimeError(f"Portal spine button missing: {spec['spine_selector']}")

    iframe_name = str(spec["iframe_name"])
    deadline = time.monotonic() + timeout
    reached_target = False
    snap: dict[str, Any] = {
        "tab_id": spec["id"],
        "iframe_name": iframe_name,
        "url": "",
        "unreachable_url": "",
        "retry_count": 0,
        "body_text": "",
        "title": "",
        "expected_path_prefixes": spec["expected_path_prefixes"],
        "expected_query_substr": spec.get("expected_query_substr"),
        "reached_target": False,
    }
    while time.monotonic() < deadline:
        _collect_cdp_events(cdp.drain_events(0.25), tab_responses, tab_failures, tab_navs)
        cur = (
            cdp.evaluate(
                f"""(() => {{
                  const el = document.querySelector('iframe[name="{iframe_name}"]');
                  if (!el) return {{ missing: true }};
                  let href = '';
                  let title = '';
                  let bodyText = '';
                  try {{
                    href = el.contentWindow && el.contentWindow.location ? el.contentWindow.location.href : '';
                    title = el.contentDocument ? (el.contentDocument.title || '') : '';
                    bodyText = el.contentDocument && el.contentDocument.body ? (el.contentDocument.body.innerText || '').slice(0, 600) : '';
                  }} catch (e) {{
                    return {{ src: el.src || '', unreachable: String(e), retry_count: Number(el.dataset.retryCount || '0') }};
                  }}
                  return {{
                    src: el.src || '',
                    url: href,
                    title: title,
                    body_text: bodyText,
                    retry_count: Number(el.dataset.retryCount || '0'),
                  }};
                }})()"""
            )
            or {}
        )
        snap["url"] = str(cur.get("url", ""))
        snap["unreachable_url"] = str(cur.get("unreachable", ""))
        snap["retry_count"] = _safe_retry_count(cur.get("retry_count", 0))
        snap["body_text"] = str(cur.get("body_text", ""))
        snap["title"] = str(cur.get("title", ""))

        u_path = urlparse(snap["url"]).path or ""
        if (
            snap["url"]
            and not snap["url"].startswith("chrome-error://")
            and not _is_transient_auth_url(snap["url"])
            and any(u_path.startswith(pfx) for pfx in spec["expected_path_prefixes"])
        ):
            reached_target = True
            break
        time.sleep(0.5)
    snap["reached_target"] = reached_target
    return snap, deadline


def _verify_openbao_theme_in_tab(
    cdp: CDPClient,
    iframe_name: str,
    deadline: float,
    snap: dict[str, Any],
    tab_responses: list[dict[str, Any]],
    all_responses: Sequence[Mapping[str, Any]],
    tab_failures: list[dict[str, Any]],
    tab_navs: list[str],
) -> dict[str, Any]:
    """Wait for OpenBao iframe DOM/CSS readiness and evaluate Obsidian dark theme."""
    _wait_for_navigation_idle(cdp, 0.5)
    dom_info: dict[str, Any] = {}
    while True:
        _collect_cdp_events(cdp.drain_events(0.25), tab_responses, tab_failures, tab_navs)
        dom_info = _inspect_openbao_frame_dom(cdp, iframe_name) or {}
        dom_href = str(dom_info.get("href", ""))
        dom_path = urlparse(dom_href).path or ""
        if (
            not dom_info.get("error")
            and dom_info.get("readyState") == "complete"
            and dom_info.get("link_present") is True
            and dom_path.startswith("/ui/vault/")
        ):
            snap["url"] = dom_href
            break
        if time.monotonic() >= deadline:
            break
        time.sleep(0.5)
    css_resps = [
        r for r in [*tab_responses, *all_responses]
        if "brainsos-openbao-dark.css" in str(r.get("url", ""))
    ]
    css_status = css_resps[-1]["status"] if css_resps else None
    if css_status is None:
        css_status = cdp.evaluate(
            """(async () => {
              const r = await fetch('/ui/assets/brainsos-openbao-dark.css', { credentials: 'include' });
              return r.status;
            })()""",
            await_promise=True,
        )
    return evaluate_openbao_dark_theme({**dom_info, "css_status": css_status})


def verify_portal_tabs(
    cdp: CDPClient,
    base_url: str,
    timeout: float = 45.0,
    screenshot_dir: str | None = None,
) -> dict[str, Any]:
    """Click and validate all 8 Portal tabs plus OpenBao dark theme."""
    tab_specs = build_portal_tab_specs()
    all_responses: list[dict[str, Any]] = []
    all_failures: list[dict[str, Any]] = []
    frame_snapshots: list[dict[str, Any]] = []
    tab_results: list[dict[str, Any]] = []
    openbao_theme_result: dict[str, Any] | None = None

    if screenshot_dir:
        Path(screenshot_dir).mkdir(parents=True, exist_ok=True)

    for spec in tab_specs:
        tab_id = spec["id"]
        tab_responses: list[dict[str, Any]] = []
        tab_failures: list[dict[str, Any]] = []
        tab_navs: list[str] = []
        cdp.drain_events(0.05)

        if spec["url_override"]:
            snap = _verify_top_level_tab(
                cdp, spec, base_url, timeout, tab_responses, tab_failures, tab_navs
            )
        else:
            snap, deadline = _verify_iframe_tab(
                cdp, spec, timeout, tab_responses, tab_failures, tab_navs
            )
            if tab_id == "secrets":
                openbao_theme_result = _verify_openbao_theme_in_tab(
                    cdp,
                    str(spec["iframe_name"]),
                    deadline,
                    snap,
                    tab_responses,
                    all_responses,
                    tab_failures,
                    tab_navs,
                )

        if screenshot_dir:
            shot = cdp.call("Page.captureScreenshot", {"format": "png"})
            png_bytes = base64.b64decode(shot["data"])
            (Path(screenshot_dir) / f"tab-{tab_id}.png").write_bytes(png_bytes)

        all_responses.extend(tab_responses)
        all_failures.extend(tab_failures)
        frame_snapshots.append(snap)
        tab_eval = evaluate_tab_result(
            snap,
            tab_responses,
            tab_failures,
            expected_path_prefixes=spec["expected_path_prefixes"],
            expected_query_substr=spec.get("expected_query_substr"),
        )
        tab_results.append(
            {
                "id": tab_id,
                "label": spec["label"],
                "url": snap["url"],
                "ok": tab_eval["ok"],
                "frame": tab_eval["frame"],
                "network": tab_eval["network"],
            }
        )

    net_summary = inspect_network_events(all_responses, all_failures)
    frame_summary = inspect_frame_states(frame_snapshots)
    ok = (
        net_summary["ok"]
        and frame_summary["ok"]
        and all(t["ok"] for t in tab_results)
        and (openbao_theme_result is None or openbao_theme_result["ok"])
    )
    return {
        "ok": ok,
        "tabs": tab_results,
        "network_summary": net_summary,
        "frame_summary": frame_summary,
        "openbao_dark_theme": openbao_theme_result,
    }


def run_browser_restart_check(
    chromium_bin: str,
    base_url: str,
    persistent_cookies: Sequence[dict[str, Any]],
    timeout: float = 45.0,
) -> dict[str, Any]:
    """Launch a fresh Chromium context with ONLY persistent cookies and verify no login loop."""
    if not has_persistent_auth_cookie(persistent_cookies):
        return {
            "ok": False,
            "reason": "No persistent Authentik/outpost cookie retained across browser restart (C5 regression)",
        }

    with ChromiumSession(chromium_bin, timeout=timeout) as session:
        assert session.cdp is not None
        cdp = session.cdp
        cdp.call("Network.setCookies", {"cookies": persistent_cookies})

        targets = [
            ("portal", base_url.rstrip("/") + "/"),
            ("litellm", base_url.rstrip("/") + "/proxy/ui/"),
            ("openbao", base_url.rstrip("/") + "/ui/vault/"),
        ]
        results: list[dict[str, Any]] = []
        for label, url in targets:
            cdp.drain_events(0.05)
            cdp.call("Page.navigate", {"url": url})
            visited: list[str] = []
            responses: list[dict[str, Any]] = []
            failures: list[dict[str, Any]] = []
            deadline = time.monotonic() + timeout
            final_url = ""
            reached_target = False
            while time.monotonic() < deadline:
                _collect_cdp_events(cdp.drain_events(0.25), responses, failures, visited)
                final_url = str(cdp.evaluate("window.location.href") or "")
                if final_url and final_url not in visited:
                    visited.append(final_url)
                final_path = urlparse(final_url).path or ""
                if "/if/flow/" in final_path or "/flows/-/default/authentication" in final_path:
                    break
                if label == "portal" and cdp.evaluate("Boolean(document.querySelector('#spine-btn-mail'))"):
                    reached_target = True
                    break
                if (
                    label == "litellm"
                    and ("/ui/" in final_path)
                    and not final_path.startswith("/ui/vault/")
                    and "/sso/key/generate" not in final_path
                ):
                    reached_target = True
                    break
                if label == "openbao" and final_path.startswith("/ui/vault/"):
                    reached_target = True
                    break
                time.sleep(0.5)

            bounced, bounce_reason = detect_login_bounce_loop(visited)
            net_res = inspect_network_events(responses, failures)
            target_ok = bool(reached_target and (not bounced) and net_res["ok"])
            results.append(
                {
                    "target": label,
                    "final_url": final_url,
                    "reached_target": reached_target,
                    "bounce_detected": bounced,
                    "bounce_reason": bounce_reason,
                    "network_ok": net_res["ok"],
                    "ok": target_ok,
                }
            )
        ok = all(r["ok"] for r in results)
        return {"ok": ok, "targets": results}


def _navigate_skip_signin(
    cdp: CDPClient,
    base_url: str,
    timeout: float = 45.0,
) -> dict[str, Any]:
    """Navigate directly to Portal base_url and wait for #spine-btn-mail when --skip-signin is used."""
    cdp.call("Page.navigate", {"url": base_url})
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        state = (
            cdp.evaluate(
                """(() => ({
                  href: window.location.href,
                  path: window.location.pathname,
                  readyState: document.readyState,
                  hasPortal: Boolean(document.querySelector('#spine-btn-mail'))
                }))()"""
            )
            or {}
        )
        href = str(state.get("href", ""))
        path = str(state.get("path", ""))
        if href.startswith("chrome-error://"):
            raise RuntimeError(f"Navigation to Portal failed with browser error: {href}")
        if path.startswith("/if/flow/") or path.startswith("/flows/-/"):
            raise RuntimeError(f"--skip-signin redirected to Authentik login flow: {href}")
        if state.get("hasPortal"):
            return {"signed_in": True, "skipped": True, "url": href}
        time.sleep(0.5)
    raise TimeoutError(f"Timed out waiting for Portal #spine-btn-mail at {base_url} (--skip-signin)")


def _resolve_e2e_password(args: argparse.Namespace) -> str:
    """Resolve operator password from CLI arg, file, or environment variable."""
    password = args.password
    if not password and args.password_file:
        password = Path(args.password_file).read_text(encoding="utf-8").strip()
    if not password:
        password = os.environ.get("BRAINSOS_VERIFY_PASSWORD", "")
    if not password and not args.skip_signin:
        raise ValueError("Password required via --password, --password-file, or BRAINSOS_VERIFY_PASSWORD")
    return password


def _parse_positive_timeout(raw_timeout: Any) -> float:
    """Parse and validate a positive, finite timeout in seconds.

    Why: Leaving `--timeout` uncoerced in `build_parser()` prevents `argparse`
    from calling `sys.exit(2)` with empty stdout on `--timeout abc --json`;
    validating here lets `main()` emit the standard JSON failure envelope and
    rejects non-finite IEEE-754 floats (`inf`, `-inf`, `nan`) and booleans.
    """
    if isinstance(raw_timeout, bool):
        raise ValueError(f"invalid --timeout value: {raw_timeout}")
    try:
        timeout = float(raw_timeout)
    except (TypeError, ValueError) as exc:
        raise ValueError(f"invalid --timeout value: {raw_timeout}") from exc
    if not (math.isfinite(timeout) and timeout > 0.0):
        raise ValueError(f"--timeout must be > 0 and finite (got {raw_timeout})")
    return timeout


def run_e2e(args: argparse.Namespace) -> dict[str, Any]:
    """Execute full Tier 3 browser E2E workflow and return structured report."""
    chromium_bin = find_chromium_binary(args.chromium_bin)
    if args.check_browser:
        return {"chromium_bin": chromium_bin, "found": chromium_bin is not None}

    timeout = _parse_positive_timeout(args.timeout)

    if args.chromium_bin is not None and not chromium_bin:
        raise RuntimeError(
            f"Explicit --chromium-bin does not exist or is not executable: {args.chromium_bin}"
        )

    # Why: `--dry-run --json` validates CLI arguments and browser discovery offline
    # with zero network/browser side effects so CI can verify the contract safely.
    if args.dry_run:
        return {
            "tier": "tier3-browser-e2e",
            "dry_run": True,
            "url": args.url,
            "username": args.username,
            "chromium_bin": chromium_bin,
            "skip_restart_test": args.skip_restart_test,
            "tabs": [spec["id"] for spec in build_portal_tab_specs()],
            "passed": True,
        }

    if not chromium_bin:
        raise RuntimeError("No Chrome/Chromium binary found (install google-chrome or pass --chromium-bin)")
    if not args.url:
        raise ValueError("--url is required")

    password = _resolve_e2e_password(args)

    with ChromiumSession(chromium_bin, timeout=timeout) as session:
        assert session.cdp is not None
        cdp = session.cdp
        signin_res = (
            _navigate_skip_signin(cdp, args.url, timeout=timeout)
            if args.skip_signin
            else sign_in_authentik(cdp, args.url, args.username, password, timeout=timeout)
        )
        tabs_res = verify_portal_tabs(
            cdp,
            args.url,
            timeout=timeout,
            screenshot_dir=args.screenshot_dir or None,
        )
        cookies_res = cdp.call("Network.getAllCookies")
        persistent_cookies, dropped_cookies = filter_persistent_cookies(
            cookies_res.get("cookies", []), now_epoch=time.time()
        )

    if args.skip_restart_test:
        restart_res: dict[str, Any] = {"ok": True, "skipped": True}
    else:
        restart_res = run_browser_restart_check(
            chromium_bin, args.url, persistent_cookies, timeout=timeout
        )

    passed = bool(signin_res.get("signed_in") and tabs_res["ok"] and restart_res["ok"])
    return {
        "tier": "tier3-browser-e2e",
        "url": args.url,
        "username": args.username,
        "chromium_bin": chromium_bin,
        "signin": signin_res,
        "tabs": tabs_res,
        "persistent_cookie_count": len(persistent_cookies),
        "dropped_session_cookie_count": len(dropped_cookies),
        "browser_restart": restart_res,
        "passed": passed,
    }


def build_parser() -> argparse.ArgumentParser:
    """Build the CLI argument parser for the Tier 3 browser E2E helper."""
    parser = argparse.ArgumentParser(
        description="brainsOS Tier 3 Headless Chromium CDP E2E Verification Helper"
    )
    parser.add_argument("--url", default="", help="Target appliance base URL (https://...)")
    parser.add_argument("--username", default="admin", help="Operator/superuser username")
    parser.add_argument("--password", default="", help="Operator/superuser password")
    parser.add_argument("--password-file", default="", help="File containing operator password")
    parser.add_argument("--chromium-bin", default=None, help="Explicit Chrome/Chromium binary path")
    parser.add_argument("--screenshot-dir", default="", help="Optional directory for per-tab PNGs")
    # Why: Parse `--timeout` as a raw string on CLI (while keeping float default 45.0)
    # so invalid values (`abc`, `inf`, `nan`) reach `run_e2e()` and emit `--json` errors.
    parser.add_argument("--timeout", default=45.0, help="Per-stage timeout seconds")
    parser.add_argument("--skip-restart-test", action="store_true", help="Skip browser restart test")
    parser.add_argument("--skip-signin", action="store_true", help="Skip Authentik login step")
    parser.add_argument("--check-browser", action="store_true", help="Discover browser binary and exit")
    parser.add_argument("--dry-run", action="store_true", help="Validate args and print plan")
    parser.add_argument("--json", action="store_true", help="Emit structured JSON on stdout")
    return parser


def _parse_cli_args(
    parser: argparse.ArgumentParser, argv: Sequence[str] | None
) -> tuple[argparse.Namespace | None, int]:
    """Parse CLI args, emitting JSON failure envelopes for argparse errors under `--json`."""
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    wants_json = "--json" in raw_argv and "-h" not in raw_argv and "--help" not in raw_argv
    if not wants_json:
        return parser.parse_args(argv), 0
    err_buf = io.StringIO()
    try:
        with contextlib.redirect_stderr(err_buf):
            return parser.parse_args(argv), 0
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 2
        if code == 0:
            return None, 0
        lines = [ln.strip() for ln in err_buf.getvalue().splitlines() if ln.strip()]
        msg = lines[-1] if lines else "invalid CLI arguments"
        if ": error: " in msg:
            msg = msg.split(": error: ", 1)[1]
        print(json.dumps({"tier": "tier3-browser-e2e", "passed": False, "error": msg}, indent=2))
        return None, code


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entrypoint: run browser verification and print JSON or human-readable summary."""
    parser = build_parser()
    args, parse_rc = _parse_cli_args(parser, argv)
    if args is None:
        return parse_rc
    try:
        report = run_e2e(args)
    except Exception as exc:
        if args.json:
            print(json.dumps({"tier": "tier3-browser-e2e", "passed": False, "error": str(exc)}, indent=2))
        else:
            print(f"[ERROR] {exc}", file=sys.stderr)
        return 1

    if args.check_browser:
        if args.json:
            print(json.dumps(report, indent=2))
        else:
            print(report.get("chromium_bin") or "")
        return 0 if report.get("found") else 1

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        status = "PASSED" if report.get("passed") else "FAILED"
        print(f"[INFO] Tier 3 browser E2E {status} for {args.url or 'dry-run'}")
    return 0 if report.get("passed") else 1


if __name__ == "__main__":
    raise SystemExit(main())
