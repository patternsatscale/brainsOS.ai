"""brainsos_agent.config — Central path and environment configuration resolver."""

from __future__ import annotations

import os
from pathlib import Path


def find_repo_root(start: Path | None = None) -> Path:
    """Discover the root directory of the brainsOS repository or appliance installation.

    Checks BRAINSOS_ROOT first, then walks upward from `start` (or CWD / package dir)
    looking for default config markers or `.git` so callers work from any subdir.
    """
    if "BRAINSOS_ROOT" in os.environ:
        return Path(os.environ["BRAINSOS_ROOT"]).resolve()

    search_starts = [start] if start else [Path.cwd(), Path(__file__).resolve().parent]
    for cur in search_starts:
        if cur is None:
            continue
        cur = cur.resolve()
        for parent in [cur, *cur.parents]:
            if (
                (parent / "config" / "default_souls").is_dir()
                or (parent / "config" / "default_settings").is_dir()
                or (parent / "config" / "default_agents").is_dir()
                or (parent / ".git").exists()
            ):
                return parent

    return Path.cwd().resolve()


def get_data_dir() -> Path:
    """Return root runtime data directory from BRAINSOS_DATA_DIR or default to ./data."""
    return Path(os.getenv("BRAINSOS_DATA_DIR", "./data")).resolve()


def get_souls_dir() -> Path:
    """Return active souls directory from BRAINSOS_SOULS_DIR, falling back to agents/ or souls/."""
    if "BRAINSOS_SOULS_DIR" in os.environ:
        return Path(os.environ["BRAINSOS_SOULS_DIR"]).resolve()
    data_dir = get_data_dir()
    if (data_dir / "agents").is_dir() and not (data_dir / "souls").is_dir():
        return (data_dir / "agents").resolve()
    return (data_dir / "souls").resolve()


def get_agents_dir() -> Path:
    """Return active agents directory from BRAINSOS_AGENTS_DIR or data_dir / agents."""
    return Path(os.getenv("BRAINSOS_AGENTS_DIR", get_data_dir() / "agents")).resolve()


def get_memories_dir() -> Path:
    """Return active memories directory from BRAINSOS_MEMORIES_DIR, falling back to agents/ or agent_memories/."""
    if "BRAINSOS_MEMORIES_DIR" in os.environ:
        return Path(os.environ["BRAINSOS_MEMORIES_DIR"]).resolve()
    if "BRAINSOS_AGENT_MEMORIES_DIR" in os.environ:
        return Path(os.environ["BRAINSOS_AGENT_MEMORIES_DIR"]).resolve()
    data_dir = get_data_dir()
    if (data_dir / "agents").is_dir() and not (data_dir / "agent_memories").is_dir():
        return (data_dir / "agents").resolve()
    return (data_dir / "agent_memories").resolve()


def get_workspaces_dir() -> Path:
    """Return active workspaces directory from BRAINSOS_WORKSPACES_DIR, falling back to agents/ or agent_workspaces/."""
    if "BRAINSOS_WORKSPACES_DIR" in os.environ:
        return Path(os.environ["BRAINSOS_WORKSPACES_DIR"]).resolve()
    if "BRAINSOS_AGENT_WORKSPACES_DIR" in os.environ:
        return Path(os.environ["BRAINSOS_AGENT_WORKSPACES_DIR"]).resolve()
    data_dir = get_data_dir()
    if (data_dir / "agents").is_dir() and not (data_dir / "agent_workspaces").is_dir():
        return (data_dir / "agents").resolve()
    return (data_dir / "agent_workspaces").resolve()


def get_settings_dir() -> Path:
    """Return active settings directory from BRAINSOS_SETTINGS_DIR or data_dir / settings."""
    return Path(os.getenv("BRAINSOS_SETTINGS_DIR", get_data_dir() / "settings")).resolve()


def get_agent_apps_dir() -> Path:
    """Return active agent apps directory from BRAINSOS_AGENT_APPS_DIR, falling back to agents/ or agent_apps/."""
    if "BRAINSOS_AGENT_APPS_DIR" in os.environ:
        return Path(os.environ["BRAINSOS_AGENT_APPS_DIR"]).resolve()
    data_dir = get_data_dir()
    if (data_dir / "agents").is_dir() and not (data_dir / "agent_apps").is_dir():
        return (data_dir / "agents").resolve()
    return (data_dir / "agent_apps").resolve()


def get_runners_dir() -> Path:
    """Return active runners directory from BRAINSOS_RUNNERS_DIR or data_dir / runners."""
    return Path(os.getenv("BRAINSOS_RUNNERS_DIR", get_data_dir() / "runners")).resolve()


def get_comms_dir() -> Path:
    """Return active comms directory from BRAINSOS_COMMS_DIR or data_dir / comms."""
    return Path(os.getenv("BRAINSOS_COMMS_DIR", get_data_dir() / "comms")).resolve()


def get_control_plane_dir() -> Path:
    """Return active control plane directory from BRAINSOS_CONTROL_PLANE_DIR or data_dir / control_plane."""
    return Path(os.getenv("BRAINSOS_CONTROL_PLANE_DIR", get_data_dir() / "control_plane")).resolve()


def resolve_manifest_path(explicit_path: str | Path | None = None) -> Path:
    """Resolves the canonical path to agents.yaml manifest across core and decoupled setups."""
    if explicit_path:
        p = Path(explicit_path)
        if p.exists():
            return p.resolve()
    for cand in [
        get_settings_dir() / "agents.yaml",
        get_data_dir() / "settings" / "agents.yaml",
        Path("data/settings/agents.yaml"),
        Path("config/default_settings/agents.yaml"),
        Path("config/agents.yaml"),
    ]:
        if cand.exists():
            return cand.resolve()
    return Path(explicit_path or "config/default_settings/agents.yaml").resolve()

