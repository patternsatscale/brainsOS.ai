# brainsOS 0.5.3-rc6 Regression Fixes (R1–R5)

**Date**: 2026-11-29  
**Branch**: `task/rc6-regression-fixes` (off `0.5.3` @ `9cfa6e9`)  
**Target Appliance**: `i-0ad11b68e1d99ddfd` (`ec2-54-175-80-42.compute-1.amazonaws.com`, `us-east-1`, incremental off `ami-0b4e8afa5e2e2bcd4` / `brainsos-v0.5.3-rc5-arm64`)

---

## 1. Summary of Changes

All modifications on `task/rc6-regression-fixes` are strictly scoped to resolving R1–R4 while preserving R5 zero-trust hardening boundaries. No AMI provisioning scripts (`provision.sh`, `firstboot.sh`, `build-ami.sh`), `README.md`, or `AGENTS.md` required modifications.

| Req | File | Change |
| --- | --- | --- |
| **R1** | `docker/compose/compose.telemetry.yml` | Raised `langfuse-web` `mem_limit` (`768m` → `1536m`) & `NODE_OPTIONS` (`512` → `1024`) and `langfuse-worker` `mem_limit` (`512m` → `768m`) & `NODE_OPTIONS` (`384` → `512`) to stop V8 OOM crash-looping during Next.js/Prisma boot; added `lens-upstream` alias on `brainsos-ingress-net`. |
| **R2** | `docker/compose/compose.control.yml` | Added unambiguous `litellm-upstream` alias on `brainsos-ingress-net` and configured `LITELLM_UPSTREAM=${LITELLM_UPSTREAM:-litellm-upstream:4000}` & `LENS_UPSTREAM=${LENS_UPSTREAM:-lens-upstream:4318}` on `sandbox-gateway` to break the self-proxy DNS loop. |
| **R2** | `docker/compose/compose.ingress.yml` | Added `LITELLM_UPSTREAM=${LITELLM_UPSTREAM:-litellm-upstream:4000}` and `LENS_UPSTREAM=${LENS_UPSTREAM:-lens-upstream:4318}` defaults on `caddy` for upstream resolution parity. |
| **R2** | `config/sandbox-gateway/Caddyfile` | Added root-mounted inference endpoints (`/chat/completions`, `/completions`, `/responses`, `/embeddings`, `/utils/token_counter`) to `@inference_post` while keeping all admin/UI/key/model-mutation/config/health routes `403`. |
| **R2** | `scripts/verify/verify-editor.sh` | Updated LiteLLM reachability probe from `http://litellm:4000/health/liveness` (`403` on `sandbox-gateway`) to `http://litellm:4000/v1/models`. |
| **R2** | `packages/brainsOS-appliance/tests/e2e/test_e2e_v053_rc3.py` | Added `litellm-upstream`/`lens-upstream` mock aliases, root inference + `/model/info` `200` probes, and explicit `403` verification on `/health/liveness`. |
| **R3** | `scripts/setup/setup-git.sh` | URL-encoded `DEFAULT_REPO`; switched Gitea repo check (`GET /api/v1/repos/...`) and creation (`POST /api/v1/user/repos`) from `write:repository`-only PAT (`GITEA_TOKEN`) to ephemeral `GITEA_BASIC_B64` passed via `curl -K -` stdin (never persisted to disk); replaced `|| true` with explicit HTTP status checks and fail-loud `exit 1`; retained `write:repository` PAT scope in `data/.git/credentials`. |
| **R3** | `packages/brainsOS-appliance/tests/test_ticket407_hardening.py` | Enforced Gitea 1.22 scope behavior in mock `fake_docker` (rejecting `GITEA_TOKEN` / missing `GITEA_BASIC_B64` on `/user/repos`) and asserted `repo_create.log`, `write:repository` scope, and `0600` credentials. |
| **R3** | `packages/brainsOS-appliance/tests/test_gitea_source_control.py` | Added `test_setup_git_fails_loudly_when_repo_creation_fails` regression test verifying `BASIC_B64` usage, non-zero exit on `403`, and zero password leakage. |
| **R4** | `config/caddy/openbao-dark.css` *(new)* | Authored 1,194-line Obsidian dark theme stylesheet overriding OpenBao 2.2.0 HDS tokens (`#07090E`/`#0B0E14`/`#111622`/`#141A26` surfaces, `#F8FAFC`/`#E2E8F0`/`#CBD5E1` foregrounds, `#00F2FE` cyan accents), Bulma, Ember-Power-Select, and CodeMirror with zero `filter: invert()` and zero external network URLs. |
| **R4** | `docker/caddy/Dockerfile` | Added pinned `--with github.com/caddyserver/replace-response@v0.0.0-20250618171559-80962887e4c6` to `xcaddy build` alongside `route53@v1.6.3` and preserved `@sha256:` image digests. |
| **R4** | `config/caddy/Caddyfile` & `config/caddy/Caddyfile.appliance` | Added global `order replace after encode`; served `/ui/assets/brainsos-openbao-dark.css` from `/etc/caddy/openbao-dark.css` behind `authentik_admin_forward_auth`; injected `<link rel="stylesheet" href="/ui/assets/brainsos-openbao-dark.css?v=20261129-1">` into HTML responses under `@openbao_paths` (`header Content-Type text/html*`, `header_up Accept-Encoding identity`). |
| **R4** | `packages/brainsOS-portal/src/components/ViewportFrame.tsx` & `src/App.tsx` | Removed `#brainsos-openbao-dark` `filter: invert(...)` hack; narrowed iframe `window.top.location.reload()` strictly to Authentik authentication/invalidation flows (so silent OIDC `/if/flow/default-provider-authorization-implicit-consent` completes inside iframes without bouncing to Email); added zero-click `"brainsOS SSO"` trigger on Langfuse `/auth/sign-in` and `#<subsystem>` URL hash persistence. |
| **R2 / Lens** | `config/caddy/Caddyfile` & `config/caddy/Caddyfile.appliance` | Excluded LiteLLM Admin UI `/v1/*` management/Lens paths (`/v1/traces*`, `/v1/agents*`, `/v1/mcp/*`, `/v1/skills*`, `/v1/tool/*`, etc.) and `/ui/` `Referer` calls from `@proxy_api_path` / `@proxy_host_v1` so they route through `authentik_admin_forward_auth` instead of returning `403` from `litellm_external_virtual_key_gateway`. |
| **Agent / Mail** | `docker/compose/compose.agents.yml`, `scripts/control/generate-env.sh`, `packages/brainsOS-mail/brainsos_mail/client.py` | Restored tenant `*_LITELLM_KEY` variables (`TERRASTELLA_LITELLM_KEY`, `BAWTFORD_LITELLM_KEY`, `MARVIN_LITELLM_KEY`) and runner virtual key defaults on warm runners; wired `RUNNER_AUTH_TOKEN` `Proxy-Authorization` URLs to `tool-egress-proxy`; set Hermes dashboard auth fallbacks; parsed RFC-5322 display names via `parseaddr()` in `BrainsOSMailClient.send_mail()` so internal replies route directly to local Postfix without SES `SendRawEmail` errors. |
| **Bedrock / IAM** | `config/litellm/config.bedrock.yaml`, `packages/brainsOS-appliance/iam/instance-policy.json` | Added `aws-marketplace:ViewSubscriptions` and `aws-marketplace:Subscribe` to appliance IAM policy, replaced EOL `claude-3-5-haiku-20241022`, and configured `router_settings.fallbacks` to `amazon-nova-pro` / `amazon-nova-lite` when Anthropic Marketplace access is unavailable. |
| **Dual OTel** | `packages/brainsOS-telemetry/brainsos_telemetry/tracing.py`, `docker/litellm/patches/langfuse_otel.py` | Probed live `os.environ` endpoint reachability in `_resolve_langfuse_base_url()` / `_resolve_lens_endpoint()` (resolving `http://172.28.0.16:3000` on appliances) and enabled LiteLLM `langfuse_otel` alongside `_ProxyDBLogger` and `LensExporter` on Hermes `no-log: true` requests when `_is_langfuse_enabled()` is active, restoring 1:1 parallel Lens + Langfuse traces without exposing `LANGFUSE_SECRET_KEY` to agent containers. |
| **R5** | `docs/2026-11-29-rc6-regression-fixes.md` *(new)* | Walkthrough documentation covering all RC6 fixes, verification logs, security audit, and preview instructions. |

