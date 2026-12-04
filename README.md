# brainsOS: The Sovereign "Enterprise Agent in a Box" Appliance OS & Governance Runtime

[![Project Status: Active Alpha](https://img.shields.io/badge/Status-Active_Alpha-orange.svg)](https://brainsos.ai)
[![COHUMAIN ACSG: Tier 1 & 2 Drive](https://img.shields.io/badge/COHUMAIN_ACSG-Tier_1_%26_2_Drive-blue.svg)](#5-cohumain-acsg-conformance-roadmap--community-pr-drive)
[![Appliance Targets: AWS Graviton AMI | GX10 | Apple Silicon](https://img.shields.io/badge/Appliance-AWS_Graviton_AMI_%7C_GX10_%7C_Apple_Silicon-purple.svg)](#8-appliance-service-directory--deployment-targets)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-green.svg)](LICENSE)
[![PRs Welcome: COHUMAIN Controls](https://img.shields.io/badge/PRs_Welcome-COHUMAIN_Controls-brightgreen.svg)](.github/ISSUE_TEMPLATE/cohumain_control.md)

> **Safe, secure, private, and asynchronous. Stop renting multi-tenant SaaS agent black boxes—run your own single-tenant AI appliance in your AWS VPC or on your own bare-metal silicon.**

<div align="center">

**[⚡ Quickstart](#7-quickstart--getting-started)** • **[🗺️ Interactive Architecture](#interactive-html-reference-architecture-blueprints)** • **[🛡️ COHUMAIN Roadmap](#5-cohumain-acsg-conformance-roadmap--community-pr-drive)** • **[📦 Appliances (AWS & Edge)](#8-appliance-service-directory--deployment-targets)** • **[🤝 Contribute](#cohumain-community-pr-drive--how-to-contribute)**

**Website**: [brainsOS.ai](https://brainsos.ai) • **Initiative**: [Patterns at Scale](https://patternsatscale.com) • **Governance Standard**: [COHUMAIN ACSG](docs/cohumain/CONTROLS.md)

</div>

---

**brainsOS** is the open-source operating system and governance runtime for the **Balanced Reasoning & Agent Inference Node System (BRAINS)**—packaging **19 enterprise open-source services** across **9 isolated Docker bridge networks** into a turnkey, single-tenant **"Enterprise Agent in a Box" appliance**.

Whether deployed as a hardened **Ubuntu 24.04 ARM64 (AWS Graviton) Golden AMI** inside your own AWS account (powered by keyless **Amazon Bedrock** over IMDSv2) or run locally on **bare-metal ARM64 silicon** (**ASUS Ascent GX10 / NVIDIA GB10** and **Apple Silicon** workstations with loopback **Ollama / vLLM**), brainsOS gives you total ownership of your agents, memories, source control, network perimeter, and deterministic kill switches.

Governed by physics. Accountable down to the millijoule. Zero SaaS rent.

<details open>
<summary><strong>📑 Table of Contents (10 Core Sections)</strong></summary>

1. [Why a Sovereign Agent Appliance? Own Your Box — In Your AWS VPC or On Your Metal](#1-why-a-sovereign-agent-appliance-own-your-box--in-your-aws-vpc-or-on-your-metal)
   - [Two First-Class Sovereign Deployment Modes](#two-first-class-sovereign-deployment-modes)
   - [Sovereign brainsOS Appliance vs. Cloud-Rentier SaaS Platforms](#sovereign-brainsos-appliance-vs-cloud-rentier-saas-platforms)
   - [The Patterns at Scale Philosophy](#the-patterns-at-scale-philosophy)
2. [Core Architectural Capabilities](#2-core-architectural-capabilities)
3. [Out-of-the-Box Governance Stack (19 Embedded Services)](#3-out-of-the-box-governance-stack-19-embedded-services)
4. [The BRAINS Reference Architecture (L1–L7 Model)](#4-the-brains-reference-architecture-l1l7-model)
   - [Interactive HTML Reference Architecture Blueprints](#interactive-html-reference-architecture-blueprints)
5. [COHUMAIN ACSG Conformance Roadmap & Community PR Drive](#5-cohumain-acsg-conformance-roadmap--community-pr-drive)
   - [Tier 1 (Foundational) Conformance Tracker (8 Controls)](#tier-1-foundational-conformance-tracker-8-controls)
   - [Tier 2 (Managed) Conformance Tracker (+10 Controls, 18 Cumulative)](#tier-2-managed-conformance-tracker-10-controls-18-cumulative)
   - [COHUMAIN Community PR Drive & How to Contribute](#cohumain-community-pr-drive--how-to-contribute)
6. [Connection to Research: Project Millijoule (mJ)](#6-connection-to-research-project-millijoule-mj)
7. [Quickstart & Getting Started](#7-quickstart--getting-started)
   - [Prerequisites](#prerequisites)
   - [Option A: Launch Turnkey AWS ARM64 Appliance AMI](#option-a-launch-turnkey-aws-arm64-appliance-ami)
   - [Option B: Bootstrap on Bare-Metal Edge or Workstation Silicon](#option-b-bootstrap-on-bare-metal-edge-or-workstation-silicon)
8. [Appliance Service Directory & Deployment Targets](#8-appliance-service-directory--deployment-targets)
9. [Common Lifecycle Operations](#9-common-lifecycle-operations)
   - [Email → Agent Run → Reply](#email--agent-run--reply)
10. [Repository Directory Structure, Domain Setup & Governance](#10-repository-directory-structure-domain-setup--governance)
    - [Website-Style Repository & Domain Redirection (`brainsos.ai`)](#website-style-repository--domain-redirection-brainsosai)
    - [Repository Transition Notice](#repository-transition-notice)
    - [License & Governance](#license--governance)

</details>

---

> [!NOTE]
> ### 🚧 Project Status: Active Development (Alpha) & Open Certification Drive
> **brainsOS is an active open-source engineering project under rapid alpha development.**
> 
> The **COHUMAIN Agentic Cybersecurity Governance (ACSG)** controls catalog included in this repository represents our **architectural North Star and conformance roadmap**. While foundational baseline controls (deterministic kill switches, least-privilege host sandboxing, kernel IMDSv2 isolation, in-transit credential injection, and OKF memory purity) are operational today, full certification across **Tier 1 (8 controls)**, **Tier 2 (18 cumulative controls)**, and **Tier 3 (25 controls)** is an open, phased engineering effort. We publish our complete architecture, source code, and control mappings in the open to build transparently and invite [community PRs](#cohumain-community-pr-drive--how-to-contribute).

---

## 1. Why a Sovereign Agent Appliance? Own Your Box — In Your AWS VPC or On Your Metal

Most "agent platforms" force a false choice: either rent seats on a multi-tenant SaaS black box where someone else holds your prompts, memory graph, and API keys—or stitch together fragile local containers with zero network isolation, no SSO, and raw secrets sitting in `.env` files.

**brainsOS** takes a third path: a **hardened, single-tenant "Enterprise Agent in a Box" appliance** that you own end-to-end, engineered to run with 100% ARM64 container parity in your own AWS account or on your own physical hardware.

### Two First-Class Sovereign Deployment Modes

1. **☁️ Sovereign Cloud Appliance (AWS ARM64 Graviton AMI + Ambient Bedrock)**:
   - **Turnkey Golden AMI (`packages/brainsOS-appliance`)**: Pre-built from a clean Git tag via HashiCorp Packer (`make build-ami`) over AWS SSM Session Manager, gated by a fail-closed secret/key scanner and AWS Inspector vulnerability checks.
   - **Keyless Ambient Amazon Bedrock + Kernel IMDS & Egress Guard**: LiteLLM routes to **Amazon Bedrock** (Anthropic Claude, Amazon Nova, cross-region inference profiles) using the EC2 Instance Role over **IMDSv2**—**zero LLM API keys stored in `.env`**. Simultaneously, `scripts/setup/imds-guard.sh` enforces `DOCKER-USER` chains: `BRAINSOS-IMDS` permits *only* LiteLLM (and Caddy solely when `BRAINSOS_TLS_MODE=route53` DNS-01 ACME is active) to reach `169.254.169.254/32`, while `BRAINSOS-EGRESS` restricts `brainsos-internal-net` WAN egress exclusively to `tool-egress-proxy:8082`.
   - **First-Boot Identity Wizard, Auto-Disabling Break-Glass & Owner-Bound Cognito/ALB SSO**: First boot (`firstboot.sh`) generates unique per-instance credentials and a persisted 256-bit `BRAINSOS_DDNS_OWNER_SECRET` for keyed `_brainsos-owner.<fqdn>` Route 53 TXT claims, auto-disables `BRAINSOS_BREAKGLASS_ENABLED` after First-Boot Wizard credential setup or Cognito SSO completion unless re-enabled by an admin, and supports both a guided local **Superuser Wizard** (with self-hosted static Authentik login CSS) and fail-closed **AWS Cognito OIDC** (`AUTH_COGNITO_*`, requiring `email_verified`) or **AWS ALB JWT Pass-Through** (`AUTH_ALB_OIDC_ENABLED=true`, requiring explicit `AUTH_ALB_SIGNER_ARN`, `AUTH_ALB_ISSUER`, and `AUTH_ALB_TRUSTED_CIDRS`) that elevate the bound EBS volume owner (`BRAINSOS_USER_SUB`) across **Authentik SSO**, **SOGo Webmail**, **Gitea**, and **LiteLLM** (`proxy_admin`), with Let's Encrypt or keyless Route 53 DNS-01 TLS.
   - **Zero-Inbound-SSH Perimeter Lockdown**: UFW default-deny exposes only `80`/`443` via Caddy TLS. Port `22` is closed; operators manage the host via **AWS SSM** or the built-in browser **OS Control Center (`/#system`)** with an interactive **XTerm.js** host PTY, live APT security patch telemetry, and one-click unattended OS upgrades.
2. **⚡ Bare-Metal Edge & Workstation Appliance (ASUS Ascent GX10 / Apple Silicon / Linux)**:
   - **100% Local Inference & Hardware Serialization**: Runs offline or on-LAN on the **ASUS Ascent GX10** (NVIDIA GB10 Grace Blackwell Superchip, 128 GB unified LPDDR5x @ ~273 GB/s) or **Apple Silicon**, binding **Ollama / vLLM** strictly to host loopback (`127.0.0.1:11434`) while LiteLLM serializes completions (`max_parallel_requests: 1`) to prevent unified memory bus thrashing.
   - **Thermodynamic & Millijoule Accounting**: Tracks physical energy expenditure down to the millijoule (`mJ/tok`) via `packages/brainsOS-telemetry`, scaling reasoning workloads to match local power budgets and thermal limits.

### Sovereign brainsOS Appliance vs. Cloud-Rentier SaaS Platforms

| Capability / Dimension | 🏢 Cloud-Rentier SaaS Agent Platforms | 🛡️ Sovereign brainsOS Appliance (AWS AMI or Bare-Metal) |
|---|---|---|
| **Tenancy & Ownership** | Shared multi-tenant SaaS; per-seat fees, token markups & vendor lock-in | **100% Single-Tenant Appliance** — Run free on local silicon or as a private ARM64 Graviton AMI in your own AWS VPC |
| **Inference & Cloud IAM** | Static API keys pasted into third-party dashboards | **Ambient AWS Bedrock (IMDSv2 + `BRAINSOS-IMDS` iptables guard)** on AWS, or **loopback Ollama/vLLM** on bare metal |
| **Execution Topology** | Fragile synchronous HTTP/WebSocket loops that fail when tabs close | **Asynchronous by design** — Email-triggered (`Postfix`/`SOGo`) + persistent FIFO work queues (`packages/brainsOS-queue`) |
| **Memory & Source Control** | Opaque cloud vector stores and un-audited prompt databases | **Pure OKF Markdown** in `/memories` (`SEC-07`), versioned locally in embedded **Gitea (`/git/`)** + **VS Code (`/editor/`)** |
| **Tool & Egress Secrets** | Raw GitHub PATs and API keys injected into agent runtime containers | **Zero ambient container secrets** — Injected in transit by `brainsos-agent-egress-proxy:8082` (`SEC-02`) |
| **Perimeter & Host Access** | Public multi-tenant endpoints; no host-level inspection | **Single-origin TLS (`:443`) + Authentik SSO**; port 22 closed; browser **OS Control Center (`/#system`)** with XTerm.js PTY |
| **Runaway Containment** | Soft billing alerts after spend thresholds are already breached | **Deterministic Kill Switch (`SAF-02`)** — `make emergency-stop` halts containers and revokes virtual keys in `<5s` |
| **Governance & Auditability** | Proprietary black-box logs | **COHUMAIN ACSG 25-Control Anchor** + first-class **LiteLLM Lens** & **Langfuse v4** OpenTelemetry tracing (shared ClickHouse KeeperMap) |

### The Patterns at Scale Philosophy
Rooted in the *Patterns at Scale Manifesto*, brainsOS enforces a physical computing paradigm:

* **Computation Must Learn to Breathe with the Grid**: Scaling up when energy generation and ambient conditions afford it, scaling down when physical constraints demand it.
* **Energy Quotas Rather than Just Token Budgets**: Tying execution limits directly to battery reserves, solar generation curves, and ambient thermal saturation.
* **Accounting for Every Watt Down to the Millijoule**: Moving beyond theoretical model parameter counts to measure total thermodynamic cost per completed task.
* **Living with System Heat**: Treating compute as a responsive micro-utility, recycling thermal exhaust when possible, and curbing demands when the environment requires it.

---

## 2. Core Architectural Capabilities

```
┌────────────────────────────────────────────────────────┐
│                PROJECT MILLIJOULE (mJ)                 │
│    The Overarching Mission & Thermodynamic Research    │
│ (Solar orchestration, thermal sinks, waste heat reuse) │
├────────────────────────────────────────────────────────┤
│                         BRAINS                         │
│    Balanced Reasoning & Agent Inference Node System    │
│ (brainsOS.ai: ACSG governance runtime & kill switches) │
├────────────────────────────────────────────────────────┤
│                 PHYSICAL & SENSORY LAYER               │
│  AWS Graviton / GX10 GB10 • Microgrid Bus • Sensors    │
└────────────────────────────────────────────────────────┘
```

### 1. Asynchronous Message & Queue Execution
Replaces unpredictable synchronous agent loops with a decoupled queuing harness (`packages/brainsOS-queue`). Reasoning steps, tool executions, and multi-agent communications flow through strict asynchronous message brokers, enforcing backpressure, concurrency limits, and energy-aware job scheduling.

### 2. Deterministic Safety Circuit Breakers & Kill Switches
Translates ACSG agent safety into hard physical boundaries. If an autonomous agent diverges or enters an unconstrained loop, brainsOS drains or drops queue workers, cutting execution deterministically via `./scripts/control/emergency-stop.sh` or virtual key invalidation before cloud budgets spike, battery reserves collapse, or silicon reaches thermal limits.

### 3. Least-Privilege Host Sandboxing & Kernel IMDS Isolation
Enforces strict boundary isolation on both bare-metal silicon and AWS EC2. Agent turns execute in ephemeral per-tenant `docker run --rm` sandboxes (`EphemeralDockerRunnerClient`, `--user=10001:10001`, `--read-only`, `--tmpfs /tmp:rw,noexec,nosuid,size=128m`, `--cap-drop=ALL`, `--security-opt no-new-privileges:true`, `--pids-limit=256`, `--label brainsos.tenant=<tenant_id>`) mounting only that tenant's `/workspace` and `/memories`, blocking exposure of `/var/run/docker.sock`, and dropping instance metadata (`169.254.169.254/32`) via the Linux kernel `iptables` layer (`BRAINSOS-IMDS`).

### 4. Memory Plane Purity (Open Knowledge Format) & Local Git Versioning
Runtimes are ephemeral and disposable. Long-term agent knowledge is preserved exclusively in human-auditable flat-file Markdown notes using the Open Knowledge Format (OKF) via `packages/brainsOS-memory` and versioned in the appliance's embedded **Gitea** server (`operator/agent-box`). Binary indices, SQLite databases, and packages are strictly forbidden in `/memories` and reside in `/workspace`.

### 5. Dynamic Capabilities MCP Server (Zero Native Tool Injection)
Exposes agent tools across all domain packages dynamically via the Model Context Protocol (FastMCP) over `stdio` (`packages/brainsOS-mcp`). Eliminates prompt bloat and KV cache exhaustion on unified memory architectures by avoiding direct injection of custom tool definitions into native Hermes system prompts.

---

## 3. Out-of-the-Box Governance Stack (19 Embedded Services)

brainsOS unifies 19 enterprise-grade open-source components into a single, pre-wired appliance across isolated bridge networks:

| Component | Role in brainsOS Appliance | Governance & Security Boundary |
|---|---|---|
| **Thin-Spine Portal & OS Control Center** | Unified full-bleed workspace (`/`) + appliance administration (`/#system`) | Built-in First-Boot Superuser Wizard, interactive **XTerm.js** host PTY, APT security patch manager, runner/tool key manager, and universal update/rollback. |
| **[Authentik](https://goauthentik.io) & [Caddy](https://caddyserver.com)** | Single-origin TLS (`:443`) reverse proxy & Zero-Trust Forward-Auth IdP | Enforces single sign-on across every appliance UI (`authentik Admins` RBAC on `/editor/*`, `/efw/*`, `/runner*`, `/git/*`, OpenBao); supports internal Root CA, Let's Encrypt HTTP-01, and keyless Route 53 DNS-01 ACME. |
| **[LiteLLM](https://github.com/BerriAI/litellm) (`v1.109.1`)** | Token governance, virtual quotas, model routing, and external AI gateway (`https://api.<domain>/v1`) | Serializes requests (`max_parallel_requests: 1` local / `2` Bedrock) for unified memory buses; strictly detached onto `brainsos-control-net` + `brainsos-ingress-net`, mediated internally via the zero-secret L7 **`sandbox-gateway`** and exposed externally on `api.<domain>` with an inference-only L7 allowlist accepting **only** virtual keys (`sk-...`, `LITELLM_MASTER_KEY` & admin routes blocked with `403`). |
| **IMDSv2 & Egress Firewall (`imds-guard.sh`)** | Kernel-level EC2 metadata & WAN egress isolation (`packages/brainsOS-appliance`) | `DOCKER-USER` → `BRAINSOS-IMDS` allows LiteLLM (and Route 53 Caddy when active) to reach `169.254.169.254/32`, `BRAINSOS-EGRESS` routes `brainsos-internal-net` WAN egress strictly via `tool-egress-proxy:8082`, and `BRAINSOS-LINKLOCAL` drops `169.254.0.0/16` (incl. `169.254.170.2`) across all `brainsos-*-net` bridges (incl. `brainsos-sandbox-net`) and `docker0`. |
| **[LiteLLM Lens](https://github.com/BerriAI/lens) & [Langfuse v4](https://langfuse.com)** | Dual OpenTelemetry GenAI tracing & spend correlation (shared ClickHouse `26.2` + `KeeperMap`) | First-class embedded Lens UI (`/proxy/ui/?page=lens`, rootless `65532:65532` `:4318`) correlating agent/tool spans 1:1 with gateway spend via W3C `traceparent` (`LANGFUSE_SECRET_KEY` stripped from agent sandboxes). |
| **In-Transit Egress Proxy ([mitmproxy](https://mitmproxy.org))** | Outbound L7 firewall & multi-tenant credential injection (`:8081`/`:8082`) | Containers hold **zero ambient secrets**; `OpenBaoEgressAddon` fetches keys via internal-TLS OpenBao AppRole, enforces SNI/Host/DNS/post-connect `server_connected` peer-IP SSRF checks, mandates `v2.` HMAC `Proxy-Authorization` + fail-closed `GITHUB_ALLOWED_REPOS`, binds `mitmweb:8081` off `brainsos-sandbox-net`, and masks headers as `[INJECTED_OPENBAO_SECRET]`. |
| **[Postfix](https://www.postfix.org), [Dovecot](https://www.dovecot.org) & [SOGo](https://sogo.nu)** | Decoupled, auditable asynchronous email & CalDAV groupware backbone | Every inbound email triggers one checkpointed run and returns one reply—with `smtpd_sender_login_maps` anti-spoofing, `{SHA512-CRYPT}` sync, and `X-Caddy-Ingress-Token` protection. |
| **Operator IDE ([code-server](https://github.com/coder/code-server))** | Browser-based VS Code workspace (`/editor/`) behind `authentik Admins` RBAC | Pre-wired to `/data` (`operator/agent-box`) with workspace trust enabled and `/data/control_plane` + `/data/backups` masked via read-only `tmpfs`. |
| **Source Control ([Gitea](https://about.gitea.com))** | Embedded self-hosted Git server (`/git/`) with `authentik Admins` reverse-proxy SSO | Automatically seeded with `operator/agent-box` (`main` & `initial-setup` branches) with random secrets and Caddy-only `REVERSE_PROXY_TRUSTED_PROXIES`. |

---

## 4. The BRAINS Reference Architecture (L1–L7 Model)

### Interactive HTML Reference Architecture Blueprints

Explore the complete appliance architecture, 9 isolated Docker bridge networks, and embedded services in our self-contained, zero-dependency interactive HTML engineering blueprints located in [`docs/`](docs/):

| Interactive Blueprint | Views & Engineering Schematics Included | Launch / Inspect |
|---|---|---|
| **1. [Appliance Reference Architecture & Network Topology](docs/brainsos-reference-architecture.html)**<br/>*(`docs/brainsos-reference-architecture.html`)* | **5-Tab Keynote & Audit Deck**:<br/>• `01` **SVG-Wired Network Topology**: Animated, filterable live traffic flows across `ingress-net`, `internal-net`, `sandbox-net`, `control-net`, `ide-net`, `telemetry-net` & host loopback<br/>• `02` **Clean Reference Blueprint**: L1–L7 security zones & appliance perimeter<br/>• `03` **Embedded Product Stack (18)**: Deep-dive wiring cards for every service<br/>• `04` **Zero-Trust Reachability Matrix**: Interactive container-to-container allow/mediate/block firewall grid<br/>• `05` **Storage & Silicon Physics**: Two-Repository Architecture, Gitea `/data` tracking & LPDDR5x serialization | **[🌐 Launch Interactive Deck in Browser](https://htmlpreview.github.io/?https://github.com/patternsatscale/brainsOS.ai/blob/main/docs/brainsos-reference-architecture.html)**<br/>• [View HTML Source in Repo](docs/brainsos-reference-architecture.html) |
| **2. [Enterprise Network Bus & NIC Matrix Schematics](docs/brainsos-network-architecture-diagram.html)**<br/>*(`docs/brainsos-network-architecture-diagram.html`)* | **3-Mode Orthogonal Vector Schematics**:<br/>• `01` **Reference Architecture Schematic**: Enterprise "AI in a Box" security zones & orthogonal data paths<br/>• `02` **Network Bus & NIC Matrix Diagram**: L2/L3 switch-fabric & container virtual NIC attachment matrix across all isolated bridge subnets + loopback<br/>• `03` **Side-by-Side / Print Both**: Poster & architecture review mode | **[🌐 Launch Network Schematic in Browser](https://htmlpreview.github.io/?https://github.com/patternsatscale/brainsOS.ai/blob/main/docs/brainsos-network-architecture-diagram.html)**<br/>• [View HTML Source in Repo](docs/brainsos-network-architecture-diagram.html) |

```mermaid
graph TD
    classDef l7 fill:#1e1b4b,stroke:#818cf8,stroke-width:2px,color:#fff;
    classDef l6 fill:#0f172a,stroke:#38bdf8,stroke-width:2px,color:#fff;
    classDef l5 fill:#14532d,stroke:#4ade80,stroke-width:2px,color:#fff;
    classDef l4 fill:#701a75,stroke:#f472b6,stroke-width:2px,color:#fff;
    classDef l3 fill:#7c2d12,stroke:#fb923c,stroke-width:2px,color:#fff;
    classDef l2 fill:#334155,stroke:#94a3b8,stroke-width:2px,color:#fff;
    classDef l1 fill:#18181b,stroke:#a1a1aa,stroke-width:2px,color:#fff;

    subgraph "L7: Single-Origin TLS Ingress, SSO, OS Control Center & IDE"
        CADDY["Caddy TLS Proxy + Authentik SSO<br/>(:443 Single-Origin Gate)"]:::l7
        PORTAL["Thin-Spine Portal & OS Control Center<br/>(/ & /#system + XTerm.js PTY)"]:::l7
        EDITOR["Operator IDE (VS Code) + Gitea<br/>(/editor/ :8443 & /git/ :3000)"]:::l7
        SOGO["SOGo / Postfix / Dovecot<br/>(/mail/ :20000)"]:::l7
    end

    subgraph "L6: Autonomous Agent Execution Plane (Ephemeral Sandboxes & Warm Runners)"
        RUNNER["Ephemeral Per-Tenant Sandboxes (brainsos-sandbox-net)<br/>(docker run --rm, 10001:10001, --read-only)"]:::l6
        WARM["Shared Warm Runners (brainsos-internal-net)<br/>(runner-hermes :8642/:9119, runner-openai :8002, runner-claude :8001)"]:::l6
        PROFILES["Declarative Tenant Profiles (config/default_settings/agents.yaml)<br/>(terrastella • marvin • bawtford • ping • claude • gpt)"]:::l6
    end

    subgraph "L5: Memory Plane & Tool Sandboxing"
        MEM["OKF Memory Engine<br/>(/memories - pure Markdown)"]:::l5
        QUEUE["Async WorkQueue & Worker<br/>(packages/brainsOS-queue)"]:::l5
        TEL["Telemetry Bus & mJ Calc<br/>(packages/brainsOS-telemetry)"]:::l5
        MCP["FastMCP Tool Server<br/>(packages/brainsOS-mcp)"]:::l5
    end

    subgraph "L4: Routing, Security & ACSG Control Plane"
        SGW["L7 Sandbox Gateway (:4000 / :4318)<br/>(Zero-Secret Read-Only Allowlist)"]:::l4
        LITELLM["LiteLLM Gateway (:4000)<br/>(Control + Ingress Nets Only)"]:::l4
        MITM["Tool Egress Gateway (:8082)<br/>(In-Transit Credential Injection)"]:::l4
        DB["Control DB<br/>(PostgreSQL - Isolated)"]:::l4
    end

    subgraph "L3: Inference Plane (Local Loopback or Ambient AWS Bedrock)"
        OLLAMA["Host Ollama / vLLM (127.0.0.1:11434)<br/>or Ambient AWS Bedrock (IMDSv2 + BRAINSOS-IMDS Guard)"]:::l3
    end

    subgraph "L2: Virtualization & 9 Isolated Bridge Networks"
        NET_INGRESS["brainsos-ingress-net"]:::l2
        NET_INTERNAL["brainsos-internal-net"]:::l2
        NET_SANDBOX["brainsos-sandbox-net (internal: true)"]:::l2
        NET_CONTROL["brainsos-control-net"]:::l2
        NET_SECRETS["brainsos-secrets-net"]:::l2
        NET_AUTH["brainsos-auth-net"]:::l2
        NET_MAIL["brainsos-mail-net"]:::l2
        NET_IDE["brainsos-ide-net"]:::l2
        NET_TELEMETRY["brainsos-telemetry-net"]:::l2
    end

    subgraph "L1: Sovereign Hardware & Appliance Layer"
        HW["AWS ARM64 Graviton AMI • ASUS Ascent GX10 (NVIDIA GB10) • Apple Silicon<br/>Unified Memory Bus • Hardware Serializer • Packer/SSM Lifecycle"]:::l1
    end

    CADDY -->|routes to| PORTAL
    CADDY -->|routes to| RUNNER
    CADDY -->|routes to| EDITOR
    CADDY -->|routes to| SOGO

    RUNNER -->|executes via| QUEUE
    QUEUE -->|emits mJ & OTel spans| TEL
    RUNNER -->|loads notes from| MEM
    RUNNER -->|L7 inference/OTLP| SGW
    SGW -->|allowlisted paths| LITELLM
    RUNNER -->|outbound internet| MITM

    LITELLM -->|serializes requests| OLLAMA
    LITELLM -->|persists keys/spend| DB
    OLLAMA -->|runs on| HW
```

``` text
┌─────────────────────────────────────────────────────────────────────────────┐
│ L7: Communications, UX, OS Control Center & Operator IDE                    │
│     - Single-Origin TLS Ingress: Caddy (:80/:443) + Authentik Forward-Auth  │
│     - Thin-Spine Portal & OS Control Center: / & /#system (XTerm.js PTY)    │
│     - Messaging Daemons: Postfix SMTP, Dovecot IMAP, SOGo Webmail          │
│     - Operator IDE & SCM: VS Code (/editor/ :8443) + Gitea (/git/ :3000)    │
├─────────────────────────────────────────────────────────────────────────────┤
│ L6: Agent Execution Plane (Ephemeral Per-Tenant Runners & Dynamic Profiles) │
│     - Ephemeral Sandboxes (`docker run --rm`, 10001:10001, --read-only)     │
│     - Dynamic Manifest Registry: config/default_settings/{agents,runners}   │
│     - Asynchronous Agent Core SPI: packages/brainsOS-agent                  │
│     - Agent-Centric Storage: data/agents/<tenant>/ (SOUL, memories, work)   │
├─────────────────────────────────────────────────────────────────────────────┤
│ L5: Memory Plane & Tool Sandbox                                             │
│     - Standalone Packages: packages/brainsOS-memory/, brainsOS-queue/, etc. │
│     - Telemetry & Energy Accounting: packages/brainsOS-telemetry/           │
│     - Agent-Centric Partitions: ./data/agents/<id>/ (SOUL, memories, ws)    │
│     - Local Git Versioning: Gitea operator/agent-box tracks /data state     │
├─────────────────────────────────────────────────────────────────────────────┤
│ L4: Routing, Secrets & ACSG Control Plane                                   │
│     - L7 Sandbox Gateway (`sandbox-gateway`): zero-secret read-only Caddy   │
│       allowlisting /v1/{chat/completions,completions,responses,embeddings,    │
│       models} (:4000) & write-only OTLP POST /v1/{traces,logs} (:4318)      │
│     - LiteLLM Gateway (:4000): strictly on control + ingress nets (detached)│
│     - Hardware Serialization: max_parallel_requests: 1 (GX10) / 2 (Bedrock) │
│     - OpenBao Secret Manager: internal TLS (:8200), seal outside /data      │
│     - Tool Egress Proxy: OpenBaoEgressAddon (Proxy-Auth + SSRF + SNI/peer)  │
│     - Control Plane DB: brainsos-control-litellm-db (PostgreSQL, isolated)  │
├─────────────────────────────────────────────────────────────────────────────┤
│ L3: Inference Plane (Dual Sovereign Modes)                                  │
│     - Bare-Metal Mode: Host Ollama / vLLM bound to loopback (127.0.0.1:11434)│
│     - AWS Appliance Mode: Ambient Amazon Bedrock via EC2 IMDSv2 IAM Role    │
│     - Kernel Guard: BRAINSOS-IMDS + BRAINSOS-EGRESS + BRAINSOS-LINKLOCAL    │
├─────────────────────────────────────────────────────────────────────────────┤
│ L2: Virtualization & 9 Isolated Bridge Networks                             │
│     - brainsos-ingress-net (Caddy -> Service ports & Authentik SSO gates)   │
│     - brainsos-internal-net (Warm runners & egress proxy; no LiteLLM/SSO)   │
│     - brainsos-sandbox-net (internal: true; ephemeral sandboxes -> gateway) │
│     - brainsos-control-net (Isolates LiteLLM DB & OpenBao Raft control bus) │
│     - brainsos-secrets-net (Isolates OpenBao <-> tool-egress-proxy AppRole) │
│     - brainsos-auth-net (Isolates Authentik server, worker, DB & Redis)     │
│     - brainsos-mail-net (Isolates SOGo DB/webmail <-> mail-server backend)  │
│     - brainsos-ide-net (Isolates Operator VS Code IDE & Gitea SCM)          │
│     - brainsos-telemetry-net (Langfuse v4, ClickHouse, Redis, MinIO bus)    │
├─────────────────────────────────────────────────────────────────────────────┤
│ L1: Hardware, Cloud Appliance & Physical Plane                              │
│     - AWS Cloud Appliance: Ubuntu 24.04 ARM64 Graviton Golden AMI (Packer)  │
│     - Bare-Metal Target: ASUS Ascent GX10 (NVIDIA GB10 ARM64, unified memory)│
│     - Development Workstation: Apple Silicon macOS (native ARM64 parity)    │
│     - Microgrid & Power Bus: DC shunts, Battery Management, Solar telemetry │
├─────────────────────────────────────────────────────────────────────────────┤
│ Cross-Cutting: Observability & Operational Safety                           │
│     - Decoupled Langfuse v4 + OpenTelemetry distributed thread tracing      │
│     - Universal update engine & rollback (make update / backup.sh)          │
│     - Granular emergency kill-switch (make emergency-stop)                  │
└─────────────────────────────────────────────────────────────────────────────┘
```

---

## 5. COHUMAIN ACSG Conformance Roadmap & Community PR Drive

brainsOS is engineered as the open-source reference harness for **COHUMAIN certification**, operationalizing the 25-control **Agentic Governance & Security Controls (AGSC v1.0.0)** standard developed jointly by **[COHUMAIN Labs](https://www.cohumain.ai/research)** (responsible-AI research) and **[SafeAlign AI](https://safealignai.io/)** (enterprise agent governance and security).

The complete, canonical 25-control catalog and regulatory crosswalks (EU AI Act, NIST AI RMF, ISO 42001, MITRE ATLAS, MITRE ATT&CK, MIT AI Risk) are maintained directly in [`docs/cohumain/`](docs/cohumain/) under [CC BY 4.0](docs/cohumain/LICENSE). See [`docs/cohumain/conformance.md`](docs/cohumain/conformance.md) for the graduated conformance tiers.

### Tier 1 (Foundational) Conformance Tracker (8 Controls)

**Tier 1 (Foundational)** is the minimum bar for any production autonomous agent—covering core safety, autonomy boundaries, least-privilege identity, and observability that prevent the highest-severity, fastest-moving failures:

| Control ID | Pillar | Control Name & Specification | Status | brainsOS Implementation Plane & Verification Evidence |
|---|---|---|---|---|
| **[`SAF-01`](docs/cohumain/CONTROLS.md#saf-01-autonomous-system-oversight)** | 🛡️ Safety | [Autonomous System Oversight](docs/cohumain/CONTROLS.md#saf-01-autonomous-system-oversight) | 🟡 In Progress | Langfuse v4 OpenTelemetry distributed traces (`packages/brainsOS-telemetry`) & unified email thread traces. *Seeking PRs: automated `≥5` deviation threshold alerting.* |
| **[`SAF-02`](docs/cohumain/CONTROLS.md#saf-02-emergency-stop--containment-kill-switch)** | 🛡️ Safety | [Emergency Stop & Containment (Kill Switch)](docs/cohumain/CONTROLS.md#saf-02-emergency-stop--containment-kill-switch) | 🟢 Operational | Single-command halt (`make emergency-stop` / `./scripts/control/emergency-stop.sh`), `/v1/runs/{id}/stop` cancellation, and LiteLLM virtual key revocation. |
| **[`SAF-03`](docs/cohumain/CONTROLS.md#saf-03-content-safety--misuse-prevention)** | 🛡️ Safety | [Content Safety & Misuse Prevention](docs/cohumain/CONTROLS.md#saf-03-content-safety--misuse-prevention) | ⚪ Seeking PRs | *Seeking PRs (`cohumain:tier1`): inline input/output safety guardrails in `config/litellm/` (or Bedrock Guardrails) and pre-deployment jailbreak test suite.* |
| **[`ALN-01`](docs/cohumain/CONTROLS.md#aln-01-autonomy-boundary-control)** | 🎯 Alignment | [Autonomy Boundary Control](docs/cohumain/CONTROLS.md#aln-01-autonomy-boundary-control) | 🟢 Operational | Declarative agent action space (`config/default_settings/agents.yaml`), scoped FastMCP tools (`packages/brainsOS-mcp`), and serialized runs (`max_concurrent_runs: 1`). |
| **[`ALN-02`](docs/cohumain/CONTROLS.md#aln-02-human-oversight--intervention)** | 🎯 Alignment | [Human Oversight & Intervention](docs/cohumain/CONTROLS.md#aln-02-human-oversight--intervention) | 🟡 In Progress | Asynchronous email-first human review (`Postfix`/`SOGo`), Operator IDE (`code-server`), and Gitea PR workflow. *Seeking PRs: high-impact tool approval gates.* |
| **[`SEC-02`](docs/cohumain/CONTROLS.md#sec-02-agent-identity--least-privilege-authorization)** | 🔒 Security | [Agent Identity & Least-Privilege Authorization](docs/cohumain/CONTROLS.md#sec-02-agent-identity--least-privilege-authorization) | 🟢 Operational | Per-tenant virtual keys, unprivileged sandboxes (`10001:10001`, `cap_drop: [ALL]`), `BRAINSOS-IMDS` kernel guard (`imds-guard.sh`), and IP-pinned in-transit token injection (`verify-egress-token-injection.sh`). |
| **[`SEC-03`](docs/cohumain/CONTROLS.md#sec-03-prompt-injection--adversarial-input-defense)** | 🔒 Security | [Prompt Injection & Adversarial Input Defense](docs/cohumain/CONTROLS.md#sec-03-prompt-injection--adversarial-input-defense) | 🟡 In Progress | Egress proxy boundary filtering (`:8082`) and sub-agent code/output sanitization. *Seeking PRs: inbound email & context prompt-injection classifiers.* |
| **[`SEC-04`](docs/cohumain/CONTROLS.md#sec-04-observability-anomaly-detection--incident-response)** | 🔒 Security | [Observability, Anomaly Detection & Incident Response](docs/cohumain/CONTROLS.md#sec-04-observability-anomaly-detection--incident-response) | 🟡 In Progress | Per-call Langfuse v4 OTel spans and `mitmweb` egress flow inspection (`:8081`). *Seeking PRs: automated behavioral anomaly rules and IR drill scripts.* |

### Tier 2 (Managed) Conformance Tracker (+10 Controls, 18 Cumulative)

**Tier 2 (Managed)** adds governance, provenance, multi-agent coordination security, memory lifecycle protection, and proactive red-teaming—appropriate for material or customer-facing autonomous systems (requires all 8 Tier 1 controls plus the 10 controls below):

| Control ID | Pillar | Control Name & Specification | Status | brainsOS Implementation Plane & Verification Evidence |
|---|---|---|---|---|
| **[`SAF-04`](docs/cohumain/CONTROLS.md#saf-04-output-factual-accuracy--anti-hallucination)** | 🛡️ Safety | [Output Factual Accuracy & Anti-Hallucination](docs/cohumain/CONTROLS.md#saf-04-output-factual-accuracy--anti-hallucination) | ⚪ Seeking PRs | *Seeking PRs (`cohumain:tier2`): groundedness benchmarks and automated OKF source citation verification for agent outputs.* |
| **[`SAF-05`](docs/cohumain/CONTROLS.md#saf-05-ai-output-monitoring--safeguards)** | 🛡️ Safety | [AI Output Monitoring & Safeguards](docs/cohumain/CONTROLS.md#saf-05-ai-output-monitoring--safeguards) | ⚪ Seeking PRs | *Seeking PRs (`cohumain:tier2`): runtime output drift/harm monitors and human-gate triggers prior to external action.* |
| **[`ALN-05`](docs/cohumain/CONTROLS.md#aln-05-output-labeling--action-attribution)** | 🎯 Alignment | [Output Labeling & Action Attribution](docs/cohumain/CONTROLS.md#aln-05-output-labeling--action-attribution) | 🟢 Operational | Mandatory agent attribution headers, `Co-authored-by` Git trailers, and tenant-scoped email/commit identity (`AGENTS.md`). |
| **[`GOV-01`](docs/cohumain/CONTROLS.md#gov-01-data-provenance--input-integrity)** | ⚖️ Governance | [Data Provenance & Input Integrity](docs/cohumain/CONTROLS.md#gov-01-data-provenance--input-integrity) | 🟡 In Progress | Git-backed OKF Markdown memory lineage (`./scripts/control/snapshot-memories.sh`) and embedded Gitea (`operator/agent-box`) versioning. *Seeking PRs: cryptographic input integrity checks.* |
| **[`GOV-02`](docs/cohumain/CONTROLS.md#gov-02-ai-change-governance)** | ⚖️ Governance | [AI Change Governance](docs/cohumain/CONTROLS.md#gov-02-ai-change-governance) | 🟢 Operational | Declarative manifests (`agents.yaml`), versioned `SOUL.md` personas in Gitea, universal rollback (`make update`), fail-closed AMI staging (`make build-ami`), and CI pre-commit gates. |
| **[`GOV-05`](docs/cohumain/CONTROLS.md#gov-05-model-evaluation)** | ⚖️ Governance | [Model Evaluation](docs/cohumain/CONTROLS.md#gov-05-model-evaluation) | ⚪ Seeking PRs | *Seeking PRs (`cohumain:tier2`): pre-deployment model evaluation harness (quality, robustness, and latency/mJ benchmarks across Ollama & Bedrock routes).* |
| **[`SEC-01`](docs/cohumain/CONTROLS.md#sec-01-multi-agent-coordination-security)** | 🔒 Security | [Multi-Agent Coordination Security](docs/cohumain/CONTROLS.md#sec-01-multi-agent-coordination-security) | 🟢 Operational | Decoupled supervisor/sub-agent personas (`brainsos_agent.souls.resolve_soul`), cross-tenant storage isolation, and queue-mediated messaging (`./scripts/verify/verify-fleet.sh`). |
| **[`SEC-05`](docs/cohumain/CONTROLS.md#sec-05-ai-threat-modeling)** | 🔒 Security | [AI Threat Modeling](docs/cohumain/CONTROLS.md#sec-05-ai-threat-modeling) | 🟢 Operational | L1–L7 architectural threat model ([`SECURITY.md`](SECURITY.md), [`docs/reference-architecture-tenets.md`](docs/reference-architecture-tenets.md), [`docs/brainsos-reference-architecture.html`](docs/brainsos-reference-architecture.html)) mapped to MITRE ATLAS & ATT&CK. |
| **[`SEC-06`](docs/cohumain/CONTROLS.md#sec-06-ai-security-testing--red-teaming)** | 🔒 Security | [AI Security Testing & Red-Teaming](docs/cohumain/CONTROLS.md#sec-06-ai-security-testing--red-teaming) | ⚪ Seeking PRs | *Seeking PRs (`cohumain:tier2`): automated adversarial red-teaming and prompt-injection regression harness under `scripts/verify/`.* |
| **[`SEC-07`](docs/cohumain/CONTROLS.md#sec-07-memory--context-lifecycle-security)** | 🔒 Security | [Memory & Context Lifecycle Security](docs/cohumain/CONTROLS.md#sec-07-memory--context-lifecycle-security) | 🟢 Operational | Strict OKF Markdown memory purity engine (`packages/brainsOS-memory`, `./scripts/verify/verify-memories.sh`) rejecting binaries, DBs, and caches from `/memories`. |

> **Tier 3 (Assured — 25 Total Controls)**: Adds `ALN-03` ([Decision Interpretability](docs/cohumain/CONTROLS.md#aln-03-decision-interpretability)), `ALN-04` ([Model Explainability](docs/cohumain/CONTROLS.md#aln-04-model-explainability)), `GOV-03` ([Third-Party & Supply-Chain Oversight](docs/cohumain/CONTROLS.md#gov-03-third-party--supply-chain-oversight)), `GOV-04` ([Model Training Governance](docs/cohumain/CONTROLS.md#gov-04-model-training-governance)), `GOV-06` ([Model Continuous Improvement & Drift Management](docs/cohumain/CONTROLS.md#gov-06-model-continuous-improvement--drift-management)), `GOV-07` ([AI Lifecycle & Registry Management](docs/cohumain/CONTROLS.md#gov-07-ai-lifecycle--registry-management)), and `GOV-08` ([Environmental & Carbon Governance](docs/cohumain/CONTROLS.md#gov-08-environmental--carbon-governance) — active in `packages/brainsOS-telemetry`).

### COHUMAIN Community PR Drive & How to Contribute

We are running an open community engineering drive to reach **100% automated verification across Tier 1 (8 controls) and Tier 2 (18 cumulative controls)**. Every control in brainsOS is backed by real code, declarative config, and an idempotent verification script in `scripts/verify/`.

1. **Pick a Control (`🟡 In Progress` or `⚪ Seeking PRs`)**:
   - Browse open issues filtered by community contribution labels:
     - `cohumain:tier1` — Foundational safety, boundary, and security controls (`SAF-01`..`03`, `ALN-01`..`02`, `SEC-02`..`04`).
     - `cohumain:tier2` — Managed governance, evaluation, and red-team controls (`SAF-04`..`05`, `ALN-05`, `GOV-01`..`02`, `GOV-05`, `SEC-01`, `SEC-05`..`07`).
     - `good-first-issue` — Self-contained verification scripts (`scripts/verify/verify-*.sh`), pytest suites, or LiteLLM/mitmproxy rules ideal for new contributors.
2. **Open or Claim a Control Issue**:
   - Use our dedicated **[COHUMAIN Control Implementation & Verification Issue Template](.github/ISSUE_TEMPLATE/cohumain_control.md)** to specify the Control ID, threat mitigated, BRAINS L1–L7 implementation plane, and audit evidence.
3. **Build & Verify with Script-First Discipline**:
   - Follow [`CONTRIBUTING.md`](CONTRIBUTING.md) and [`AGENTS.md`](AGENTS.md): codify checks in `scripts/verify/` or `packages/`, run `make test && make lint`, and submit a Pull Request referencing the control ID (e.g., `[#123] feat(governance): implement SAF-03 LiteLLM content safety guardrails`).

---

## 6. Connection to Research: Project Millijoule (mJ)

**brainsOS** is the general-purpose, open-source platform that powers **Project Millijoule (mJ)**, an overarching research initiative and living laboratory operated by Patterns at Scale.

While brainsOS provides the open-source software harness, Project mJ investigates the outer physical boundaries of environment-aware computation:
* **Power-Adaptive Reasoning**: Dynamically scaling reasoning depth and model parameter sizes against real-time solar generation curves and battery state-of-charge.
* **Heat-Aware Compute Scheduling (Digital Boilers)**: Treating processors as responsive thermal micro-utilities, batching background reasoning to supplement living-space heating during cold hours.
* **Thermal Characterization Lab**: First-law open-loop flow calorimetry measuring empirical heat dissipation against electrical draw to calculate the true millijoules expended per generated token (`mJ/tok`).

> [!NOTE]
> **Data Demarcation**: Project mJ's living-space sensory feeds, continuous-flow calorimetry logs, proprietary agent personas, and private memory trees remain unshared. brainsOS is the reusable open-source tooling.

---

## 7. Quickstart & Getting Started

### Prerequisites

| Component | Minimum Requirement | Recommended / Notes |
|---|---|---|
| **Operating System** | Ubuntu 24.04 LTS ARM64 (AWS Graviton / DGX OS) or macOS 14+ (Apple Silicon) | Debian 12+ / Ubuntu 24.04 x86_64 or ARM64 compatible |
| **Container Engine** | Docker Engine 24.0+ & Docker Compose v2 (`docker compose`) | Pre-installed & pre-baked on the AWS Golden AMI |
| **Host Tooling** | `bash` 4+, `curl`, `git`, `jq`, `python3` (3.10+), `python3-venv` | Handled automatically by `setup-host.sh` / AMI `provision.sh` |
| **Unified Memory / Instance** | 16 GB RAM minimum (`t4g.2xlarge` / `m7g.2xlarge` on AWS) | 128 GB Unified LPDDR5x (ASUS Ascent GX10 GB10) or Apple Silicon |
| **Inference Engine** | Ambient AWS Bedrock (via EC2 IAM Role) or Local Ollama / vLLM | NVIDIA CUDA 12+ & `nvidia-container-toolkit` for local GPU acceleration |

---

### Option A: Launch Turnkey AWS ARM64 Appliance AMI

To run brainsOS as a hardened, single-tenant cloud appliance in your own AWS VPC (see [`packages/brainsOS-appliance/README.md`](packages/brainsOS-appliance/README.md) for full details):

1. **Attach the Least-Privilege Instance Role**:
   Launch our Ubuntu 24.04 ARM64 Golden AMI (or build your own via `make build-ami ARGS="--ref v0.5.1"` for a clean-room baseline, or `make build-ami ARGS="--incremental --ref v0.5.1"` for ~5 min delta builds) with an EC2 IAM Instance Profile attached to [`packages/brainsOS-appliance/iam/instance-policy.json`](packages/brainsOS-appliance/iam/instance-policy.json) (grants keyless **Amazon Bedrock** invoke + **AWS SSM Session Manager** with zero inbound SSH port `22`).
2. **First-Boot Identity Wizard (One-Time Bootstrap Token)**:
   - Open `https://<public-ip-or-dns>/` in your browser.
   - Enter your **EC2 Instance ID** (`i-0123456789abcdef0`) as the one-time pre-wizard **Bootstrap Token** to unlock the First-Boot Identity Wizard (permanently disabled once the wizard completes or is dismissed; Linux OS `admin` password login is locked via `passwd -l admin` and Authentik's `admin` bootstrap password is independently randomized in `.env`).
   - Complete the **First-Boot Identity Wizard** to set your Appliance Unit Name, external domain/FQDN (e.g., `<username>.aws.cloud.brainsos.ai`), and provision your named **Superuser** across Authentik SSO, SOGo Webmail, Gitea (`/git/`), and LiteLLM.
3. **Optional — Dynamic Fleet DNS via EC2 User Data (`30+` Instances, Zero Elastic IPs) or Post-Boot BYOD**:
   ```ini
   # Supply in EC2 Launch Template / Instance User Data (auto-updates Route 53 A record on every boot/reboot/resume
   # and streamlines the First-Boot Wizard to Superuser + Unit Name setup while preserving Let's Encrypt SSL):
   BRAINSOS_DOMAIN=alice.demo.myorg.com
   BRAINSOS_ROUTE53_ZONE_ID=Z0123456789ABCDEFG
   ```
   ```bash
   # Or configure interactively post-boot via AWS SSM Session Manager / browser XTerm.js PTY (/#system):
   make set-domain ARGS="--domain brainsos.myorg.com --email ops@myorg.com --dns route53"
   ```

---

### Option B: Bootstrap on Bare-Metal Edge or Workstation Silicon

#### 1. Clone the Repository & Configure Environment
```bash
git clone https://github.com/patternsatscale/brainsOS.git
cd brainsOS

# Bootstrap environment: copies .env, creates data directories, installs virtualenv & packages
make setup

# Generate cryptographically secure passwords, configure domains/URLs, and reload services
make env

# Display all service URLs, credentials, and automatically synchronize /etc/hosts
make urls
```

##### Decoupled Private Fleet Mode (Two-Repository Architecture)
By default, runtime data resides locally in `./data` (and is automatically tracked by the embedded **Gitea** `operator/agent-box` repository on appliances). To keep proprietary agent intellectual property, OKF memories, custom personas, and fleet manifests in an external private Git repository:
1. Clone or initialize your private fleet repo (e.g., at `/path/to/my-fleet-repo` using template `config/templates/data-repo.gitignore`).
2. Set `BRAINSOS_DATA_DIR=/path/to/my-fleet-repo` in `.env`.
3. Container volumes, Python core packages, and scripts will automatically bind to your private repository. Run `./scripts/control/snapshot-memories.sh` to take automated Git snapshots and push them directly to your private remote.

#### 2. Run Host Baseline Setup
Execute the idempotent setup script to audit system permissions, install dependencies, configure native loopback inference (Ollama), and seed the default model:
```bash
./scripts/setup/setup-host.sh --pull-model
```

#### 3. Initialize Memory Plane & Build Agent Sandbox
Provision the pure Open Knowledge Format (OKF) storage directories and build the unprivileged agent sandbox:
```bash
./scripts/setup/setup-memories.sh
./scripts/setup/setup-hermes.sh
```

#### 4. Start Host Control Plane
Launch the host-side inference runtime (`ollama` on `127.0.0.1:11434`), LiteLLM proxy gateway (`:4000`), and dynamic PostgreSQL persistence:
```bash
./scripts/control/start-control-plane.sh start
./scripts/control/start-control-plane.sh status
```

#### 5. Launch Appliance Container Cluster
Start the ingress proxy, database, Operator IDE, Gitea, messaging daemons, and agent containers via Docker Compose:
```bash
make up
# or
docker compose up -d
docker compose ps
```

#### 6. Configure Network & Local Domain Routing (`/etc/hosts`)
Route appliance domains to loopback (or your appliance's static LAN IP):
```bash
sudo ./scripts/setup/setup-network.sh --skip-ip -y
```
*Or manually append to `/etc/hosts`:*
```text
127.0.0.1 brainsos.local api.brainsos.local hermes.brainsos.local api.hermes.brainsos.local proxy.brainsos.local memory.brainsos.local github-proxy.brainsos.local efw.brainsos.local firewall.brainsos.local langfuse.brainsos.local
```

#### 7. Run Verification Test Harnesses & Quality Gates
Validate system isolation, memory purity, package test suites, and routing:
```bash
# Run full package test suites (pytest)
make test

# Run static analysis and type checks (ruff & mypy)
make lint

# Verify multi-agent fleet manifest, isolation, and scheduling
./scripts/verify/verify-fleet.sh

# Verify primary agent workspace persistence and LiteLLM mediation
./scripts/verify/verify-hermes.sh

# Verify Operator IDE and OKF memory plane synchronization
./scripts/verify/verify-editor.sh
./scripts/verify/verify-memories.sh

# Verify in-transit edge egress credential injection
./scripts/verify/verify-egress-token-injection.sh
```

---

## 8. Appliance Service Directory & Deployment Targets

### Supported Sovereign Hardware & Cloud Appliance Profiles
* **Turnkey AWS ARM64 Cloud Appliance (`packages/brainsOS-appliance`)**: **Ubuntu 24.04 LTS on AWS Graviton** (`t4g` / `m7g` / `c7g`), pre-baked via HashiCorp Packer over SSM (`make build-ami`), with **Ambient Amazon Bedrock** via IMDSv2, `BRAINSOS-IMDS` kernel container isolation, single-origin TLS port `443` lockdown, First-Boot Superuser Wizard, OS Control Center, and optional **Warm-Pool Standby + Per-User Persistent EBS Volume** lifecycle (`BRAINSOS_WARM_STANDBY=true`, `claim-user-volume.sh`, `release-user-volume.sh` mounting `/mnt/brainsos-data`).
* **Bare-Metal Edge Appliance (Production Reference)**: **ASUS Ascent GX10** powered by the **NVIDIA GB10 Grace Blackwell Superchip** (ARM64, 128 GB coherent unified LPDDR5x memory @ ~273 GB/s, DGX OS / Ubuntu 24.04) running local loopback Ollama / vLLM.
* **Local Developer Workstation**: **Apple Silicon macOS** (M1–M4 Max/Ultra) or **Linux ARM64/x86_64**, providing 100% native container parity.

### Appliance Service Endpoints

Once running, all appliance services are unified behind single-origin HTTPS (`:443`) and Authentik SSO:

| Service | Ingress URL | Internal Port | Auth / Access | Role |
|---|---|---|---|---|
| **Thin-Spine Portal** | [https://local.brainsos.ai/](https://local.brainsos.ai/) | `80` / `443` | *Public / SSO* | Bespoke Thin-Spine React shell (<4% rail, 96%+ full-bleed viewport) |
| **OS Control Center (System API)** | [https://local.brainsos.ai/#system](https://local.brainsos.ai/#system) | `8010` *(ingress-net)* | `Authentik Admins` / Wizard | Superuser Wizard, XTerm.js Host PTY, APT patching, Runner & Tool Keys, Updates |
| **Authentik SSO Ingress** | [https://local.brainsos.ai/auth/](https://local.brainsos.ai/auth/) | `9000` | Superuser / `admin` (randomized in `.env`) | Centralized Zero-Trust SSO & Forward-Auth identity gateway |
| **Operator IDE (VS Code)** | [https://local.brainsos.ai/editor/](https://local.brainsos.ai/editor/) | `8443` | `Authentik Admins` (`CODE_SERVER_AUTH=none`) | Containerized VS Code (`code-server`) pre-wired to `/data` (excludes `/data/control_plane` & `/data/backups`) |
| **Gitea Source Control** | [https://local.brainsos.ai/git/](https://local.brainsos.ai/git/) | `3000` | `Authentik Admins` (Reverse-Proxy Auth) | Self-hosted Git server tracking `operator/agent-box` (`SOUL.md`, skills, memories) |
| **SOGo Webmail & Groupware** | [https://local.brainsos.ai/mail/](https://local.brainsos.ai/mail/) | `20000` | Authentik SSO (`X-Caddy-Ingress-Token`) | Webmail, agent mailboxes & CalDAV calendars |
| **LiteLLM Control Plane** | [https://local.brainsos.ai/proxy/ui](https://local.brainsos.ai/proxy/ui) | `4000` | `Authentik Admins` + OIDC | Hardware-serialized routing (Ollama / Ambient Bedrock), budgets & virtual keys |
| **External AI Gateway (`api.*`)** | [https://api.local.brainsos.ai/v1](https://api.local.brainsos.ai/v1) | `443` *(TLS)* | LiteLLM Virtual Key (`sk-...` only) | OpenAI & Anthropic (`/v1/messages`) inference allowlist (`LITELLM_MASTER_KEY` & admin routes blocked) |
| **LiteLLM Lens Telemetry** | [https://local.brainsos.ai/proxy/ui/?page=lens](https://local.brainsos.ai/proxy/ui/?page=lens) | `4318` | Authentik SSO + Scoped Trace Key | Native embedded agent/tool trace inspector, gateway spend matching & evaluations |
| **Tool Egress Proxy Console** | [https://local.brainsos.ai/efw/](https://local.brainsos.ai/efw/) | `8081` | `Authentik Admins` | Mitmweb real-time egress flow inspection & `[INJECTED_OPENBAO_SECRET]` masking |
| **OpenBao Secrets Vault** | [https://local.brainsos.ai/ui/vault/](https://local.brainsos.ai/ui/vault/) | `8200` *(internal TLS)* | `Authentik Admins` + OIDC (`openbao-admin`) | Segregated encrypted Raft KV v2 secret browser (seal at `/etc/brainsos/openbao-seal.json`) |
| **Langfuse Observability** | [https://langfuse.local.brainsos.ai/](https://langfuse.local.brainsos.ai/) | `3000` *(host `3001`)* | Authentik SSO | Distributed OpenTelemetry thread tracing & prompt token breakdown (`LANGFUSE_ENABLED`) |
| **Hermes Dashboard** | [https://local.brainsos.ai/runner/](https://local.brainsos.ai/runner/) | `9119` *(internal)* | `Authentik Admins` (`X-Hermes-Proxy-Token` + `X-Runner-Token`) | Hermes dashboard behind Caddy forward-auth (`runner-hermes` detached from `brainsos-ingress-net`) |
| **Agent Mail Webhook & Queue** | `http://127.0.0.1:8000` | `8000` *(mail-net)* | *Internal Gateway* (`MAIL_WEBHOOK_SECRET`) | Non-blocking email webhook ingestion & queue worker (`brainsos_agent.worker`) |

---

## 9. Common Lifecycle Operations

```bash
# Standardized lifecycle commands via root Makefile
make setup          # Bootstrap .env, data dirs, venv, and editable packages
make update         # Universal platform update (git sync, container pull, migrations & rollback)
make update-check   # Check current versions vs latest upstream releases (LiteLLM, Langfuse, Git)
make prune-logs     # Automated log rotation, journal vacuuming & disk retention maintenance
make ssl-wildcard   # Configure public wildcard SSL via Route 53 & SST Ion (*.local.<zone>)
make deploy-infra   # Deploy platform cloud infrastructure via SST Ion (Route 53, ACME IAM, SES)
make env            # Generate .env with secure passwords, configure URLs, and rebuild
make reload_env     # Reload .env, synchronize passwords across DBs/containers, and show URLs
make urls           # Display all service URLs & credentials, and synchronize /etc/hosts
make up             # Build runner-base / portal bundle (if missing) and start appliance stack
make down           # Gracefully stop all Docker services
make test           # Run pytest suite across all packages
make lint           # Run ruff check and mypy across all packages
make langfuse       # Start Langfuse v4 distributed observability stack
make langfuse-status# Check Langfuse health, container status, and OTel ingestion
make lens-setup     # Provision ClickHouse KeeperMap, isolated 'lens' DB, and tenant tracing key
make lens-status    # Check LiteLLM Lens /health/ready and gateway /lens/service connection
make emergency-stop # Dynamically discover LiteLLM, kill brainsos.tenant sandboxes, stop worker & revoke keys

# Fleet snapshots & backups
./scripts/control/snapshot-memories.sh # Automated Git commit/push of private fleet repo

# Appliance Ingress Lockdown & Host Perimeter Security (Ticket #312 / #332)
docker compose -f docker-compose.yml -f docker/compose/compose.appliance.yml up -d # Single-origin port 443 lockdown
sudo ./packages/brainsOS-appliance/scripts/harden-host.sh # Enforce UFW firewall, SSH hardening, and Docker log constraints
sudo ./scripts/setup/imds-guard.sh --check       # Verify EC2 IMDSv2 & egress container isolation
./scripts/verify/verify-appliance-ingress.sh  # Verify published ports and Caddy TLS invariants
./scripts/verify/verify-ami-coldboot.sh       # Verify cold-boot provisioning, Superuser wizard & Gitea integration
make build-ami ARGS="--ref v0.1.1 --dry-run" # Stage clean artifact from a git tag + fail-closed scan, print Packer command (#313/#322)
make build-ami ARGS="--ref v0.1.1"          # Build a PRIVATE ARM64 golden AMI (Packer over SSM Session Manager)
make build-ami ARGS="--promote ami-..."     # After rehearsal: Block Public Access pre-flight, then make public
# Instance role policy: packages/brainsOS-appliance/iam/instance-policy.json (see package README)
./scripts/control/backup.sh                  # Compressed tarball backup of all data planes

# Inspect runtime services & logs
./scripts/control/start-control-plane.sh status
docker compose ps
docker compose logs -f caddy
docker compose logs -f runner-hermes

# Email -> run -> reply pipeline (#295)
./scripts/setup/apply-hermes-guards.sh          # Enforce Hermes max_concurrent_runs: 1 + session plugin; recreate runner
./scripts/setup/apply-hermes-guards.sh --check  # Verify only
./scripts/control/purge-agent-mail.sh --yes     # Clean slate: empty agent mailboxes, spool & queue (worker must be stopped)
```

### Email → Agent Run → Reply

Every inbound email to an agent triggers **one** asynchronous run in an isolated ephemeral sandbox (`EphemeralDockerRunnerClient`) and produces **one** sanitized HTML/Markdown reply:

1. The queue worker submits `POST /v1/runs` (persona + OKF rules as `instructions`, structured JSONL thread turns as `conversation_history`, anchored `session_id = ^mail-([a-z0-9_-]+)-...`, `Idempotency-Key = Message-ID`) and checkpoints the `run_id` on the queue task.
2. It polls `GET /v1/runs/{run_id}` with no socket held open, so runs may last hours. A wall-clock budget (`HERMES_RUN_MAX_SEC`, default 4h) calls `/stop`. A worker restart resumes polling the same run instead of resubmitting.
3. `completed` → the result is sanitized (`sanitize_html()`), emailed, and the turn is recorded in OKF JSONL. `failed` / `cancelled` / `interrupted` / timeout → the sender gets a plain failure email with recommendations; raw errors go to logs and telemetry only.
4. Hardware serialization enforces `max_parallel_requests: 1` for local Ollama/GX10 unified memory buses (`config/litellm/config.bedrock.yaml` caps Amazon Bedrock at `max_parallel_requests: 2`), with Hermes `max_concurrent_runs: 1` (worker backs off on 429).
5. **Write-Only Lens OpenTelemetry Tracing**: Each email thread produces a single deterministic thread trace (`thread_trace_id(session_id) = sha256(f"{sid}::{sid}")[:16]`). Ephemeral agent sandboxes strip `LANGFUSE_SECRET_KEY` and export OTLP traces strictly via write-only **LiteLLM Lens** (`http://lens:4318/v1/traces` via `LITELLM_TRACING_KEY`), while host/gateway components may additionally forward to Langfuse v4 (`/api/public/otel/v1/traces`, gated by `LANGFUSE_ENABLED=true|false`). Requests to LiteLLM attach W3C `traceparent` headers and `no-log: true` via the `brainsos-litellm-session` plugin so LiteLLM correlates gateway spend 1:1 with Lens `chat` spans via `LensExporter`.

---

## 10. Repository Directory Structure, Domain Setup & Governance

``` text
brainsOS/  
├── Makefile                  # Standardized lifecycle commands (setup, up, down, test, lint)
├── pyproject.toml            # Centralized Python tooling configuration (ruff, mypy, pytest)
├── LICENSE                   # Apache License 2.0
├── NOTICE                    # Copyright and third-party attribution notices
├── SECURITY.md               # Responsible vulnerability disclosure policy & threat model
├── REPO_MAP.md               # Navigation map & rules of engagement for contributors
├── CONTRIBUTING.md           # Developer guidelines and verification discipline
├── CODE_OF_CONDUCT.md        # Contributor Covenant v2.1
├── SUPPORT.md                # Community support and contact directory
├── README.md                 # System vision, architecture, and quickstart guide
├── AGENTS.md                 # Agent operating discipline and safety rules
├── docker-compose.yml        # Declarative service topology and isolated networks
├── .env.example              # Environment variables template
├── .github/
│   ├── ISSUE_TEMPLATE/       # Structured issue templates (including cohumain_control.md)
│   └── workflows/            # CI/CD verification and security boundary gates
├── config/
│   ├── authentik/            # Authentik SSO blueprints and custom themes
│   ├── caddy/                # Single-origin TLS reverse proxy (Caddyfile, Caddyfile.appliance, tls_policy.caddy)
│   ├── clickhouse/           # ClickHouse Keeper (KeeperMap) and low-memory XML limits for Lens & Langfuse
│   ├── default_agents/       # Baseline agent-centric templates (SOUL.md, subagents/, memories/, workspace/, apps/)
│   ├── default_emails/       # Seed welcome & onboarding email templates
│   ├── default_runners/      # Runner templates (hermes, claude-sdk, openai-sdk)
│   ├── default_settings/     # Declarative fleet and runner manifests (agents.yaml, runners.yaml, prompts/)
│   ├── default_skills/       # Baseline agent skills synchronized to .agents/skills and brainsOS-skills
│   ├── editor/               # Operator IDE workspace settings and system-terminal VS Code extension
│   ├── egress/               # In-transit credential injection proxy rules (OpenBaoEgressAddon, SSRF checks)
│   ├── litellm/              # Rate-limiting, model aliases, Bedrock & DB settings
│   ├── openbao/              # Internal-TLS OpenBao Raft configuration
│   ├── sandbox-gateway/      # Zero-secret read-only L7 Caddy inference & OTLP allowlist gateway
│   └── templates/            # Seed templates for private data repos (data-repo.gitignore) & backups
├── packages/
│   ├── brainsOS-agent/       # Standalone AgentRuntime SPI, OTLP tracing helpers & dynamic profile registry
│   ├── brainsOS-appliance/   # Turnkey AWS Graviton AMI builder (Packer/SSM), host hardening & IMDS guard
│   ├── brainsOS-mail/        # Standalone RFC-compliant asynchronous email & CalDAV client
│   ├── brainsOS-mcp/         # Dynamic FastMCP server exposing tools across packages
│   ├── brainsOS-memory/      # Standalone OKF memory engine & VectorStore SPI
│   ├── brainsOS-portal/      # Thin-Spine React 18 / TypeScript / Vite SPA & modular Control Center (src/components/system/)
│   ├── brainsOS-queue/       # Modular asynchronous FIFO work queue manager
│   ├── brainsOS-runner/      # Stateless runner adapter framework & ephemeral per-tenant Docker sandbox client
│   ├── brainsOS-skills/      # Hierarchical agent skills loader, validator & CLI
│   ├── brainsOS-telemetry/   # Observer/Observable bus, modular System API (system_api/) & SyntheticEnergyObserver
│   └── brainsOS-terminal/    # Operator CLI (`brainsos`) for status, chat, URLs, and Make lifecycle dispatch
├── docker/                   # Service Dockerfiles (caddy, editor, egress, hermes, langfuse, lens, litellm, mail, runners, sogo)
│   ├── lens/                 # Multi-stage rootless ARM64 build for BerriAI/lens (:4318)
│   └── compose/              # Modular Compose v2 files by plane (ingress, agents, control, apps, telemetry, appliance)
├── infra/                    # SST Ion cloud infrastructure (Route 53, SES, SQS, Sanitizer Lambda, CDN redirects)
├── docs/
│   ├── brainsos-reference-architecture.html        # Interactive 5-tab "Enterprise Agent in a Box" keynote & audit blueprint
│   ├── brainsos-network-architecture-diagram.html  # Orthogonal L2/L3 network switch-fabric & NIC attachment schematics
│   ├── cohumain/             # COHUMAIN ACSG 25-control catalog & conformance roadmap
│   ├── website-repo-setup.md # Domain redirection (brainsos.ai), Open Graph & repo styling guide
│   ├── project-titan/        # Historical ticket & walkthrough archive (September 2026)
│   └── reference-architecture-tenets.md  # Core security tenets (TN-1 to TN-9)
├── data/                     # Partitioned host volumes / private fleet repo (via BRAINSOS_DATA_DIR)
└── scripts/                  # Structured operational scripts
    ├── lib/                  # Shared Bash helper library (common.sh, sourced with inline standalone fallbacks)
    ├── setup/                # Host, container, memory, network, and IMDS guard provisioning
    ├── control/              # Lifecycle (bootstrap-env, generate-env, show-urls, reload-env, backup, update)
    ├── verify/               # Automated verification suites & shared helpers (helpers/ami_common.sh, compose_env.sh, browser_e2e.py)
    └── apps/                 # Application-specific operations tooling
```

### Website-Style Repository & Domain Redirection (`brainsos.ai`)

`brainsos.ai` and `www.brainsos.ai` point directly to this GitHub repository as a unified, zero-bloat developer landing page and documentation hub. Full operational instructions are maintained in **[`docs/website-repo-setup.md`](docs/website-repo-setup.md)**:

* **Cloudflare Edge Redirection (`HTTP 301`)**: Proxied (`🟠`) root `@` (`A 192.0.2.1` / `AAAA 100::`) and `www` (`CNAME brainsos.ai`) records paired with a Cloudflare Single Redirect Rule matching `(http.host eq "brainsos.ai" or http.host eq "www.brainsos.ai")` → `https://github.com/patternsatscale/brainsOS.ai` (`301 Permanent Redirect`).
* **GitHub About & Topic Metadata**:
  * **About**: *Sovereign "Enterprise Agent in a Box" appliance OS & COHUMAIN governance runtime. Run in your own AWS VPC (Graviton AMI + Ambient Bedrock) or on bare-metal silicon.*
  * **Topics**: `agentic-ai`, `ai-governance`, `ai-safety`, `cohumain`, `sovereign-ai`, `edge-ai`, `aws-graviton`, `aws-bedrock`, `arm64`, `dgx-os`, `apple-silicon`, `litellm`, `langfuse`, `mcp`.
* **Social Open Graph Card**: `1280 × 640 px` banner (`80 px` safe inset, `#0f172a` slate background) featuring the brainsOS wordmark, sovereign appliance tagline, and COHUMAIN / AWS Graviton + Bare-Metal / Zero-Trust badges.
* **GitHub Discussions Categories**: `📢 Announcements`, `🛡️ COHUMAIN Controls & PRs`, `⚡ Edge & AWS Appliance Hardware`, and `🚀 Showcase`.

### Repository Transition Notice

This repository has completed its architectural transition to **`patternsatscale/brainsOS`** ([brainsOS.ai](https://brainsos.ai)).

For existing local clones, update your Git remote URL:
```bash
git remote set-url origin https://github.com/patternsatscale/brainsOS.git
git fetch origin
```

All legacy compatibility shims, dual fallbacks, and deprecated naming have been permanently removed in favor of canonical brainsOS configurations and container runtimes.

### License & Governance
* **brainsOS Platform Code**: Licensed under the **[Apache License, Version 2.0](LICENSE)**. Developed by **[Patterns at Scale](https://patternsatscale.com)**.
* **Agentic Governance & Security Controls (AGSC v1.0.0)**: Authored by **[COHUMAIN Labs](https://www.cohumain.ai/research)** and **[SafeAlign AI](https://safealignai.io/)**. Licensed under **[Creative Commons Attribution 4.0 International (CC BY 4.0)](docs/cohumain/LICENSE)** © 2026 COHUMAIN Labs & SafeAlign AI. Official standard documentation and workbook: [himjoe.github.io](https://himjoe.github.io/Agentic-governance-and-security-controls-by-COHUMAIN-Labs-and-Safealign-AI/).
