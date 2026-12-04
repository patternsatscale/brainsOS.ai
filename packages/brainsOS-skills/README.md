# brainsOS-skills

**brainsOS-skills** is the decoupled skills, planning protocols, and operational discipline engine for **brainsOS.ai**.

It programmatically codifies, discovers, validates, and renders agent skills and planning archetypes across the brainsOS platform core, runtime runners (`brainsos-runner`), and pair-programming agents (Antigravity, Claude, LiteLLM).

---

## 📦 Features

- **Standardized Skill Schema**: Pydantic models for frontmatter metadata, triggers, procedural steps, and execution guidelines.
- **Canonical Bundled Skills (`brainsos_skills/bundled/`)**:
  - `plan`: Master planning router (`/plan`) dispatching to specialized planners ([`PLANNING.md`](../../PLANNING.md)).
  - `plan.epics`: Strategic planning, 3-step GitHub Epic decomposition, and two-repository routing.
  - `plan.ux`: UI/UX Prototyping, Design Tokens & Live Mockup Alignment Protocol.
  - `plan.copy`: Developer Advocacy, Public Copy, Milestone Goals & README Positioning ("The PR Guy").
  - `launch-fleet`: Bulk provisioning and lifecycle management of single-tenant EC2 appliance fleets.
- **Multi-Runtime Exporting**:
  - Export to Antigravity Workspace Skills (`.agents/skills/`).
  - Render prompt injections for autonomous runners (`packages/brainsOS-runner`).
  - Human-auditable Open Knowledge Format (OKF) Markdown compliance.
- **CLI Utilities (`brainsos-skills`)**:
  - `brainsos-skills list`: Inspect all available skills and triggers.
  - `brainsos-skills validate`: Validate frontmatter and markdown structure against schemas.
  - `brainsos-skills sync`: Sync bundled canonical skills into the workspace `.agents/skills/` directory.

---

## 🚀 Quickstart

```python
from brainsos_skills import SkillRegistry, load_bundled_skills

# Discover and load all bundled canonical skills
registry = SkillRegistry()
load_bundled_skills(registry)

# Retrieve a specialized planning skill
design_skill = registry.get("plan.ux")
print(design_skill.name)
print(design_skill.description)

# Render formatted prompt injection for agent runners
prompt_context = design_skill.render_context()
```

---

## 🛠️ CLI Usage

```bash
# List all registered skills
brainsos-skills list

# Validate workspace skills
brainsos-skills validate --path .agents/skills

# Sync bundled skills into active workspace
brainsos-skills sync --target .agents/skills
```