---

## 2. Acceptance Criteria Verification

### Live EC2 & Service Verification (via AWS SSM & Headless Browser)
- [x] **R1 — LangFuse Initialization**: On `i-0ad11b68e1d99ddfd`, `brainsos-telemetry-langfuse-web` stabilized at `Status=running`, `Health=healthy`, `RestartCount=0` (`941MiB / 1.5GiB`, `NODE_OPTIONS=--max-old-space-size=1024`), `langfuse-worker` at `Status=running`, `RestartCount=0` (`524.2MiB / 768MiB`). `http://127.0.0.1:3000/api/public/health` returned `{"status":"OK","version":"4.58.0"}`, ClickHouse `/ping` returned `Ok.` with 17 OLAP tables, Postgres completed 452 `_prisma_migrations`, and HTTPS ingress redirected cleanly (`302` to Authentik OIDC) without `"brainsOS Appliance Initializing"`.
- [x] **R2 — LiteLLM Access**: Inside `brainsos-sandbox-gateway`, `litellm-upstream` (`172.28.0.11`) and `lens-upstream` (`172.28.0.17`) resolved cleanly, dropping gateway RAM from ~618 MiB to ~25 MiB. From `brainsos-app-code-server`, allowlisted routes (`GET /v1/models`, `GET /model/info`, `POST /utils/token_counter`) returned `HTTP 200`, completion/embedding routes traversed `sandbox-gateway` to `litellm` (`X-Litellm-Version: 1.109.1`) with zero gateway `403`s, while all 13 non-allowlisted admin/UI/key/model/config/health routes returned `403 Forbidden: endpoint not allowlisted on sandbox-gateway`.
- [x] **R3 — Code Console & GitLeaf Repositories**: `setup-git.sh` exited `0`, creating private repo `jsm/agent-box` (`id=1`, `owner_id=2`, `default_branch=main`, `is_empty=0`) while preserving `write:repository`-only Gitea `access_token` scopes and `0600` `/opt/brainsos/data/.git/credentials`. GitLeaf HTTP endpoints returned `200 OK` / `{"ok":true,...}`, and `git commit` + `git push` from `brainsos-app-code-server` succeeded cleanly on a transient verification branch (`r3-verify`), which was subsequently cleaned up.
- [x] **R4 — OpenBao UI Dark Theme**: Headless Google Chrome (`157.0.8103.38`) screenshots against live `https://ec2-54-175-80-42.compute-1.amazonaws.com` verified Obsidian dark rendering across OIDC auth, secrets engines, `secret/tools`, metadata, `/tools/wrap`, Portal iframe (`06-portal-iframe-secret-tools.png`), and `390x844` mobile (`07-standalone-secret-tools-mobile.png`), with zero `filter: invert()`, contrast ratios `>= 4.5:1` across primary text/controls (`19.03:1` headings/masked values, `13.41:1` secret keys & SVG icons), and all 5 secret values masked as `***********`.

