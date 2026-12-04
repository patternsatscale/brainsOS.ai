"""Internal modular subpackage for ``brainsos_telemetry.system``."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Callable

from fastapi import Request

from .jobs import JobManager
from .security import _BootstrapRateLimiter


@dataclass
class AppContext:
    """Shared per-app dependencies passed into route registration modules."""

    repo_root: str
    job_manager: JobManager
    bootstrap_limiter: _BootstrapRateLimiter
    wizard_hmac_key: bytes
    is_admin_or_wizard_session: Callable[[Request], tuple[bool, bool]]
    require_wizard_or_admin_read: Callable[[Request], None]


__all__ = ["AppContext"]
