"""
Discovery and loading utilities for brainsOS skills.
"""

import logging
import os
import shutil
from pathlib import Path
from typing import List, Optional

from brainsos_skills.models import Skill, SkillSourceType
from brainsos_skills.registry import SkillRegistry
from brainsos_skills.validator import validate_skill_file

BUNDLED_SKILLS_DIR = Path(__file__).parent / "bundled"
logger = logging.getLogger("brainsos_skills")


def discover_skills_in_dir(directory: Path, source_type: SkillSourceType = SkillSourceType.CUSTOM) -> List[Skill]:
    """
    Recursively discover all SKILL.md files within a directory.
    Standard layout: <directory>/<skill_name>/SKILL.md
    """
    skills: List[Skill] = []
    if not directory.exists() or not directory.is_dir():
        return skills

    # Sort glob paths for deterministic ordering across Linux ext4 and macOS APFS.
    for skill_file in sorted(directory.glob("**/SKILL.md")):
        valid, msg, skill = validate_skill_file(skill_file, source_type=source_type)
        if valid and skill is not None:
            skills.append(skill)
        else:
            logger.warning("Skipping invalid skill file %s: %s", skill_file, msg)

    return skills


def _load_dir_into_registry(
    directory: Path,
    source_type: SkillSourceType,
    registry: Optional[SkillRegistry] = None,
) -> SkillRegistry:
    """Discover all valid skills in directory and register them (last-layer-wins)."""
    if registry is None:
        registry = SkillRegistry()

    for skill in discover_skills_in_dir(directory, source_type=source_type):
        registry.register(skill, overwrite=True)

    return registry


def load_bundled_skills(registry: Optional[SkillRegistry] = None) -> SkillRegistry:
    """
    Load all canonical bundled skills into the provided or new registry.
    """
    return _load_dir_into_registry(BUNDLED_SKILLS_DIR, SkillSourceType.BUNDLED, registry=registry)


def load_data_skills(data_skills_dir: Path, registry: Optional[SkillRegistry] = None) -> SkillRegistry:
    """
    Load live/proprietary fleet skills from data/skills/ (or $BRAINSOS_DATA_DIR/skills/).
    These take precedence over bundled/default skills.
    """
    return _load_dir_into_registry(data_skills_dir, SkillSourceType.DATA, registry=registry)


def load_workspace_skills(workspace_root: Path, registry: Optional[SkillRegistry] = None) -> SkillRegistry:
    """
    Load skills from a project's .agents/skills/ directory.
    """
    skills_dir = workspace_root / ".agents" / "skills"
    return _load_dir_into_registry(skills_dir, SkillSourceType.WORKSPACE, registry=registry)


def load_hierarchical_skills(
    repo_root: Optional[Path] = None,
    data_dir: Optional[Path] = None,
    registry: Optional[SkillRegistry] = None,
) -> SkillRegistry:
    """
    Load skills with brainsOS hierarchy:
    1. Base/Bundled package skills (or config/default_skills if present in repo)
    2. Data Plane skills from $BRAINSOS_DATA_DIR/skills or data/skills (overriding/extending defaults)
    """
    if registry is None:
        registry = SkillRegistry()

    # Skill Precedence (Rule 14 Two-Repository Architecture):
    # Layer 1 loads the core baseline (repo config/default_skills when running from a
    # checkout, else package-bundled skills). Layer 2 loads fleet/data overrides second
    # with overwrite=True so private operator customizations win on name collisions.
    if repo_root and (repo_root / "config" / "default_skills").is_dir():
        _load_dir_into_registry(
            repo_root / "config" / "default_skills",
            SkillSourceType.BUNDLED,
            registry=registry,
        )
    else:
        load_bundled_skills(registry)

    # 2. Data plane skills (stateful/proprietary IP)
    resolved_data_dir = data_dir
    if resolved_data_dir is None:
        env_data = os.environ.get("BRAINSOS_DATA_DIR")
        if env_data:
            resolved_data_dir = Path(env_data) / "skills"
        elif repo_root:
            resolved_data_dir = repo_root / "data" / "skills"
        else:
            resolved_data_dir = Path("data/skills")

    if resolved_data_dir and resolved_data_dir.is_dir():
        load_data_skills(resolved_data_dir, registry)

    return registry


def sync_skills_to_workspace(registry: SkillRegistry, target_dir: Path, clean_orphans: bool = True) -> List[Path]:
    """
    Export all skills in the registry to standard Antigravity workspace folders:
    <target_dir>/<skill_name>/SKILL.md
    """
    written_files: List[Path] = []
    target_dir.mkdir(parents=True, exist_ok=True)

    active_names = {skill.name for skill in registry.list_all()}

    if clean_orphans:
        # Only prune directories that contain a SKILL.md marker so unrelated custom
        # subdirectories in .agents/skills/ are left untouched.
        for child in target_dir.iterdir():
            if child.is_dir() and child.name not in active_names and (child / "SKILL.md").exists():
                shutil.rmtree(child)

    for skill in registry.list_all():
        skill_dir = target_dir / skill.name
        skill_dir.mkdir(parents=True, exist_ok=True)
        skill_file = skill_dir / "SKILL.md"
        skill_file.write_text(skill.to_skill_md(), encoding="utf-8")
        written_files.append(skill_file)

    return written_files