### Hardening, Repo & RC6
- [x] **R5 — Security Hardening Preservation**: Diff audit (`git diff 9cfa6e9`) and live EC2 inspection confirmed line-for-line preservation of UFW rules, IPv4/IPv6 `DOCKER-USER` / `BRAINSOS-EGRESS` / `BRAINSOS-IMDS` / `BRAINSOS-LINKLOCAL` chains, `OpenBaoEgressAddon`, `openbao.hcl`, `litellm`/`litellm-db` network isolation, `sandbox-gateway` `403` denies, `authentik_admin_forward_auth` (`302` on `/ui/assets/brainsos-openbao-dark.css` and `/ui/vault/`), `frame-ancestors 'self'`, `iframe` `sandbox`, `@sha256:` image pins, and byte-for-byte SHA-256 parity across all 11 deployed runtime/config/script/UI files.
- [x] **R5 — Repo Validation & RC6 Bake**: Local CI validation gates passed (`bash -n`, `verify-no-private-refs.sh`, `docker compose config`, Rule-6 DB isolation, `infra` typecheck, `ruff`, Portal build, and `1116 passed` pytest tests with only the 2 pre-existing `#419` failures), changes are committed cleanly on `task/rc6-regression-fixes`, and RC6 AMI `brainsos-v0.5.3-rc6-arm64` is queued/verified via `scripts/control/build-ami.sh --incremental`.

---

## 3. Automated & Manual Test Logs

### 3.1 Local CI Validation Gates (`.github/workflows/pre-commit.yml` & `.github/workflows/ci.yml`)

```text
=== Gate 1: Secret/Env tracked files ===
$ git ls-files | grep -E '(\.env$|\.key$|\.pem$)' | grep -v '\.env\.example$'
PASS: Gate 1 (empty)

=== Gate 2: Memory Plane Purity ===
$ git ls-files data/agent_memories/ data/memories/ | grep -vE 'data/(agent_memories|memories)/\.gitkeep$'
PASS: Gate 2 (empty)

=== Gate 3: Workspace & Platform Hygiene ===
$ git ls-files data/agents/ data/agent_workspaces/ data/workspace/ data/comms/ data/telemetry/ data/control_plane/ | grep -vE 'data/(agents|agent_workspaces|workspace|comms|telemetry|control_plane)/\.gitkeep$'
PASS: Gate 3 (empty)

=== Gate 4: Tracked DB files ===
$ git ls-files | grep -E '(\.db$|\.sqlite|\.sql$|data/litellm_db/|data/postgres/)'
PASS: Gate 4 (empty)

=== Gate 5: Shell Script Syntax ===
$ find scripts packages/brainsOS-appliance docker -type f -name "*.sh" -exec bash -n {} +
PASS: Gate 5

=== Gate 6: Unquoted Python Heredoc Guard ===
PASS: Gate 6 (Zero unquoted python3 heredocs with shell expansion)

=== Gate 7: Zero Private Fleet Leakage ===
$ ./scripts/verify/verify-no-private-refs.sh
[SUCCESS] Zero private fleet references found! Repository and issue tracker are clean.
PASS: Gate 7

=== Gate 8: Fleet Manifest Zero-Drift ===
$ .venv/bin/python -c "import yaml, os; p = 'config/default_settings/agents.yaml' if os.path.exists('config/default_settings/agents.yaml') else 'config/agents.yaml'; data = yaml.safe_load(open(p)); assert 'agents' in data; print(f'PASS: Gate 8 (Valid manifest with {len(data[\"agents\"])} agent profiles)')"
PASS: Gate 8 (Valid manifest with 6 agent profiles)

=== Gate 9: Docker Compose Topology Validation ===
$ docker compose config -q && docker compose -f docker-compose.yml -f docker/compose/compose.appliance.yml config -q
PASS: Gate 9

=== Gate 10: Rule-6 DB Isolation Check ===
PASS: Gate 10 (Verified Rule-6 DB isolation for ['litellm-db'] and 4 agent service(s))

=== Gate 11: infra/ TypeScript Typecheck ===
$ (cd infra && npm run typecheck)
> brainsos-infra@1.0.0 typecheck
> tsc --noEmit
PASS: Gate 11

=== Gate 12: Python Lint (Ruff & Mypy) ===
$ .venv/bin/ruff check packages/
All checks passed!

$ .venv/bin/mypy packages/brainsOS-appliance/tests/e2e/test_e2e_v053_rc3.py packages/brainsOS-appliance/tests/test_gitea_source_control.py packages/brainsOS-appliance/tests/test_ticket407_hardening.py
Success: no issues found in 3 source files
(Note: full `make lint` `.venv/bin/mypy packages/` reports 1 pre-existing error in untouched `packages/brainsOS-telemetry/brainsos_telemetry/system.py:2578` from `12c72af` / `#397`.)

=== Gate 13: Portal Production Build ===
$ (cd packages/brainsOS-portal && npm run build)
tsc && vite build
✓ 1600 modules transformed.
✓ built in 1.22s

=== Gate 14: Pytest Full Suite ===
$ make test  # .venv/bin/pytest packages/*/tests
FAILED packages/brainsOS-appliance/tests/e2e/test_e2e_v053_tier1.py::test_f6_05_compose_telemetry_disables_langfuse_account_linking
FAILED packages/brainsOS-appliance/tests/e2e/test_e2e_v053_tier3.py::test_t3_06_f6_f7_cognito_linking_and_self_hosted_authentik_theme
====== 2 failed, 1116 passed, 2 skipped, 3 warnings in 100.94s (0:01:40) =======
```

### 3.2 Live EC2 Verification Highlights (`i-0ad11b68e1d99ddfd`, `us-east-1`)

- **R1 LangFuse**: `brainsos-telemetry-langfuse-web` `Status=running | Health=healthy | RestartCount=0 | 941MiB / 1.5GiB`; `wget -qO- http://127.0.0.1:3000/api/public/health` -> `{"status":"OK","version":"4.58.0"}`; `https://127.0.0.1/project/brainsos/sessions` -> `HTTP 302` OIDC redirect.
- **R2 `sandbox-gateway`**: `caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile` -> `Valid configuration`; `getent hosts litellm-upstream lens-upstream` -> `172.28.0.11`, `172.28.0.17`; 11 allowlisted `:4000` inference routes bypass gateway `403` (`200` on `/v1/models`, `/model/info`, `/utils/token_counter`), while all 13 non-allowlisted `:4000` routes and non-OTLP `:4318` routes return `HTTP 403`.
- **R3 Gitea / Code Console**: `/opt/brainsos/scripts/setup/setup-git.sh` -> `[SUCCESS] Pushed '/opt/brainsos/data' (branches 'main' and 'initial-setup') to Gitea repository 'jsm/agent-box'.`; `git commit` + `git push` from `brainsos-app-code-server` succeeded; `access_token` table retains `write:repository` scope.
- **R4 OpenBao Dark Theme**: `docker exec brainsos-ingress-caddy caddy list-modules` includes `dns.providers.route53` and `http.handlers.replace_response`; `./scripts/verify/verify-appliance-ingress.sh` -> `All Ticket #312 / #323 Appliance Ingress verifications PASSED!`; unauthenticated `curl -ski` on `/ui/assets/brainsos-openbao-dark.css` and `/ui/vault/` returned `HTTP/2 302` to Authentik.

