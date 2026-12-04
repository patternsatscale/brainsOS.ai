# brainsOS: Repository Navigation Map & Engagement Protocols

This document provides a comprehensive structural guide to **brainsOS** ([brainsos.ai](https://brainsos.ai)), detailing repository layout, package dependency graphs, configuration paths, and mandatory rules of engagement for human developers and autonomous AI agents.

---

## 1. Architectural Planes & Directory Map

```text
brainsOS/
├── .github/
│   └── workflows/              # GitHub Actions CI matrix, pre-commit, and SST deployment
├── config/                     # Declarative appliance configurations & default templates
│   ├── authentik/              # Authentik SSO blueprints and custom login/portal themes
│   ├── caddy/                  # L7 reverse proxy configurations (Caddyfile, Caddyfile.appliance, tls_policy.caddy)
│   ├── clickhouse/             # ClickHouse KeeperMap & low-memory XML limits for Lens & Langfuse
│   ├── default_agents/         # Canonical agent-centric starter templates (SOUL.md, subagents, memories, workspace, apps)
│   ├── default_emails/         # Baseline onboarding & welcome email templates
│   ├── default_runners/        # Default runner starter templates (hermes, claude-sdk, openai-sdk)
│   ├── default_settings/       # Canonical default manifests (agents.yaml, runners.yaml, prompts/, README.md)
│   ├── default_skills/         # Baseline agent skills
│   ├── editor/                 # Operator IDE VS Code workspace settings & system-terminal extension
│   ├── egress/                 # Tool Egress Gateway mitmproxy configuration & OpenBaoEgressAddon
│   ├── litellm/                # LiteLLM routing, model aliases, Bedrock & spend control
│   ├── openbao/                # Internal-TLS OpenBao Raft secrets configuration
│   ├── sandbox-gateway/        # Zero-secret read-only L7 Caddy inference & OTLP allowlist gateway
│   └── templates/              # Repository seed templates (data-repo.gitignore) & backup templates
├── data/                       # Host runtime persistence / private fleet repository (via BRAINSOS_DATA_DIR)
│   ├── agents/                 # Agent-centric fleet partitions (<tenant_id>/SOUL.md, memories, workspace, apps)
│   │   └── bawtford/           # Bawtford agent unit
│   │       ├── SOUL.md         # Primary persona definition
│   │       ├── memories/       # Pure OKF Markdown partition (knowledge, rules, logs, threads)
│   │       ├── workspace/      # Isolated execution sandbox (tools, local DBs, caches)
│   │       ├── subagents/      # Specialized sub-agent personas (web-developer.md)
│   │       └── apps/           # Agent application workspaces
│   │           └── cindypawford/
│   │               ├── site/   # Agent web application canvas (HTML/CSS/JS)
│   │               └── pipeline/ # Deployment infrastructure (SST Ion, AWS SDKs)
│   ├── settings/               # Live fleet manifests & modular prompt hierarchies (agents.yaml, runners.yaml, prompts/)
│   ├── runners/                # Live runner execution scripts and configurations
│   ├── comms/                  # Mail spools, vmail, and SOGo database state
│   ├── queue/                  # Asynchronous agent task queue persistence
│   ├── control_plane/          # LiteLLM database, OpenBao Raft/TLS state, and Authentik state
│   ├── telemetry/              # Metrics, trace logs, ClickHouse/MinIO/Redis data, and energy accounting
│   └── backups/                # Local snapshot archives
├── docker/                     # Container images, modular Compose files, and runtime sandboxes
│   ├── compose/                # Modular Compose v2 topologies (ingress, apps, agents, control, telemetry, appliance)
│   ├── hermes/                 # Sandboxed Hermes runner image (UID/GID 10001) & OTel/provider plugins
│   ├── runners/                # Base, Claude SDK, and OpenAI SDK runner images (UID/GID 10001)
│   └── ...                     # Service builds/configs (caddy, editor, egress, langfuse, lens, litellm, mail, sogo)
├── docs/                       # Project documentation, architecture specs, and walkthroughs
├── infra/                      # SST Ion cloud infrastructure (Route 53, SES, SQS, Sanitizer Lambda, CDN)
├── packages/                   # Standalone Python domain libraries & Portal SPA
│   ├── brainsOS-agent/         # Asynchronous agent runtime SPI, OTLP helpers, soul resolution & worker
│   ├── brainsOS-appliance/     # AWS Graviton Golden AMI builder (Packer/SSM), host hardening & IMDS guard
│   ├── brainsOS-mail/          # Decoupled agent SMTP/IMAP & CalDAV groupware client
│   ├── brainsOS-mcp/           # Dynamic brainsOS MCP Server exposing tools across packages
│   ├── brainsOS-memory/        # L5 OKF memory engine, purity enforcer & vector SPI
│   ├── brainsOS-portal/        # Thin-Spine React 18 / TypeScript / Vite SPA & Control Center (src/components/system/)
│   ├── brainsOS-queue/         # Asynchronous FIFO task queue, SQLite/Memory backends & worker
│   ├── brainsOS-runner/        # Stateless runner adapter framework & EphemeralDockerRunnerClient
│   ├── brainsOS-skills/        # Hierarchical agent skills loader, validator & CLI
│   ├── brainsOS-telemetry/     # Observer/Observable bus, modular System API (system_api/) & SyntheticEnergyObserver
│   └── brainsOS-terminal/      # Operator CLI (`brainsos`) for status, chat, URLs, and Make lifecycle commands
├── scripts/                    # Idempotent operational shell scripts (domain-separated)
│   ├── lib/                    # Shared Bash helper library (common.sh, sourced with inline standalone fallbacks)
│   ├── setup/                  # Host, container, memory, network, and IMDS guard provisioning
│   ├── control/                # Lifecycle (bootstrap-env, generate-env, show-urls, reload-env, backup, update)
│   ├── verify/                 # Automated validation suites & shared helpers (helpers/ami_common.sh, compose_env.sh, browser_e2e.py)
│   └── apps/                   # Application deployment, preview servers, and rollback scripts
├── .env.example                # Canonical environment template (secrets never committed)
├── docker-compose.yml          # Root Compose topology & 9 isolated bridge networks (includes docker/compose/*)
├── Makefile                    # Standardized lifecycle commands (setup, up, down, test, lint, build-ami)
├── pyproject.toml              # Centralized Python tooling configuration (ruff, mypy, pytest)
├── AGENTS.md                   # Agent operating discipline & development protocols
└── SECURITY.md                 # Public security policy & threat disclosure
```

---

## 2. Python Package Ecosystem & Dependency Graph

```mermaid
graph TD
    classDef core fill:#23272f,stroke:#61dafb,stroke-width:2px,color:#fff;
    classDef worker fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#fff;
    classDef obs fill:#1e1e24,stroke:#a855f7,stroke-width:2px,color:#fff;
    classDef ext fill:#0f172a,stroke:#94a3b8,stroke-width:1px,color:#94a3b8;

    subgraph "Standalone Core Packages (packages/)"
        MEM["brainsOS-memory<br/>(OKF Engine, Purity Enforcer)"]:::core
        MAIL["brainsOS-mail<br/>(IMAP/SMTP/CalDAV Client)"]:::core
        TEL["brainsOS-telemetry<br/>(Observable Bus, Energy Calc)"]:::obs
        QUEUE["brainsOS-queue<br/>(FIFO WorkQueue, Backends)"]:::worker
        MCP["brainsOS-mcp<br/>(FastMCP Server & Registry)"]:::core
    end

    subgraph "External Clients & Gateway"
        HERMES["Hermes Agent<br/>(mcp.json stdio)"]:::ext
        CLAUDE["Claude Code / Cursor / IDE"]:::ext
        SGW["L7 Sandbox Gateway<br/>:4000/v1 & :4318"]:::ext
        LITELLM["LiteLLM Gateway<br/>:4000/v1"]:::ext
        MITM["Tool Egress Gateway<br/>:8082"]:::ext
        POSTFIX["Postfix / SOGo<br/>Mail & Groupware"]:::ext
    end

    MCP -->|exposes tools from| MEM
    MCP -->|exposes tools from| QUEUE
    MCP -->|exposes tools from| MAIL
    MCP -->|exposes tools from| TEL
    HERMES -->|JSON-RPC stdio| MCP
    CLAUDE -->|JSON-RPC stdio| MCP
    QUEUE -->|dispatches tasks to| WORKER["FIFOQueueWorker"]:::worker
    WORKER -->|emits task lifecycle events| TEL
    MEM -->|injected into runtime| WORKER
    MAIL -->|integrates with| POSTFIX
    WORKER -->|LLM completions| SGW
    SGW -->|allowlisted routes| LITELLM
    WORKER -->|HTTPS requests| MITM
```

### Package Summaries
1. **`brainsOS-agent`**: Asynchronous agent runtime SPI, dynamic persona (`SOUL.md`) resolution, sub-agent hierarchical prompt composition, OTLP helpers, and runtime worker integration.
2. **`brainsOS-appliance`**: Turnkey AWS Graviton ARM64 Golden AMI builder (Packer/SSM), host UFW/SSH hardening, IMDS/link-local/egress iptables guards, and warm-standby EBS scripts.
3. **`brainsOS-mail`**: Comprehensive email and calendar client for agent-human interaction, parsing multipart messages, attachments, and CalDAV scheduling events.
4. **`brainsOS-mcp`**: Dynamic Model Context Protocol (FastMCP) server exposing tools and capabilities across all brainsOS packages (`memory`, `queue`, `mail`, `telemetry`) via stdio with zero native Hermes tool injection and lean schema footprints (< 800 tokens).
5. **`brainsOS-memory`**: High-performance Open Knowledge Format (OKF) storage parser and purity validator. Rejects non-Markdown files (`.db`, `.py`, `.bin`) from the `/memories` mount and indexes active rules and working memory.
6. **`brainsOS-portal`**: Thin-Spine React 18 / TypeScript / Vite SPA and modular OS Control Center (`src/components/system/`) for first-boot setup, host PTY terminal, updates, and runner management.
7. **`brainsOS-queue`**: Asynchronous task queue supporting both in-memory and SQLite-backed persistence with concurrency control, task prioritization, retry mechanisms, and telemetry event hooks.
8. **`brainsOS-runner`**: Stateless runner adapter framework (Docker and HTTP adapters) and `EphemeralDockerRunnerClient` with dynamic agent manifest parsing and schema validation.
9. **`brainsOS-skills`**: Hierarchical agent skills loader, Pydantic validator, and `brainsos-skills` CLI for bundled planning and fleet skills.
10. **`brainsOS-telemetry`**: Decoupled Observer/Observable architecture, modular System API (`brainsos_telemetry.system_api`), and synthetic energy expenditure accounting ($mJ = ms \times 25.0 + tokens \times 80.0$).
11. **`brainsOS-terminal`**: Operator CLI (`brainsos`) providing appliance status, URL inspection, interactive chat, and Make lifecycle command dispatch.

---

## 3. The Two-Repository Architecture (Core Platform vs. Private Fleet Repository)

brainsOS enforces a clean architectural separation between the open-source platform core and private agent intellectual property:

1. **Open-Source Platform Core (`brainsOS` / `brainsOS.ai`)**:
   - The public execution harness, container topologies (`docker-compose.yml`), Python core packages (`packages/`), operational shell scripts (`scripts/`), and baseline configuration templates (`config/`).
   - Zero proprietary agent personas, confidential memories, or private client codebases are tracked in this repository.

2. **Private Fleet Repository (`BRAINSOS_DATA_DIR`)**:
   - Stores all private intellectual property, runtime state, and persistent data:
     - `agents/<tenant_id>/`: Canonical agent-centric partitions containing `SOUL.md`, `memories/` (pure OKF Markdown), `workspace/`, `subagents/`, and optional `apps/` (with legacy flat overrides `souls/`, `agent_memories/`, `agent_workspaces/`, `agent_apps/` also supported).
     - `settings/`: Dynamic multi-agent fleet manifests (`agents.yaml`, `runners.yaml`).
     - `control_plane/`: LiteLLM database, OpenBao Raft/TLS state, and operator configurations.
   - Initialized with `config/templates/data-repo.gitignore` to ignore binary caches, `.db`/`.sqlite` state, and process sockets while tracking all Markdown and YAML assets in Git.
   - Configured via `BRAINSOS_DATA_DIR` in `.env` (e.g. `BRAINSOS_DATA_DIR=/path/to/my-fleet-repo`).
   - Managed with automated git snapshots via `./scripts/control/snapshot-memories.sh` to commit and push memory changes to the private remote.

---

## 4. Rules of Engagement for External Agents & Contributors

Any autonomous agent or human developer working within this repository must adhere to the following mandatory protocols:

### Non-Negotiable Guardrails
1. **Memory Plane Purity (Rule 1)**: `/memories` is reserved strictly for human-auditable flat Markdown files. Never write databases, caches, or binaries to `/memories`.
2. **Inference Boundary (Rule 2)**: Agent containers must never connect directly to Ollama (`127.0.0.1:11434`) or attach to `brainsos-control-net`. All completions (`http://litellm:4000/v1`) and write-only OTLP telemetry (`http://lens:4318/v1/{traces,logs}`) route strictly through the zero-secret, read-only L7 `sandbox-gateway`.
3. **Container Sandboxing (Rule 4 & Rule 9)**: Agent sandboxes and warm runners execute unprivileged (`10001:10001`), drop all capabilities (`cap_drop: [ALL]`), enforce read-only root filesystems (`--read-only`, `--pids-limit=256`, `--security-opt no-new-privileges:true`), and never mount `/var/run/docker.sock`.
4. **Secret Protection (Rule 5 & Rule 10)**: Never commit secrets. Agent containers hold zero ambient credentials; tool egress credentials (GitHub tokens and search API keys) are injected in transit by `tool-egress-proxy` (`brainsos-agent-egress-proxy:8082`) backed by internal-TLS OpenBao AppRole.
5. **Database Isolation (Rule 6)**: The PostgreSQL control database (`brainsos-control-litellm-db`) exposes zero host port bindings and is accessible strictly over the isolated `brainsos-control-net` bridge network by containerized `litellm`.
6. **Separation of Build & Record (Rule 11)**: Experimental lab work and project narratives reside exclusively in `${BRAINSOS_DATA_DIR}/docs/lab-work/` inside the private fleet repository, owned by Claude. Coding agents must **never** read private fleet records for core requirements or commit them to the platform core.

### Operational Discipline
- **Script-First Validation**: Use repository scripts (`make test`, `make lint`, `./scripts/verify/*.sh`) rather than ad-hoc terminal overrides.
- **Declarative Manifest Authority**: Update `config/default_settings/agents.yaml` (or `${BRAINSOS_DATA_DIR}/settings/agents.yaml`), consumed dynamically by `brainsOS-agent` and `brainsOS-runner` without container rebuilds, and validate with `docker compose config -q` and `./scripts/verify/verify-fleet.sh`.
- **Pre-Commit Review Gate**: Never commit or push without user sign-off on the generated walkthrough document (`docs/YYYY-MM-DD-ticket<issue_number>.md` or `docs/epics/<epic-name>/YYYY-MM-DD-ticket<issue_number>.md`).
