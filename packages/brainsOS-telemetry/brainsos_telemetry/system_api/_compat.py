"""Compatibility helpers for the decomposed ``system_api`` subpackage.

Provides ``get_repo_root`` and ``resolve_repo_root`` so every submodule honours
test monkeypatches on ``brainsos_telemetry.system.get_repo_root`` (e.g.
``unittest.mock.patch("brainsos_telemetry.system.get_repo_root", ...)``) while
remaining acyclic if imported directly.
"""

from __future__ import annotations

import os
import sys


def get_repo_root() -> str:
    """Locate REPO_ROOT dynamically by walking up from this package directory."""
    script_dir = os.path.dirname(os.path.abspath(__file__))
    current = script_dir
    while current != "/" and os.path.dirname(current) != current:
        if os.path.exists(os.path.join(current, "docker-compose.yml")) or os.path.isdir(
            os.path.join(current, ".git")
        ):
            return current
        current = os.path.dirname(current)
    return os.path.abspath(os.path.join(script_dir, "../../../../.."))


def resolve_repo_root() -> str:
    """Resolve REPO_ROOT through the ``brainsos_telemetry.system`` facade if loaded.

    Why: Python's ``unittest.mock.patch("brainsos_telemetry.system.get_repo_root", ...)``
    only replaces the attribute on the ``brainsos_telemetry.system`` module object, not
    imported bindings inside submodules. Looking up ``get_repo_root`` dynamically on
    ``sys.modules["brainsos_telemetry.system"]`` ensures test patches propagate into
    every submodule without creating circular imports.
    """
    sys_mod = sys.modules.get("brainsos_telemetry.system")
    fn = getattr(sys_mod, "get_repo_root", None) if sys_mod is not None else None
    if callable(fn) and fn is not get_repo_root:
        return str(fn())
    return get_repo_root()