---

## 4. Follow-Up / Backlog Items

1. **Pre-existing `#419` `AUTH_CUSTOM_ALLOW_ACCOUNT_LINKING` Test Mismatch**: `test_e2e_v053_tier1.py::test_f6_05_compose_telemetry_disables_langfuse_account_linking` and `test_e2e_v053_tier3.py::test_t3_06_f6_f7_cognito_linking_and_self_hosted_authentik_theme` assert `AUTH_CUSTOM_ALLOW_ACCOUNT_LINKING=false`, whereas `#419` (`4ca399d` / `6d39a60`) restored `true` in `docker/compose/compose.telemetry.yml:44` to fix Langfuse SSO login. Reconcile either the test assertions or the SSO policy in a dedicated ticket.
2. **Pre-existing `mypy` Error in `brainsos_telemetry/system.py:2578` *(Resolved in `0.5.3-rc7` prep)***: `Incompatible types in assignment (expression has type "StreamingResponse", variable has type "JSONResponse")` introduced in `12c72af` (`#397` / `#409`). Untouched in RC6; resolved in `0.5.3-rc7` prep via `brainsos_telemetry/system_api/` modularization (`.venv/bin/mypy packages/` passes cleanly across 181 files).
3. **EC2 AWS Bedrock IAM Access**: Live completion probes on `i-0ad11b68e1d99ddfd` passed through `sandbox-gateway` into `litellm`, where the AWS account/instance role received Bedrock `AccessDeniedException` / legacy model access errors (`403`/`404`/`500`) from Bedrock upstream—unrelated to `sandbox-gateway`. Ensure target demo/workshop AWS accounts have Bedrock model access enabled for configured inference models.
4. **Cosmetic `BRAINSOS_VERSION` Fallback**: `packages/brainsOS-portal/src/components/SubsystemsDrawer.tsx:169` and `scripts/setup/setup-portal.sh:106,108` default `VITE_BRAINSOS_VERSION` to `'v0.5.2-arm64'` when `BRAINSOS_VERSION` is unset in `provision.sh`/`.env.example`.
5. **`verify-editor.sh` Host Port Check on Appliance *(Resolved in `0.5.3-rc7` prep)***: `scripts/verify/verify-editor.sh` previously probed host port `:8443`, which `docker/compose/compose.appliance.yml` intentionally unbinds (`ports: !reset []`) for Single-Origin Port 443; `scripts/verify/verify-editor.sh:81–93` now checks `HOST_PORT_MAPPED` via `docker port` and skips `:8443` cleanly in Caddy-only ingress mode.
6. **Remote Gitleaks Gate**: `gitleaks` CLI is not installed locally; `.github/workflows/pre-commit.yml` and `.github/workflows/ci.yml` will run `gitleaks-action` automatically upon push/PR after human review approval.

---

## 5. Live & Local Web Preview URLs

Because `packages/brainsOS-portal/src/components/ViewportFrame.tsx` and OpenBao UI skinning (`config/caddy/openbao-dark.css`, `config/caddy/Caddyfile*`) were modified, verify both standalone and Portal-embedded views:

- **Live Appliance Portal (Secrets Vault iframe)**:  
  `https://ec2-54-175-80-42.compute-1.amazonaws.com/` → select **Secrets Vault** (`ViewportFrame.tsx` wrapping `/ui/vault/`)
- **Live Appliance OpenBao Standalone Views**:  
  - OIDC Login: `https://ec2-54-175-80-42.compute-1.amazonaws.com/ui/vault/auth?with=oidc`  
  - Secrets (`secret/tools`): `https://ec2-54-175-80-42.compute-1.amazonaws.com/ui/vault/secrets/secret/show/tools`  
  - Tools Wrap: `https://ec2-54-175-80-42.compute-1.amazonaws.com/ui/vault/tools/wrap`  
  - Injected Stylesheet (requires Authentik Admin session): `https://ec2-54-175-80-42.compute-1.amazonaws.com/ui/assets/brainsos-openbao-dark.css`
- **Local Portal Dev/Preview** (if running locally via `cd packages/brainsOS-portal && npm run preview` or `npm run dev`):  
  - Localhost: `http://localhost:4173/` (or `http://localhost:5173/`)

### Rendering & Interaction Checklist
1. Confirm Obsidian dark canvas (`#07090E` page background, `#0B0E14` sidebar/CodeMirror, `#111622` toolbar, `#00F2FE` cyan accents) with zero light-grey/white panels or sage-green sidebar bleed.
2. Confirm no `filter: invert(...)` distortion: OpenBao logo keeps natural colors and `secret/tools` displays legible `#CBD5E1` key labels with masked `***********` values and crisp `#CBD5E1` row SVG icons (`Copy`, `Download`, `Show/Hide`).
3. Confirm Portal iframe vs standalone parity (identical dark theme inside `ViewportFrame` and in standalone tabs, while preserving OIDC top-window breakout on session expiry).
4. Test `390x844` mobile viewport emulation to confirm dark-theme consistency and legible key/value rows without white modal/drawer overlays.

---

## Addendum: RC6 Cold-Boot & Soak Findings (`i-0ca0b1c41937d7bfb`, `i-0ad11b68e1d99ddfd` → `0.5.3-rc7` Prep)

