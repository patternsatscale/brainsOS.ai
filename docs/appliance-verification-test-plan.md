# brainsOS Appliance Verification Test Plan (Tiers 1–4)

**Applies to**: `brainsOS` ARM64 Appliance Releases (e.g., `0.5.3-rc7`+)  
**Tracked Issue**: [#431](https://github.com/patternsatscale/brainsOS.ai/issues/431) (extending `#320`, `#421`)  
**Audience**: Human Maintainers & AI Engineering Agents  
**Operating Discipline**: All work follows [AGENTS.md](../AGENTS.md), including **Rule 8** (script-driven validation), **Rule 11 & Rule 14** (zero private fleet leakage), **Rule 13** (`.env` execution precondition), and the **Step 6 Pre-Commit Review Gate**.

---

## 1. Overview & Tiered Verification Architecture

`brainsOS` uses a 4-tier verification pyramid to ensure every release candidate passes offline regression guards before AMI baking, and passes cold-boot provisioning, authenticated browser E2E, reboot recovery, and 12–24h memory-ceiling soak before public promotion.

| Tier | Name | Primary Harness / Suite | Execution Target | Live AWS / Cost | When Run |
| --- | --- | --- | --- | --- | --- |
| **Tier 1** | Offline Unit, Regression & Static Gates | `packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py`, `test_ami_verification_suite.py`, `test_v053_ci_and_scripts.py`, CI/local gates | Local workstation / CI | None (`$0`) | Every code change, pre-commit, pre-bake |
| **Tier 2** | Cold-Boot + First-Boot Wizard Audit | `scripts/verify/verify-ami-coldboot.sh` | Fresh EC2 `c7g.xlarge` from candidate AMI (or `--existing-instance`) | EC2 + SSM | Immediately after baking private candidate AMI |
| **Tier 3** | Authenticated Browser E2E + Reboot | `scripts/verify/verify-ami-browser-e2e.sh` + `scripts/verify/helpers/browser_e2e.py` | Headless Chrome CDP -> live appliance HTTPS + EC2 reboot via SSM | EC2 + SSM | Immediately after Tier 2 (using `--keep-instance`) |
| **Tier 4** | 12–24h Soak & Telemetry Memory Ceiling | `scripts/verify/verify-ami-soak.sh` | Live EC2 via SSM (`--instance-id`), host (`--local`), or `--snapshot-file` | EC2 + SSM (12–24h) | Before promoting private AMI to public |

*(Tiers 2–4 share `scripts/verify/helpers/ami_common.sh` for `--json` stderr logging, portable Base64 encoding, SSM command polling, and `brainsos_load_env` partial-tree fallback.)*

### Global Preconditions & Guardrails
1. **Rule 13 (`.env` Precondition)**: Never execute local test suites or runtime verification scripts unless `.env` exists in the repository root. On an unconfigured clone with no `.env`, **STOP** before running scripts.
2. **Rule 11 & Rule 14 (Zero Private Leakage & Exclusions)**: Never pass private fleet repository identifiers or developer paths into scripts, issues, PRs, or test artifacts. Gate with `./scripts/verify/verify-no-private-refs.sh`. Keep `docs/epics/environmental-telemetry/` completely unread, untouched, and unstaged.
3. **Post-Mortem / Production Instance Safety**: Never point `--existing-instance`, `--instance-id`, or `--reboot` at post-mortem instances (`i-0ad11b68e1d99ddfd`, `i-0ca0b1c41937d7bfb`) or production appliances without explicit human authorization.
4. **Dry-Run Before Live AWS**: Always run `--dry-run --json` on Tier 2–4 scripts before invoking live AWS EC2/SSM operations.
5. **Secret Hygiene**: Never pass or echo raw root tokens, LiteLLM virtual keys, or plaintext operator passwords in logs, JSON reports, or committed files; prefer `BRAINSOS_VERIFY_PASSWORD` or `--password-file` (`0600`) for Tier 3.

---

## 2. Human vs. AI Collaboration & Handoff Matrix

| Phase | AI Agent Responsibility | Human Maintainer Responsibility | Hard Handoff / Gate |
| --- | --- | --- | --- |
| **1. Tier 1 & Prep (Gate 1)** | Implement fixes/tests; run all Tier 1 offline gates (`bash -n`, `verify-no-private-refs.sh`, `docker compose config`, `npm run build`, `ruff`, `pytest`, Tier 2–4 `--dry-run`); write Step 6 walkthrough in `docs/`; **STOP at Step 6**. | Inspect diff, test logs, and local UI preview URLs (if UI changed). Approve commit/PR and authorize AMI bake. | **`AGENTS.md` Step 6 Gate**: AI **STOPS**; Human explicitly approves commit/push/PR and authorizes AMI bake. |
| **2. Private AMI Bake (Gate 2)** | After approval, stage/commit/PR or run `./scripts/control/build-ami.sh --dry-run`. | Authorize live Packer bake (`./scripts/control/build-ami.sh --incremental --ref <ref>`) and AWS account/region budget. | Human supplies/confirms private candidate `ami-<id>` and region (`us-east-1`). |
| **3. Tier 2 — Cold-Boot (Gate 3)** | Run `verify-ami-coldboot.sh --dry-run`, then live `--ami <ami-id> --keep-instance --json`; verify all 11 checks pass; pass `PUBLIC_DNS`, `INST_ID`, `superuser_username`, and operator credential handle (`--password-file` / `BRAINSOS_VERIFY_PASSWORD`, never logged) to Tier 3. | Authorize EC2 `c7g.xlarge` launch and `--keep-instance` retention; review Tier 2 JSON report if any check fails. | Tier 2 JSON `"passed": true` + `INST_ID` + `PUBLIC_DNS` handed to Tier 3. |
| **4. Tier 3 — Browser + Reboot (Gate 4)** | Run `--check-browser` and `--dry-run`, then live `verify-ami-browser-e2e.sh --instance-id <i-id> --reboot --screenshot-dir <dir> --json`; inspect all 8 tabs, OpenBao dark theme metrics, cookie restart persistence, and post-reboot recovery. | Authorize EC2 reboot (`--reboot`); spot-check captured `tab-*.png` screenshots (especially OpenBao Obsidian theme and Portal iframes) and custom-domain/BYOD visual sign-off if applicable. | Tier 3 JSON `"passed": true` (`initial_pass` and `post_reboot_pass`) hands instance to Tier 4 soak. |
| **5. Tier 4 — 12–24h Soak (Gate 5)** | Start/monitor `verify-ami-soak.sh` (`--interval-seconds 300` or scheduled `--snapshot-only` milestones); log T+0h..T+24h metrics in the Soak Operational Checklist. | Approve 12–24h EC2 runtime window and spend; optionally generate interactive Portal/LLM/Langfuse traffic; review final T+12h/T+24h JSON snapshot. | Tier 4 JSON `"passed": true` (`failed_checks: []`) -> Human authorizes teardown and release promotion. |
| **6. Teardown & Release** | Optionally run `verify-ami-vulnerabilities.sh --ami <ami-id> --json`; confirm ephemeral test EC2 instances/SGs are terminated once approved. | Execute or approve `./scripts/control/build-ami.sh --promote <ami-id>` (after BPA pre-flight) and publish release notes. | Release published; zero orphaned EC2 instances left running. |

---

## 3. Tier 1 — Offline Unit, Regression & Static Validation Gates

### Purpose & Scope
Verify all C1–C5 cold-boot/soak fixes, Tier 2–4 verification harness CLI/behavioral contracts, shell syntax, Compose topology + Rule-6 DB isolation, zero private fleet references, Portal TypeScript/Vite build (`./assets/` relative paths), Infra TypeScript typecheck, and Python linting/typing completely offline without AWS calls or a running Docker daemon.

### Preconditions
- `.env` exists in repository root (`AGENTS.md` Rule 13 — stop if missing before running scripts that source `.env`).
- `.venv/` exists with `pytest`, `ruff`, `mypy`, `pyyaml`, and editable workspace packages installed.
- `packages/brainsOS-portal/node_modules/` and `infra/node_modules/` installed.
- `docker` CLI available in `PATH` (for `docker compose config -q`).
- `docs/epics/environmental-telemetry/` remains completely unread and untouched.

### Exact Runnable Commands

#### A. Targeted Offline Regression & Harness Suites
```bash
# C1–C5 cold-boot & soak regression suite (17 @pytest.mark.tier1 items)
.venv/bin/pytest packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py -v

# Combined Tier 1 + Tier 2–4 offline harness + CI parity suites (17 + 92 + 18 = 127 passed)
.venv/bin/pytest packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py packages/brainsOS-appliance/tests/test_ami_verification_suite.py packages/brainsOS-appliance/tests/test_v053_ci_and_scripts.py -v

# Tier 2–4 CLI --help and --dry-run --json offline contract smoke checks
./scripts/verify/verify-ami-coldboot.sh --dry-run --ami ami-0123456789abcdef0 --json
./scripts/verify/verify-ami-browser-e2e.sh --dry-run --url https://verify.example.test --username verifyops --password testpass --json
./scripts/verify/verify-ami-soak.sh --dry-run --instance-id i-0123456789abcdef0 --json
```

#### B. Full Local CI & Pre-Commit Validation Gates
```bash
# 1. Shell script syntax across scripts, appliance packer/systemd, and docker
find scripts packages/brainsOS-appliance docker -type f -name "*.sh" -exec bash -n {} +

# 2. Private fleet leakage & tracked secret pattern audit (Rule 5, 11, 14)
./scripts/verify/verify-no-private-refs.sh --ticket 431

# 3. Declarative fleet manifest check
.venv/bin/python -c "import yaml, os; p = 'config/default_settings/agents.yaml' if os.path.exists('config/default_settings/agents.yaml') else 'config/agents.yaml'; data = yaml.safe_load(open(p)); assert 'agents' in data"

# 4. Docker Compose base + appliance overlay topology validation
docker compose config -q && docker compose -f docker-compose.yml -f docker/compose/compose.appliance.yml config -q

# 5. Portal production build (TypeScript + Vite; guards C2/C5 ViewportFrame.tsx and relative ./assets/)
(cd packages/brainsOS-portal && npm run build)
grep -q '"\./assets/' packages/brainsOS-portal/dist/index.html

# 6. Infra TypeScript typecheck
(cd infra && npm run typecheck)

# 7. Python lint & targeted typecheck (full `make lint` runs ruff + mypy across all packages/)
.venv/bin/ruff check packages/ scripts/verify/helpers/browser_e2e.py
.venv/bin/mypy packages/brainsOS-appliance/tests/test_rc7_coldboot_regressions.py packages/brainsOS-appliance/tests/test_ami_verification_suite.py

# 8. Full pytest suite (filtered for known pre-existing #419 if unresolved, and unfiltered for honest reporting)
.venv/bin/pytest -q packages/*/tests -k "not (test_f6_05_compose_telemetry_disables_langfuse_account_linking or test_t3_06_f6_f7_cognito_linking_and_self_hosted_authentik_theme)"
# Full unfiltered run:
.venv/bin/pytest -q packages/*/tests
```

### Expected Assertions (C1–C5 & Harness Contracts)
- **C1 (`scripts/setup/setup-secrets.sh`)**:
  - `--sync-oidc` on uninitialized OpenBao logs `[WARN] OpenBao is not initialized yet`, exits `0`, and never invokes `bao operator init`, `generate-root`, `unseal`, or `write auth/oidc`.
  - Initialized OpenBao with seal file and missing tokens triggers `regenerate_root_token()` via `bao operator generate-root` (unseal key passed via stdin only, never `argv`), provisions policies/AppRole/writer/oidc-sync tokens (`0600`), revokes one-time root token, and never stores `root_token` in `openbao-seal.json`.
  - Negative guard: `regenerate_root_token()` is skipped if writer or OIDC-sync token already exists; `secret/tools` is preserved whenever `bao kv get -format=json secret/tools` succeeds.
- **C2 (`scripts/control/reload-env.sh`, `packages/brainsOS-portal/src/components/ViewportFrame.tsx`)**:
  - `reload-env.sh` tracks `CADDY_CID_BEFORE/AFTER` and `CADDY_STARTED_BEFORE/AFTER` to avoid double Caddy restarts after `docker compose up -d caddy`.
  - `ViewportFrame.tsx` detects `chrome-error://`, retries with `dataset.retryCount` (up to `8`), tracks `brainsos:iframe-auth-redirect-at`, breaks out via `window.top?.location.assign(...)`, and compiles cleanly under `tsc && vite build`.
- **C3 (`config/clickhouse/*.xml`, `docker/compose/compose.telemetry.yml`, `scripts/setup/setup-lens.sh`)**:
  - `compose.telemetry.yml` sets `mem_limit: ${CLICKHOUSE_MEM_LIMIT:-1792m}` and mounts `lens-keeper.xml`, `memory-limits.xml`, `low-memory.xml`, and `low-memory-users.xml` (not overridden by `compose.appliance.yml`).
  - `low-memory.xml` removes all **18** diagnostic logs (`trace_log`, `text_log`, `metric_log`, `latency_log`, `error_log`, `asynchronous_metric_log`, `query_thread_log`, `query_views_log`, `query_metric_log`, `part_log`, `session_log`, `processors_profile_log`, `opentelemetry_span_log`, `asynchronous_insert_log`, `backup_log`, `s3queue_log`, `blob_storage_log`, `background_schedule_pool_log`), sets `system.query_log` `TTL event_date + INTERVAL 3 DAY DELETE`, `flush_interval_milliseconds=7500`, `background_pool_size=2`, `background_merges_mutations_concurrency_ratio=2`, `max_concurrent_queries=32`, and mutation/optimize pool thresholds `<= 2 * 2`.
  - Ascending memory budget: `256 MiB` external group/sort spill (`low-memory-users.xml`) < `768 MiB` per-query (`low-memory-users.xml`) < `1.5 GiB` server (`memory-limits.xml`) < `1792 MiB` container (`compose.telemetry.yml`).
  - `setup-lens.sh --pre-up` recreates `brainsos-telemetry-clickhouse` if `low-memory.xml` is absent and drops orphaned MergeTree diagnostic tables when present.
- **C4 (`scripts/setup/setup-portal.sh`, `scripts/control/reload-env.sh`)**:
  - Both scripts import `re` and call `re.escape(u)` on all 4 `ProxyProvider.redirect_uris` URLs (`https://<domain>/outpost.goauthentik.io/callback?X-authentik-auth-callback=true`, `https://<domain>?X-authentik-auth-callback=true`, `https://local.brainsos.ai/outpost.goauthentik.io/callback?X-authentik-auth-callback=true`, `https://local.brainsos.ai?X-authentik-auth-callback=true`) with zero unescaped `?`.
- **C5 (`config/authentik/blueprints/brainsos-portal.yaml`)**:
  - `default-authentication-login` `UserLoginStage` sets `session_duration: "days=7"`, matching `brainsOS Portal Ingress` `ProxyProvider.access_token_validity: "days=7"`.
- **R2 Harness Parity (`test_ami_verification_suite.py`)**:
  - All Tier 2–4 scripts are executable, non-symlinks, pass `bash -n`, use single-quoted Python heredocs, contain zero private fleet references, and pass all mock AWS/SSM/Docker/CDP tests.

### Concrete Pass/Fail Criteria
- **PASS**:
  1. All local gates exit `0` (`bash -n`, `docker compose config -q` base + appliance overlay, `verify-no-private-refs.sh`, `ruff check`, Portal `npm run build` producing relative `./assets/` paths in `dist/index.html`).
  2. `test_rc7_coldboot_regressions.py` (`17 passed`) + `test_ami_verification_suite.py` (`92 passed`) + `test_v053_ci_and_scripts.py` (`18 passed`) = **`127 passed, 0 failed`**.
  3. Tier 2–4 `--dry-run --json` commands exit `0` and emit `"passed": true` with `planned_checks` / `tabs` / `checks` populated.
  4. Zero files modified/created in `docs/epics/environmental-telemetry/`, and zero symbolic links in the repository (Rule 8).
- **FAIL**: Any non-zero exit code on the gates above, any leaked private ref or tracked secret/DB file, any symlink, any unquoted Python heredoc with `$`, or any failure in the `127`-test suite blocks AMI baking. *(Note: if the full unfiltered `packages/*/tests` run fails solely on the 2 pre-existing `#419` `AUTH_CUSTOM_ALLOW_ACCOUNT_LINKING` assertions, record the exact output honestly in the walkthrough; `make lint` / `mypy packages/` passes cleanly after `brainsos_telemetry/system_api/` modularization.)*

### Tier 1 Human vs. AI Handoff Roles
- **AI**: Runs all Tier 1 suites and local static gates, runs Tier 2–4 `--dry-run --json`, drafts Step 6 walkthrough (`docs/2026-12-03-ticket431.md` / `docs/2026-11-29-rc6-regression-fixes.md`), and **STOPS at `AGENTS.md` Step 6**.
- **Human**: Reviews diff, gate outputs, and local Portal preview (if UI changed); approves commit/PR (`Step 7`) and authorizes live Packer AMI bake (`build-ami.sh`).

---

## 4. Tier 2 — Automated Cold-Boot + First-Boot Wizard Verification

### Purpose & Scope
Boot a clean ARM64 `c7g.xlarge` EC2 instance from a candidate private AMI (`--ami <ami-id>`), or audit an existing instance (`--existing-instance <i-id>`), verifying pre-wizard readiness (`503 -> 200/302`, zero `404`), bare-IP `302` redirect, First-Boot Wizard API completion, external Authentik SSO redirect, and an 11-point SSM subsystem audit covering C1, C3, C4, C5, and Rule-2 boundaries.

### Preconditions
- `.env` exists locally (Rule 13).
- Candidate AMI ID (`^ami-[0-9a-f]{8,17}$`) is `available` in `--region` (default `us-east-1`), or `--existing-instance` (`^i-[0-9a-f]{8,17}$`) is `running` with SSM `PingStatus == Online`.
- `aws` CLI v2 authenticated with EC2 (`run-instances`, `describe-instances`, `wait`, `terminate-instances`, security group management), IAM (`get-instance-profile` for `BRAINSOS_IAM_PROFILE`, default `brainsos-appliance`), and SSM (`describe-instance-information`, `send-command`, `get-command-invocation`).
- Local `python3` (or `.venv/bin/python`) and `curl` available.
- Allowed flags on `scripts/verify/verify-ami-coldboot.sh`: `--ami` OR `--existing-instance`, `--region`, `--instance-type` (`c7g.xlarge`), `--domain` / `--local-domain`, `--unit-name`, `--tls-mode` (`internal|acme|route53`), `--superuser-username`, `--superuser-password`, `--skip-wizard`, `--keep-instance`, `--json`, `--dry-run`, `-h`/`--help`.
- `--superuser-username` (default `verifyops`) matches `^[a-zA-Z0-9._-]{2,64}$` and is **not** `admin` or `akadmin` (rejected by the First-Boot Wizard).
- `--superuser-password` (or `BRAINSOS_VERIFY_PASSWORD`, or auto-generated via `secrets` if omitted) is `>= 8` characters with uppercase, lowercase, digit, and special character, and differs from username and instance ID.

### Exact Runnable Commands

#### A. Offline / Dry-Run Validation
```bash
./scripts/verify/verify-ami-coldboot.sh --help
./scripts/verify/verify-ami-coldboot.sh --dry-run --ami ami-0123456789abcdef0 --json
./scripts/verify/verify-ami-coldboot.sh --dry-run --existing-instance i-0123456789abcdef0 --skip-wizard --json
```

#### B. Live Execution
```bash
# 1. Standard cold-boot verification (auto-terminates ephemeral instance & temporary SG on exit)
./scripts/verify/verify-ami-coldboot.sh --ami <ami-id> --region us-east-1 --json

# 2. Cold-boot verification keeping instance alive for Tier 3 + Tier 4 chaining
#    (Supply BRAINSOS_VERIFY_PASSWORD via env rather than shell-history CLI args)
BRAINSOS_VERIFY_PASSWORD='<STRONG_OPERATOR_PASSWORD>' \
  ./scripts/verify/verify-ami-coldboot.sh \
  --ami <ami-id> \
  --region us-east-1 \
  --instance-type c7g.xlarge \
  --domain verifyops.aws.cloud.brainsos.ai \
  --unit-name "Coldboot Verify Box" \
  --tls-mode internal \
  --superuser-username verifyops \
  --keep-instance \
  --json

# 3. Inspect an already-running instance without launching/terminating EC2
./scripts/verify/verify-ami-coldboot.sh --existing-instance <i-id> --region us-east-1 --skip-wizard --json
```

### Expected Assertions (11 JSON `checks`)
| Check Key | Verification Mechanism | Expected Result |
| --- | --- | --- |
| `prewizard_http` | Poll `https://<PUBLIC_DNS>/` up to 120 × 5s | Transitions `503` -> `200` (with `/editor/` returning `302`) or `302 -> /application/o/authorize/`; **zero `404` responses**; `/api/v1/system/identity` returns `firstboot_wizard_completed == false` before wizard. |
| `bare_ip_redirect` | `curl -sk https://<PUBLIC_IP>/` | HTTP **`302`**. |
| `wizard_api` | `identity` -> `csrf` -> `firstboot/session` -> `setup` -> poll `/api/v1/system/jobs/<id>` & `/api/v1/system/identity` | `/csrf` (`200` + `brainsos_csrf_token`), `/firstboot/session` (`200` + `authenticated: true`), `/setup` returns `X-Job-ID: job-*`, job JSON finishes `status == "success"` & `exit_code == 0`, `/identity` flips `firstboot_wizard_completed`: `false` -> `true`, `/` redirects `302 -> /application/o/authorize/` (or `"skipped"` when `--skip-wizard` is passed). |
| `authentik_redirect_ok` | `curl -sk` & `curl -sk -L --max-redirs 5` on `https://<PUBLIC_DNS>/` | `302` to `/application/o/authorize/`; follow-up not `400`/`000`/`>= 500`; body has zero `"Redirect URI Error"` (**C4**). |
| `containers_healthy` | SSM `systemctl`, `127.0.0.1:8000/health/liveness`, job JSON, `docker inspect` (25 containers), `docker ps -a` | `brainsos.service` active; liveness `200`; all **`25/25`** core `brainsos-*` containers `Status=running`, `Healthy`, **`RestartCount == 0`**; zero `created|exited|paused|dead|restarting` containers. |
| `openbao` | SSM file modes + `docker exec brainsos-control-secrets` (`bao` + `wget`, tokens/payloads via stdin) | `openbao-seal.json`, `openbao-system-api.token`, `openbao-oidc-sync.token`, `egress-approle.env` all mode **`0600`** & non-empty; `root_token` **absent** from `openbao-seal.json`; `initialized == true` & `sealed == false`; `kv get secret/tools` `rc=0`; `sys/internal/ui/mounts` has `oidc/` (unauth + auth) and `secret/` (auth); `auth/oidc/config` (`oidc_client_id == "openbao-vault"`, `default_role == "admin"`) & `role/admin` (`openbao-admin`) active; `auth/approle/login` succeeds, reads `secret/tools`, and revokes (**C1**). |
| `authentik_config` | SSM `docker exec -i brainsos-app-auth-server ak shell` | All `ProxyProvider.redirect_uris` have zero unescaped `?` (`re.search(r"(?<!\\)\?", u) is None`) (**C4**); `UserLoginStage("default-authentication-login").session_duration == "days=7"` (**C5**). |
| `sandbox_gateway` | SSM `docker run --rm --network brainsos-sandbox-net brainsos-runner-base:latest` | `GET http://litellm:4000/v1/models` returns **`200`** with `data` list; all 6 admin/control probes (`GET litellm:4000/health/liveness`, `GET litellm:4000/ui/`, `POST litellm:4000/key/generate`, `GET litellm:4000/v1/keys`, `GET litellm:4000/config/list`, `GET lens:4318/api/v1/traces`) return **`403`** (**Rule 2**). |
| `gitea` | SSM `/opt/brainsos/data` git + `brainsos-app-git` curl (`-K -` stdin) | `HEAD` valid; `remote.origin.url` ends in `/<superuser>/agent-box.git`; `.git/credentials` mode **`0600`**; `/api/healthz` **`200`**; `GET /api/v1/repos/<superuser>/agent-box` **`200`**. |
| `clickhouse` | SSM `brainsos-telemetry-clickhouse` file checks, `clickhouse-client`, `docker inspect/stats` | `low-memory.xml` & `low-memory-users.xml` present; **`0`** of 18 disabled diagnostic tables in `system.tables`; `HostConfig.Memory > 0`; RSS **`< 50.0%`** (**C3**). |
| `fleet_and_mail` | SSM `/opt/brainsos/data/` files + `doveadm user` + inbound ping mail | `agents.yaml`, `runners.yaml`, `terrastella/SOUL.md`, `ping/SOUL.md`, `hermes/config.yaml` exist; `doveadm user <superuser>@<local_domain>` `rc=0`; `POST /api/v1/mail/inbound` returns `"enqueued"` and `"Re: Coldboot Ping Test"` matching `Message-ID` arrives in `admin/Maildir/{new,cur}` within **20s**. |

### Concrete Pass/Fail Criteria
- **PASS**: Script exits **`0`** and stdout `--json` reports `"passed": true` with all 11 checks `"passed"` (or `"skipped"` for `wizard_api` only when `--skip-wizard` is explicitly supplied).
- **FAIL**: Any non-zero exit code or `"passed": false`, any `404` window during cold boot, any container `RestartCount != 0`, OpenBao sealed/unprovisioned or `root_token` present in seal file, unescaped Authentik `?`, `session_duration != "days=7"`, `sandbox-gateway` returning non-`403` on admin endpoints, or ClickHouse RSS `>= 50.0%`. Ephemeral instances are auto-terminated on exit unless `--keep-instance` or `--existing-instance` was set.

### Tier 2 Human vs. AI Handoff Roles
- **Human**: Supplies candidate private `ami-<id>` and authorizes AWS `c7g.xlarge` launch / `--keep-instance` budget; never authorizes touching post-mortem instances.
- **AI**: Runs `--dry-run --json` first, executes `verify-ami-coldboot.sh`, validates all 11 checks pass (`"passed": true`), and passes `INST_ID`, `PUBLIC_DNS`, `superuser_username`, and credential handle (`BRAINSOS_VERIFY_PASSWORD` / `--password-file`, never logged) to Tier 3.

---

## 5. Tier 3 — Authenticated Browser E2E + Reboot Verification

### Purpose & Scope
Drive a real headless Chrome/Chromium CDP session (`scripts/verify/helpers/browser_e2e.py`) through Authentik SSO login, validate all 8 Portal subsystem tabs without connection-refused/`403`/`5xx` errors, verify OpenBao Obsidian dark theme CSS/luminance/non-inversion, simulate a browser restart retaining only persistent cookies (`days=7`), and optionally reboot the EC2 instance (`--reboot`) to confirm full stack + OpenBao unseal + UI recovery.

### Preconditions
- `.env` exists locally (Rule 13).
- Appliance already completed First-Boot Wizard (e.g., Tier 2 `--keep-instance`) and is reachable via HTTPS (`--url` or `--instance-id`).
- Local Chrome/Chromium binary available (auto-discovered via `BRAINSOS_CHROMIUM_BIN`, PATH `google-chrome`/`chromium`/`chromium-browser`/`chrome`, or Playwright cache `~/.cache/ms-playwright/...`, or passed via `--chromium-bin`).
- Allowed flags on `scripts/verify/verify-ami-browser-e2e.sh`: `(--url <url> | --instance-id <id>)`, `--region`, `--username` (default `admin`; pass `verifyops` when chaining from Tier 2 defaults), `--password` / `--password-file` / `BRAINSOS_VERIFY_PASSWORD`, `--reboot` (requires `--instance-id`), `--chromium-bin`, `--screenshot-dir`, `--timeout` (default `45`), `--skip-restart-test`, `--json`, `--dry-run`, `-h`/`--help`. *(Note: `--skip-signin` and `--check-browser` belong to `scripts/verify/helpers/browser_e2e.py`, NOT `verify-ami-browser-e2e.sh`. Prefer `BRAINSOS_VERIFY_PASSWORD` or `--password-file` over passing raw `--password` in interactive shell history.)*
- When using `--reboot`: `--instance-id <i-...>` is required, plus AWS EC2 (`describe-instances`, `reboot-instances`, `wait instance-status-ok`) and SSM Online permissions.

### Exact Runnable Commands

#### A. Offline / Dry-Run & Browser Discovery
```bash
./scripts/verify/verify-ami-browser-e2e.sh --help
.venv/bin/python scripts/verify/helpers/browser_e2e.py --help
.venv/bin/python scripts/verify/helpers/browser_e2e.py --check-browser

./scripts/verify/verify-ami-browser-e2e.sh --dry-run --url https://verify.example.test --username verifyops --password testpass --json
./scripts/verify/verify-ami-browser-e2e.sh --dry-run --instance-id i-0123456789abcdef0 --reboot --json
```

#### B. Live Execution
```bash
# 1. Authenticated browser E2E + restart cookie check (no EC2 reboot; using --password-file)
./scripts/verify/verify-ami-browser-e2e.sh \
  --url https://<PUBLIC_DNS> \
  --username verifyops \
  --password-file /path/to/operator-pass.txt \
  --screenshot-dir /tmp/tier3-screenshots \
  --timeout 45 \
  --json

# 2. Full Tier 3: initial browser E2E + EC2 reboot + SSM recovery check + post-reboot browser E2E
BRAINSOS_VERIFY_PASSWORD='<OPERATOR_PASSWORD>' \
  ./scripts/verify/verify-ami-browser-e2e.sh \
  --instance-id <i-id> \
  --region us-east-1 \
  --username verifyops \
  --reboot \
  --screenshot-dir /tmp/tier3-screenshots \
  --timeout 45 \
  --json
```

### Expected Assertions
1. **Authentik Login**: Shadow DOM / HTML login completes (checking `remember_me`), lands on Portal (`#spine-btn-mail` present), zero `chrome-error://` / login bounce, and `/api/v3/core/users/me/` or `/api/v1/system/me` returns HTTP `2xx`.
2. **All 8 Canonical Portal Tabs (`build_portal_tab_specs`)**:
   - `mail` (`#spine-btn-mail` -> `subsystem-frame-mail`: `/SOGo`, `/mail/`)
   - `gateway` (`#spine-btn-gateway` -> `subsystem-frame-gateway`: `/ui/`, `/proxy/ui/`)
   - `telemetry` (`#spine-btn-telemetry` -> `subsystem-frame-telemetry`: `/project/brainsos`, `/proxy/ui/`)
   - `secrets` (`#spine-btn-secrets` -> `subsystem-frame-secrets`: `/ui/vault/`, `/secrets/`)
   - `egress` (`#spine-btn-egress` -> `subsystem-frame-egress`: `/efw/`)
   - `editor` (`#spine-btn-editor` -> `subsystem-frame-editor`: `/editor/`)
   - `git` (`#spine-btn-git` -> `subsystem-frame-git`: `/git/`)
   - `lens` (top-level `/ui/?page=lens`: path `/ui/` or `/proxy/ui/` with query substring `page=lens`)
3. **Frame & Network Hygiene (C2 Guard)**:
   - Every tab satisfies `reached_target == true` within `--timeout` (default `45`s), `retry_count < 8`, zero `UNSETTLED_AUTH_PATH_PREFIXES` (`/if/flow/`, `/flows/-/`, `/sso/key/generate`, `/auth/sign-in`, `/application/o/authorize/`), and zero `FRAME_ERROR_TEXT_MARKERS` (`refused to connect`, `ERR_CONNECTION_REFUSED`, `This site can't be reached`, `502 Bad Gateway`, `503 Service`).
   - **`0` connection errors** (`ERR_CONNECTION_REFUSED`, `ERR_CONNECTION_RESET`, `ERR_CONNECTION_ABORTED`, `ERR_TIMED_OUT`, `ERR_NAME_NOT_RESOLVED`, `ERR_FAILED`, `ERR_SSL_PROTOCOL_ERROR`) and **`0` unexpected `403` or `500–599` responses** (benign 404 allowlist limited to `/favicon.ico`, `/ui/sw.js`, `/ui/sw-first-time.js`, `/ui/sw`).
4. **OpenBao Obsidian Dark Theme (`evaluate_openbao_dark_theme`)**:
   - `/ui/assets/brainsos-openbao-dark.css` returns HTTP **`200`**; `<link rel="stylesheet">` is present in DOM inside `subsystem-frame-secrets`.
   - Computed `body`/`html` background is non-transparent with WCAG relative luminance **`<= 0.15`**.
   - Zero `invert` in `body`, `html`, or `iframe` CSS `filter`.
5. **Browser Restart Cookie Persistence (`run_browser_restart_check`, C5 Guard, unless `--skip-restart-test`)**:
   - Drops all `session=true`, `expires <= 0`, or expired cookies; retains persistent cookies (`expires > now`, requiring at least one persistent `authentik`, `session`, or `_oauth2_proxy` cookie).
   - Fresh Chromium context seeded with only persistent cookies navigates to `portal` (`/`), `litellm` (`/proxy/ui/`), and `openbao` (`/ui/vault/`) with `reached_target == true`, zero `/if/flow/default-authentication-flow` or `/flows/-/default/authentication` redirects, and **`<= 1`** `/application/o/authorize/` hop.
6. **EC2 Reboot + Re-Verification (`--reboot`)**:
   - `uptime -s` advances (`pre_uptime != post_uptime`), EC2 `instance-status-ok`, SSM `Online`, HTTPS `200`/`302`, `brainsos.service` active, all `brainsos-*` containers `running` and not `unhealthy`, OpenBao `initialized == true && sealed == false`, and full second browser E2E pass (`post_reboot_pass`) returns `"passed": true`.

### Concrete Pass/Fail Criteria
- **PASS**: Exit code **`0`** and JSON `"passed": true`, with `initial_pass.passed == true` (and `reboot.ssm_ok == true` + `post_reboot_pass.passed == true` when `--reboot` is passed).
- **FAIL**: Exit code `1` / `"passed": false` on any connection-refused frame, unexpected `403`/`5xx`, OpenBao dark-theme luminance `> 0.15` or CSS `invert`, missing persistent cookie or login prompt on browser restart, or OpenBao sealed / container unhealthy after reboot.

### Tier 3 Human vs. AI Handoff Roles
- **AI**: Runs `--check-browser` and `--dry-run --json`, runs `verify-ami-browser-e2e.sh` (with `--reboot` when authorized), verifies JSON metrics, and surfaces `tab-*.png` screenshots.
- **Human**: Authorizes EC2 `--reboot`, spot-checks screenshots (OpenBao Obsidian theme & Portal iframes) and any custom-domain/BYOD visual layout, then clears the running `INST_ID` for Tier 4 soak.

---

## 6. Tier 4 — 12–24h Soak & Telemetry Memory Ceiling Verification

### Purpose & Scope
Verify long-running appliance stability, ClickHouse low-memory bounds (C3), Langfuse web/worker heap stability, and zero OOM/restart regressions across a 12–24h soak window via AWS SSM (`--instance-id`), direct host Docker (`--local`), or offline probe evaluation (`--snapshot-file`).

### Preconditions
- `.env` exists locally (Rule 13).
- Target appliance has completed Tiers 2–3 and has been running continuously for the target `--duration-hours` (default `12`; recommended `12`–`24` for release qualification) without container recreation.
- Allowed flags on `scripts/verify/verify-ami-soak.sh`: `(--instance-id <id> | --local | --snapshot-file <file>)`, `--region`, `--duration-hours` (default `12`), `--interval-seconds` (default `300`), `--snapshot-only`, `--max-rss-pct` (default `50`), `--max-langfuse-pct` (default `85`), `--dry-run`, `--json`, `-h`/`--help`. *(Note: `--instance-id` and `--local` are mutually exclusive. Use `--snapshot-only` for a single-pass audit verifying uptime `>= duration_hours * 3600`, vs. omitting `--snapshot-only` for continuous periodic polling.)*
- **SSM mode (`--instance-id`)**: AWS CLI authenticated with `ssm:DescribeInstanceInformation`, `ssm:SendCommand`, `ssm:GetCommandInvocation`, and target SSM `PingStatus == Online`.
- **Local mode (`--local`)**: Executed directly on the appliance host with reachable Docker daemon (`docker info`).
- **Snapshot mode (`--snapshot-file`)**: Local probe JSON file present (no AWS or Docker required).

### Exact Runnable Commands

#### A. Offline / Dry-Run & Saved Snapshot Evaluation
```bash
./scripts/verify/verify-ami-soak.sh --help
./scripts/verify/verify-ami-soak.sh --dry-run --instance-id i-0123456789abcdef0 --duration-hours 12 --snapshot-only --json
./scripts/verify/verify-ami-soak.sh --dry-run --local --duration-hours 24 --interval-seconds 300 --json

# Offline evaluation of a saved soak probe JSON file
./scripts/verify/verify-ami-soak.sh --snapshot-file /path/to/probe.json --duration-hours 12 --snapshot-only --json
```

#### B. Live Execution
```bash
# 1. Continuous sampling over 12h (every 300s; fails fast on the first sample violating a threshold)
./scripts/verify/verify-ami-soak.sh \
  --instance-id <i-id> \
  --region us-east-1 \
  --duration-hours 12 \
  --interval-seconds 300 \
  --max-rss-pct 50 \
  --max-langfuse-pct 85 \
  --json

# 2. Single-pass post-soak snapshot audit at T+12h or T+24h (asserts uptime >= duration-hours * 3600)
./scripts/verify/verify-ami-soak.sh \
  --instance-id <i-id> \
  --region us-east-1 \
  --duration-hours 24 \
  --snapshot-only \
  --json

# 3. Direct appliance host snapshot audit (--local)
./scripts/verify/verify-ami-soak.sh --local --duration-hours 12 --snapshot-only --json
```

### Expected Assertions (11 JSON `checks`)
| Check Key | Metric / Target | Pass Threshold |
| --- | --- | --- |
| `required_containers_present` | 16 core & telemetry containers | All **`16/16`** present in `docker ps -a` |
| `container_stability` | All `brainsos-(ingress\|control\|app\|agent\|telemetry\|sandbox-gateway)*` | `status == "running"`, `running is True`, **`RestartCount == 0`** (strict `parse_restart_count` fail-closed on invalid/negative/bool/float), `oom_killed is not True`, `health in ("healthy", "none")` |
| `soak_uptime_window` | `min(host, clickhouse, langfuse_web, langfuse_worker)` uptime | In `--snapshot-only` / `--snapshot-file` mode, `>= duration_hours * 3600` (`>= 43200s` for `12h`, `>= 86400s` for `24h`) |
| `clickhouse_low_memory_config` | Inside `brainsos-telemetry-clickhouse` | `/etc/clickhouse-server/config.d/low-memory.xml`, `users.d/low-memory-users.xml`, and `config.d/memory-limits.xml` all present |
| `clickhouse_rss_ceiling` | ClickHouse `VmRSS` / container `mem_limit` (`1792m` default) | `rss_bytes > 0`, `limit_bytes > 0`, **`rss_pct < --max-rss-pct`** (default **`< 50.0%`**) |
| `langfuse_memory_ceiling` | `langfuse-web` (`1536m`) & `langfuse-worker` (`768m`) | Both `running && status == "running" && used_bytes > 0 && 0.0 < pct < --max-langfuse-pct` (default **`< 85.0%`**) |
| `host_ram_swap` | Host RAM & swap | `mem_total_bytes > 0`, **`mem_available >= 256 MiB`**, **`ram_used_pct < 92.0%`**, and (if swap present) **`swap_used_pct < 80.0%`** |
| `log_oom_errors` | `docker logs --since 25h` (ClickHouse, Langfuse web/worker) | **`0`** hits for `MEMORY_LIMIT_EXCEEDED`, `Memory limit (...) exceeded`, `JavaScript heap out of memory`, `ERR_WORKER_OUT_OF_MEMORY`, `Cannot allocate memory` |
| `clickhouse_query_log_oom` | `system.query_log` (`exception_code = 241` or `MEMORY_LIMIT_EXCEEDED`) | `query_log_ok is True`, **`oom_queries == 0`**, `total_query_log_rows >= 0` (fail-closed on malformed TSV) |
| `clickhouse_disabled_tables_absent` | `system.tables` regex across 18 disabled diagnostic logs | `disabled_tables_query_ok is True` and **`0`** disabled tables present |
| `langfuse_health` | `http://127.0.0.1:3000/api/public/health` inside `langfuse-web` | `ok == true` and JSON `status == "OK"` |

### Concrete Pass/Fail Criteria
- **PASS**: Exit code **`0`**, JSON `"passed": true`, `"failed_checks": []`.
- **FAIL**: Exit code `1` (or non-zero), `"passed": false`, non-empty `"failed_checks"`. Continuous mode aborts immediately on the first failing sample (`sample #N`).

### Tier 4 Human vs. AI Handoff Roles
- **AI**: Runs `--dry-run --json`, starts/monitors `verify-ami-soak.sh` (or scheduled `--snapshot-only` checks at T+0h/1h/6h/12h/24h), populates the checklist below, optionally runs `verify-ami-vulnerabilities.sh`, and terminates ephemeral test EC2 resources only after human sign-off.
- **Human**: Approves the 12–24h soak spend window, optionally generates real Portal/LLM/Langfuse workload, reviews T+12h/T+24h JSON reports, and authorizes `./scripts/control/build-ami.sh --promote <ami-id>`.

---

## 7. Tier 4 12–24h Soak Operational Checklist

Use this milestone checklist during every release candidate soak to coordinate human oversight and AI telemetry audits cleanly.

| Milestone | Target Window | Owner | Command / Action | Expected Gate & Recorded Metrics | Status |
| --- | --- | --- | --- | --- | --- |
| **T+0h Baseline** | Immediately post-Tier 3 | **AI** | Record `INST_ID`, `AMI_ID`, `PUBLIC_DNS`. Run `./scripts/verify/verify-ami-soak.sh --instance-id <i-id> --region us-east-1 --duration-hours 0.01 --snapshot-only --json` (or start continuous sampling `--duration-hours 12 --interval-seconds 300 --json`). | `"passed": true`; record baseline `clickhouse_rss_ceiling.rss_pct`, `langfuse_memory_ceiling.{web_pct,worker_pct}`, `host_ram_swap.mem_available_mb`. | `[ ]` |
| **T+1h Settling** | +1 hour | **AI** + **Human** | **Human**: optional light Portal/Langfuse/agent smoke traffic. **AI**: run `--duration-hours 1 --snapshot-only --json` (or inspect continuous loop logs). | `RestartCount == 0`; `clickhouse_rss_ceiling.rss_pct < 50.0%`; `log_oom_errors` all `0`; `clickhouse_disabled_tables_absent == 0`. | `[ ]` |
| **T+6h Mid-Soak** | +6 hours | **AI** | Run `./scripts/verify/verify-ami-soak.sh --instance-id <i-id> --region us-east-1 --duration-hours 6 --snapshot-only --json` (if not using continuous mode). | No upward RSS runaway vs. T+1h baseline; `oom_queries == 0`; `langfuse_health.status == "OK"`. | `[ ]` |
| **T+12h Minimum Soak Gate** | +12 hours | **AI** -> **Human** | **AI**: run `./scripts/verify/verify-ami-soak.sh --instance-id <i-id> --region us-east-1 --duration-hours 12 --snapshot-only --json` and save JSON artifact. **Human**: review T+12h report. | Exit `0`; `"passed": true`; `soak_uptime_window >= 43200s`; ClickHouse RSS `< 50.0%`; Langfuse `< 85.0%`; `0` OOMs; `RestartCount == 0`. | `[ ]` |
| **T+24h Full Soak Gate** *(recommended for public release)* | +24 hours | **AI** -> **Human** | **AI**: run `./scripts/verify/verify-ami-soak.sh --instance-id <i-id> --region us-east-1 --duration-hours 24 --snapshot-only --json`. **Human**: review T+24h report. | Exit `0`; `"passed": true`; `soak_uptime_window >= 86400s`; `log_oom_errors` (`--since 25h`) all `0`; `0` `MEMORY_LIMIT_EXCEEDED` in `system.query_log`. | `[ ]` |
| **Post-Soak Vulnerability, Teardown & Promotion** | After T+12h/T+24h sign-off | **Human** + **AI** | **AI**: optionally run `./scripts/verify/verify-ami-vulnerabilities.sh --ami <ami-id> --region us-east-1 --json`; terminate soak EC2 instance + delete temporary `brainsos-rehearsal-320` SG once **Human** approves. **Human**: authorize/run `./scripts/control/build-ami.sh --promote <ami-id>`. | `0` fixable Critical/High CVEs; `0` orphaned EC2 instances; AMI promoted `Public=True` (or release candidate signed off). | `[ ]` |