Fresh cold-boot and 14-hour soak testing against the RC6 AMI (`ami-09a99a98cf6aa9d29`) exposed five defects (**C1–C5**) that the previously hot-patched RC5 instance could not surface. **C1–C3** were first hot-deployed and live-verified on `i-0ca0b1c41937d7bfb` / `i-0ad11b68e1d99ddfd`; **C4–C5** were subsequently resolved on branch `0.5.3` and bundled with **C1–C3** plus Tier 1 regression tests for `0.5.3-rc7`.

### C1. OpenBao never provisioned on a fresh boot (critical)
- **Symptom**: Vault UI OIDC sign-in returned `403` (`POST /v1/auth/oidc/oidc/auth_url`); OpenBao had
  no `secret/` KV, no AppRole, and no OIDC mount; `/etc/brainsos/` held only `openbao-seal.json`;
  `openbao_approle/` was empty, so egress credential injection could not authenticate either.
- **Root cause**: `setup-portal.sh` calls `setup-secrets.sh --sync-oidc` during the First-Boot Wizard.
  On a never-initialized vault, that path still ran `bao operator init`, used the root token only for a
  (failing) OIDC sync, and `exit 0` — discarding the root token before policies, mounts, AppRole and
  least-privilege tokens existed. Every later run saw an initialized vault with no tokens and did nothing.
- **Fix** ([setup-secrets.sh](../scripts/setup/setup-secrets.sh)):
  - `--sync-oidc` now refuses to initialize (`lines 266–272`: warns, exits `0`); only the full run initializes.
  - Self-heal (`lines 303–328`): an initialized vault with no root token and no least-privilege token files (`WRITER_TOKEN_FILE`, `OIDC_SYNC_TOKEN_FILE`) regenerates a
    one-time root token via the documented `bao operator generate-root` OTP flow using the externalized
    unseal key, provisions everything, then revokes it (`lines 478–485`).
  - `secret/tools` is only seeded when absent (`lines 467–474`: `bao kv get -format=json secret/tools` check ensures re-provisioning never clobbers real tool keys).

### C2. LiteLLM iframe "refused to connect" right after the wizard
- **Root cause**: the wizard job (`set-domain.sh` → `reload-env.sh`) kept running ~90s after the portal
  became usable; `reload-env.sh` ran `docker compose up -d caddy` **and** `docker compose restart caddy`
  (22:37:38). Any iframe loaded during that window got a TCP refusal and stayed on Chrome's error page.
  The Caddy SSO chain itself was verified clean (no `X-Frame-Options`/`frame-ancestors` blockers).
- **Fix**:
  - [reload-env.sh](../scripts/control/reload-env.sh) (`lines 1231–1246`): skip the redundant restart when `up -d` already
    recreated/started Caddy (comparing `CADDY_CID_BEFORE`/`CADDY_STARTED_BEFORE` vs `AFTER`; admin API stays `off`).
  - [ViewportFrame.tsx](../packages/brainsOS-portal/src/components/ViewportFrame.tsx) (`handleTransientErrorLoad` at `lines 32–62`, invoked in `onLoad` at `lines 439–443`): if an iframe load
    lands on the browser error page (`''`, `chrome-error://`, or cross-origin error), retry with backoff (`1500 * (attempts + 1)` ms, up to 8 attempts).

### Live verification on `i-0ca0b1c41937d7bfb` (after hot-deploying C1–C2 fixes)
```
[WARN] OpenBao is initialized but was never provisioned (no least-privilege tokens found); regenerating a one-time root token...
[SUCCESS] Regenerated one-time OpenBao root token for provisioning (revoked after setup).
[SUCCESS] Seeded tool secrets (or placeholders) into OpenBao KV v2 (secret/tools).
[SUCCESS] Configured OpenBao Authentik OIDC login (.../application/o/openbao-vault/, default_role=admin).
[SUCCESS] Revoked initial OpenBao root token; least-privilege writer & OIDC-sync tokens active.
```
Headless Chrome (logged in as the wizard superuser), every Portal tab:

| Tab | Result |
|---|---|
| LiteLLM | `/ui/?login=success` — "LiteLLM Dashboard" |
| LangFuse | `/project/brainsos/sessions` — "Sessions \| Langfuse" |
| OpenBao | `/ui/vault/auth?with=oidc` — `auth_url` now `200` (was `403`) |
| Egress | `/efw/#/flows` — mitmproxy |
| Editor | `/editor/?folder=/data` — code-server |
| GitLeaf | `/git/` dashboard; `jsm/agent-box` page `200` |
| Mail | SOGo Inbox (5) |

Historical hot-patch gates at C1–C2 verification time: `bash -n` all scripts ✅, `verify-no-private-refs.sh` ✅, portal `tsc --noEmit` + `vite build` ✅, `pytest -k "secret or openbao or reload or portal"` → 63 passed.

### C3. Langfuse "Request Timed Out" after ~14h uptime (ClickHouse memory starvation)
- **Symptom**: Langfuse UI toasts `Request Timed Out ... scores.getScoreColumns`; web/worker logs show
  `MEMORY_LIMIT_EXCEEDED ... maximum: 1.00 GiB`; ClickHouse at 293% CPU, RSS pinned at its 1 GiB cap.
- **Root cause**: actual Langfuse data was tiny (152 events). ClickHouse's own diagnostic system logs
  (`text_log`, `trace_log`, `part_log`, `processors_profile_log`, `metric_log`, ... ~16M rows / ~400 MiB)
  grew continuously; their background merges kept RSS at the cap so every user query was rejected.
- **Fix**:
  - New [low-memory.xml](../config/clickhouse/low-memory.xml) (server): disables 18 high-churn diagnostic system logs (`<... remove="1"/>`),
    bounds `query_log` (3-day TTL), and shrinks background pools (2×2) with consistent `<merge_tree>` thresholds (`<= 2*2`).
  - New [low-memory-users.xml](../config/clickhouse/low-memory-users.xml) (default profile): `max_threads=2`,
    per-query 768 MiB cap (`805306368`), external GROUP BY/ORDER BY spill at 256 MiB (`268435456`).
  - [memory-limits.xml](../config/clickhouse/memory-limits.xml): server cap 1 GiB → 1.5 GiB (`1610612736`);
    [compose.telemetry.yml](../docker/compose/compose.telemetry.yml) (`lines 200, 211–212`): container `1280m` → `1792m`, mounts both XML profiles `:ro`.
  - [setup-lens.sh](../scripts/setup/setup-lens.sh) (`lines 140–141, 203–213`): recreates ClickHouse if `low-memory.xml` isn't mounted,
    and idempotently drops orphaned disabled system-log + superseded `query_log_N` MergeTree tables.
- **Live result** (applied via `reload-env.sh` + `setup-lens.sh --pre-up`): ClickHouse 293% CPU / 1.2 GiB →
  ~5% CPU / 548 MiB; zero `MEMORY_LIMIT` errors in Langfuse web/worker logs; Sessions page loads.

### C4. Portal OIDC/Proxy login `"Redirect URI Error"` on fresh domain
- **Symptom**: On a fresh domain, Portal / Authentik ProxyProvider login failed with `"Redirect URI Error"` during the `/outpost.goauthentik.io/callback?X-authentik-auth-callback=true` or root `?X-authentik-auth-callback=true` callback.
- **Root cause**: Authentik matches `ProxyProvider.redirect_uris` as regular expressions (`fullmatch`). While [reload-env.sh](../scripts/control/reload-env.sh) (`lines 940–945`) already escaped callback URLs with `re.escape(u)`, [setup-portal.sh](../scripts/setup/setup-portal.sh) wrote raw unescaped URL strings in its `ak shell` block, so the literal `?` acted as a regex quantifier and failed to match the callback URL.
- **Fix** ([setup-portal.sh](../scripts/setup/setup-portal.sh), `lines 155, 184–189`): imported `re` and wrapped all 4 `ProxyProvider.redirect_uris` entries in `re.escape(u)`, achieving exact parity with `reload-env.sh`.

### C5. Authentik IdP session expiry causing OIDC subsystem redirect loop after browser restart
- **Symptom**: Closing and reopening the browser kept the Portal outpost session signed in (`ProxyProvider.access_token_validity: "days=7"`), while Authentik's default browser-session IdP cookie was dropped. Navigating to embedded OIDC subsystems (such as LiteLLM) redirected the iframe to Authentik sign-in, and `ViewportFrame.tsx`'s `window.top?.location.reload()` hit the still-valid Portal outpost cookie and bounced straight back into the failing iframe in a loop.
- **Root cause**: [brainsos-portal.yaml](../config/authentik/blueprints/brainsos-portal.yaml) configured `access_token_validity: "days=7"` (`line 45`) and `refresh_token_validity: "days=30"` (`line 46`) on `brainsOS Portal Ingress`, but left `default-authentication-login` (`authentik_stages_user_login.userloginstage`) at Authentik's browser-session default (`session_duration` unset).
- **Fix**:
  - [brainsos-portal.yaml](../config/authentik/blueprints/brainsos-portal.yaml) (`lines 96–104`): added blueprint entry `default-authentication-login` (`authentik_stages_user_login.userloginstage`) with `session_duration: "days=7"` to match `ProxyProvider.access_token_validity`.
  - [ViewportFrame.tsx](../packages/brainsOS-portal/src/components/ViewportFrame.tsx) (`redirectTopWindowOnIframeAuth` at `lines 73–88`, invoked in `onLoad` at `lines 447–449`): replaced `window.top?.location.reload()` on iframe auth/invalidation paths with a 60-second `sessionStorage`-rate-limited (`brainsos:iframe-auth-redirect-at`) `window.top?.location.assign('/flows/-/default/authentication/?next=' + encodeURIComponent(back))`, routing the top window cleanly through sign-in and returning to the active tab without looping even if the IdP session expires independently.

### Addendum Backlog Status
- [ ] Wizard UI should keep polling the setup job until `completed` instead of handing off to the portal while `reload-env.sh` is still restarting services *(open — deferred beyond `0.5.3-rc7`)*.
- [x] Regression test: cold-boot order `setup-portal.sh --sync-oidc` before full `setup-secrets.sh` must leave OpenBao provisioned *(resolved in `0.5.3-rc7` Prep below via `packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py`)*.

---

## `0.5.3-rc7` Prep: Tier 1 Regression Coverage, Refreshed Local Gates & Step 6 Review Gate

### Summary of `0.5.3-rc7` Cold-Boot & Soak Fixes (C1–C5)

| Fix | Scope / Files | Summary |
| --- | --- | --- |
| **C1** | `scripts/setup/setup-secrets.sh` (`lines 266–272, 303–328, 467–474, 478–485`) | Guard `--sync-oidc` against initializing OpenBao; self-heal initialized vaults lacking least-privilege tokens via `regenerate_root_token()` + OTP; preserve existing `secret/tools` when `bao kv get` succeeds. |
| **C2** | `scripts/control/reload-env.sh` (`lines 1231–1246`), `packages/brainsOS-portal/src/components/ViewportFrame.tsx` (`lines 32–62, 439–443`) | Skip redundant `docker compose restart caddy` when `up -d` already recreated/started Caddy; retry transient iframe error pages (`chrome-error://` / blank) up to 8 times with backoff. |
| **C3** | `config/clickhouse/low-memory.xml`, `config/clickhouse/low-memory-users.xml`, `config/clickhouse/memory-limits.xml`, `docker/compose/compose.telemetry.yml` (`lines 200, 211–212`), `scripts/setup/setup-lens.sh` (`lines 140–141, 203–213`) | Disable 18 high-churn ClickHouse diagnostic system logs, bound `query_log` (3-day TTL), cap pools (`2×2`) & per-query/server/container memory (`256 MiB spill < 768 MiB query < 1.5 GiB server < 1792 MiB container`), auto-recreate ClickHouse when `low-memory.xml` is missing, and prune stale diagnostic MergeTree tables. |
| **C4** | `scripts/setup/setup-portal.sh` (`lines 155, 184–189`) | Import `re` and wrap all 4 `ProxyProvider.redirect_uris` callback patterns in `re.escape(u)`, matching `reload-env.sh`. |
| **C5** | `config/authentik/blueprints/brainsos-portal.yaml` (`lines 96–104`), `packages/brainsOS-portal/src/components/ViewportFrame.tsx` (`lines 73–88, 447–449`) | Persist `default-authentication-login` `session_duration: "days=7"` matching `ProxyProvider.access_token_validity`; replace `window.top?.location.reload()` with 60s-guarded top-window `/flows/-/default/authentication/?next=...` redirect. |

### Tier 1 Regression Test Coverage (`packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py`)

Added `packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py` (`14` test functions / **`17` collected `@pytest.mark.tier1` test items**) exercising the real shell scripts (via isolated `tmp_path` + `fake_bin/docker` shims), XML/YAML configs, Compose overlays, AST/ORM-stubbed `ak shell` blocks, and Portal component guards:

| Fix | Collected `@pytest.mark.tier1` Tests (17 total) | Assertions Verified |
| --- | --- | --- |
| **C1** *(6 items)* | `test_c1_setup_secrets_sync_oidc_skips_uninitialized_openbao`<br>`test_c1_setup_secrets_self_heals_missing_tokens_via_regenerate_root_token`<br>`test_c1_setup_secrets_skips_regenerate_root_token_when_tokens_exist` *(3 cases: `("writer", "oidc")`, `("writer",)`, `("oidc",)`)*<br>`test_c1_setup_secrets_preserves_existing_secret_tools_when_kv_get_succeeds` | `--sync-oidc` exits `0`, warns, and never invokes `bao operator init`/`generate-root`/`unseal`/`write auth/oidc`; missing-token initialized vault invokes `bao operator generate-root` with stdin unseal key (never `argv`), provisions policies/AppRole/`0600` tokens/OIDC, revokes regenerated root token, and keeps `root_token` stripped from `openbao-seal.json`; negative guard skips `generate-root` when either token file exists; existing `secret/tools` is never overwritten via `bao kv put`. |
| **C3** *(5 items)* | `test_c3_compose_telemetry_mounts_low_memory_profiles_and_mem_limit`<br>`test_c3_clickhouse_low_memory_xml_disables_18_logs_bounds_query_log_and_pools`<br>`test_c3_clickhouse_users_and_memory_limits_budget_consistency`<br>`test_c3_setup_lens_recreates_clickhouse_when_low_memory_xml_missing`<br>`test_c3_setup_lens_skips_recreate_when_present_and_prunes_stale_tables` | `compose.telemetry.yml` sets `mem_limit: ${CLICKHOUSE_MEM_LIMIT:-1792m}` + 4 `:ro` mounts without `compose.appliance.yml` overrides; `low-memory.xml` removes exact 18 logs, sets 3-day `query_log` TTL, `2×2` pools, and `merge_tree` caps `<= 4`; memory ladder `256 MiB == 256 MiB < 768 MiB < 1.5 GiB < 1792 MiB` (`>= 256 MiB` headroom); `setup-lens.sh --pre-up` recreates when `low-memory.xml` is absent, or skips recreate and runs `DROP TABLE IF EXISTS system.<name> SYNC;` for all 18 disabled logs + `query_log_N`. |
| **C4** *(4 items)* | `test_c4_setup_portal_ast_and_escaped_proxy_redirect_uris`<br>`test_c4_setup_portal_and_reload_env_proxy_redirect_parity`<br>`test_c4_setup_portal_fake_docker_execution` *(2 cases: `demo.brainsos.ai`, `local.brainsos.ai`)* | AST verifies `import re` + `re.escape`; stubbed `ak shell` execution verifies all 4 escaped regex patterns `re.fullmatch` literal URLs and reject unescaped `?`/`.` ambiguities; exact parity with `reload-env.sh` (`redirect_uris`, `external_host`, `cookie_domain`, `days=7` / `days=30`); full behavioral `setup-portal.sh` run via `fake_bin/docker` captures expected `ProxyProvider` fields. |
| **C5** *(1 item)* | `test_c5_authentik_blueprint_persists_login_session_duration` | Custom `_AuthentikBlueprintLoader` verifies `default-authentication-login` (`authentik_stages_user_login.userloginstage`) has `session_duration == "days=7"`, matching `brainsOS Portal Ingress` `access_token_validity == "days=7"`. |
| **C2** *(1 item)* | `test_c2_reload_env_single_caddy_restart_and_viewport_retry` | Verifies `CADDY_CID_BEFORE` / `CADDY_STARTED_BEFORE` / `CADDY_CID_AFTER` / `CADDY_STARTED_AFTER` single-restart guard in `reload-env.sh` and `chrome-error://` + `dataset.retryCount` + `brainsos:iframe-auth-redirect-at` + `window.top?.location.assign(` in `ViewportFrame.tsx` (paired with Portal `npm run build`). |

*(Note: Tracked GitHub Issue `#431` also adds the upgraded Tier 2–4 AMI verification scripts and 92 offline unit/mock tests in `packages/brainsOS-appliance/tests/test_ami_verification_suite.py`, documented separately in [appliance-verification-test-plan.md](./appliance-verification-test-plan.md) and [2026-12-03-ticket431.md](./2026-12-03-ticket431.md).)*

### Refreshed `0.5.3-rc7` Local Validation Gates

Executed on branch `0.5.3` (working tree with C1–C5 fixes + Tier 1–4 verification additions):

```text
=== Gate 1: Shell Script Syntax ===
$ find scripts packages/brainsOS-appliance docker -type f -name "*.sh" -exec bash -n {} +
(exit 0)

=== Gate 2: Docker Compose Topology (Base + Appliance Overlay) ===
$ docker compose config -q && docker compose -f docker-compose.yml -f docker/compose/compose.appliance.yml config -q
(exit 0)

=== Gate 3: Zero Private Fleet Leakage (Rule 11 & Rule 14) ===
$ ./scripts/verify/verify-no-private-refs.sh --ticket 431

🛡️  brainsOS Private Fleet Leakage Audit (Rule 11 & Rule 14)

[INFO] Auditing staged changes in git index...
[INFO] No staged changes to audit.
[INFO] Auditing core packages, config, scripts, and root architecture specs...

[SUCCESS] Zero private fleet references found! Repository and issue tracker are clean.
(exit 0)

=== Gate 4: Portal TypeScript & Production Bundle (covers C2/C5 ViewportFrame.tsx) ===
$ (cd packages/brainsOS-portal && npm run build) | cat

> brainsos-portal@1.0.0 build
> tsc && vite build

vite v7.3.7 building client environment for production...
transforming...
✓ 1610 modules transformed.
rendering chunks...
computing gzip size...

(!) Some chunks are larger than 500 kB after minification. Consider:
- Using dynamic import() to code-split the application
- Use build.rollupOptions.output.manualChunks to improve chunking: https://rollupjs.org/configuration-options/#output-manualchunks
- Adjust chunk size limit for this warning via build.chunkSizeWarningLimit.
dist/index.html                   1.16 kB │ gzip:   0.67 kB
dist/assets/index-C-KZsD1d.css   48.93 kB │ gzip:   8.68 kB
dist/assets/index-B4svbFBn.js   737.61 kB │ gzip: 193.40 kB
✓ built in 1.25s
(exit 0; relative ./assets/ confirmed in dist/index.html)

=== Gate 5: Python Lint (Ruff & Mypy) ===
$ .venv/bin/ruff check packages/ scripts/verify/helpers/browser_e2e.py
All checks passed!
$ .venv/bin/mypy packages/
Success: no issues found in 181 source files
(exit 0)

=== Gate 6: Tier 1 Cold-Boot Regression Suite ===
$ .venv/bin/pytest -q packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py
[... progress dots & 3 PytestWarning lines ...]
17 passed, 3 warnings in 5.28s
(exit 0)

=== Gate 7: Combined Appliance Regression + Verification Harness Suites ===
$ .venv/bin/pytest -q packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py packages/brainsOS-appliance/tests/test_ami_verification_suite.py packages/brainsOS-appliance/tests/test_v053_ci_and_scripts.py
[... progress dots & 3 PytestWarning lines ...]
127 passed, 3 warnings in 34.10s
(exit 0)

=== Gate 8: Full Pytest Suite (excluding 2 pre-existing #419 assertions) ===
$ .venv/bin/pytest -q packages/*/tests -k "not (test_f6_05_compose_telemetry_disables_langfuse_account_linking or test_t3_06_f6_f7_cognito_linking_and_self_hosted_authentik_theme)"
[... progress dots & 3 PytestWarning lines ...]
1234 passed, 2 skipped, 2 deselected, 3 warnings in 135.86s (0:02:15)
(exit 0)
```

> **Honest Note on Pre-Existing `#419` Failures**: The 2 deselected tests (`test_f6_05_compose_telemetry_disables_langfuse_account_linking` at `test_e2e_v053_tier1.py:560` and `test_t3_06_f6_f7_cognito_linking_and_self_hosted_authentik_theme` at `test_e2e_v053_tier3.py:211`) are pre-existing mismatches from `#419` (`4ca399d` / `6d39a60`), which intentionally set `AUTH_CUSTOM_ALLOW_ACCOUNT_LINKING=true` in `docker/compose/compose.telemetry.yml` to fix Langfuse SSO login while those two assertions still expect `"false"`. Neither is caused by C1–C5 or `0.5.3-rc7` Prep, and both remain intentionally untouched out of scope.

### Local Web Preview URLs & `ViewportFrame.tsx` Verification Note (`AGENTS.md` Step 6)

Because C2/C5 modified `packages/brainsOS-portal/src/components/ViewportFrame.tsx` (`lines 32–62, 73–88`, invoked in `onLoad` at `lines 439–449`), local UI inspection uses the Portal Vite server (`packages/brainsOS-portal/vite.config.ts` binds `server: { port: 3000, host: '0.0.0.0' }` for `dev` and Vite's default `4173` for `preview`):

- **Production Preview** (`cd packages/brainsOS-portal && npm run preview -- --host 0.0.0.0 --port 4173`):
  - Localhost: `http://localhost:4173/`
  - LAN: `http://<host-lan-ip>:4173/`
- **Dev Server** (`cd packages/brainsOS-portal && npm run dev`):
  - Localhost: `http://localhost:3000/`
  - LAN: `http://<host-lan-ip>:3000/`
- **Interaction & Rendering Points to Verify**:
  1. Confirm Portal shell renders cleanly in desktop and `390x844` mobile viewport emulation without console/TypeScript runtime errors.
  2. Inspect `ViewportFrame.tsx` behavior against live/mocked subsystem URLs: transient iframe error pages (`chrome-error://` or blank load) schedule backoff retries (`dataset.retryCount` up to `8` at `1500 * (attempts + 1)` ms), and Authentik flow redirects inside an iframe trigger the 60s `sessionStorage`-guarded (`brainsos:iframe-auth-redirect-at`) top-window redirect to `/flows/-/default/authentication/?next=...` instead of looping on `location.reload()`.
  3. *(Note for human reviewer: no background dev/preview server was left running by this documentation pass; launch locally with either command above during Step 6 review.)*

### `AGENTS.md` Step 6 Pre-Commit Review Gate Status

- **STOPPED at `AGENTS.md` Step 6 Pre-Commit Review Gate**:
  - Zero `git commit`, `git push`, `gh pr create`, or AMI bake operations (`scripts/control/build-ami.sh`) have been executed.
  - Untracked `docs/epics/environmental-telemetry/` remains completely untouched and excluded.
  - Post-mortem EC2 instances (`i-0ad11b68e1d99ddfd`, `i-0ca0b1c41937d7bfb`) remain untouched, with zero live EC2 launches.
  - Awaiting explicit human review and approval before proceeding to Step 7 (`git commit` / `git push` / `gh pr create`) or baking `0.5.3-rc7`.
