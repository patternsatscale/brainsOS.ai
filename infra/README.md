# brainsOS: Platform Cloud Infrastructure (`infra/`)

This directory contains the decoupled **SST v3 (Ion)** cloud infrastructure for **brainsOS**. It provisions and manages platform-wide AWS cloud resources, including Route 53 DNS, public split-horizon HTTP redirects, least-privilege ACME DNS-01 challenge IAM credentials for local appliance Caddy ingress, and SES (Simple Email Service) domain identity building blocks.

---

## Architectural Principles & Boundaries

1. **Decoupled from Application Stacks**:
   - `infra/` is strictly for brainsOS platform-level cloud resources.
   - Application workspaces (e.g. `config/default_agents/bawtford/apps/cindypawford/pipeline/`, seeded to `data/agents/bawtford/apps/cindypawford/pipeline/`) remain separate and independent.

2. **Local Operator CLI & Keyless OIDC GitHub Actions**:
   - Platform cloud infrastructure can be deployed via the local operator CLI (`./scripts/setup/deploy-infra.sh` or `npx sst deploy`) or via the keyless AWS OIDC workflow in [`.github/workflows/deploy-infra.yml`](../.github/workflows/deploy-infra.yml).
   - OIDC mints short-lived AWS STS tokens per workflow run via `AWS_ROLE_TO_ASSUME`, avoiding long-lived static IAM keys in GitHub repository secrets.

3. **Zero Domain Leakage**:
   - In accordance with open-source requirements, production domain names are **never hardcoded in committed code**.
   - Domain names, hosted zones, and email identities are dynamically read from uncommitted local `.env` variables (`BRAINSOS_ZONE_NAME`, `BRAINSOS_SUBDOMAIN`, `SES_DOMAINS`) with defaults in `sst.config.ts` (`brainsos.ai` / `brainsos`).

4. **Namespaced IAM Credential Isolation**:
   - Platform deployments consume `BRAINSOS_INFRA_AWS_ACCESS_KEY_ID`, `BRAINSOS_INFRA_AWS_SECRET_ACCESS_KEY`, and `BRAINSOS_INFRA_AWS_REGION`.
   - This isolates brainsOS platform infrastructure operations and audits from tenant application keys (e.g. CindyPawford.com).
   - Email ingress resources (`src/flows/email-ingress.ts`) implement a Claim-Check S3 + SQS + Sanitizer Lambda pipeline.

---

## Configuration (`.env`)

Copy the template to your local environment file:

```bash
cp infra/.env.example infra/.env
```

| Parameter | Description | Default Fallback |
| :--- | :--- | :--- |
| `BRAINSOS_INFRA_AWS_ACCESS_KEY_ID` | AWS Access Key ID for platform infrastructure deployment | None |
| `BRAINSOS_INFRA_AWS_SECRET_ACCESS_KEY` | AWS Secret Access Key for platform deployment | None |
| `BRAINSOS_INFRA_AWS_REGION` | AWS Region for Route 53 & CloudFront certificates | `us-east-1` |
| `BRAINSOS_ZONE_NAME` | Apex domain / Route 53 hosted zone | `brainsos.ai` (set in `sst.config.ts`; `.env.example` uses `example.com`) |
| `BRAINSOS_SUBDOMAIN` | Subdomain prefix for appliance routing | `brainsos` |
| `BRAINSOS_CREATE_ZONE` | Set `true` to provision a new Route 53 zone, `false` to lookup existing | `false` |
| `BRAINSOS_REDIRECT_URL` | Destination for public web visitors hitting `brainsos.<domain>` | `https://github.com/patternsatscale/brainsOS.ai/tree/brainsos` |
| `SES_DOMAINS` | Comma-separated list of domains to configure in SES | Value of `BRAINSOS_ZONE_NAME` |

---

## Operational Commands

### 1. Validate TypeScript & Run Unit/Security Tests
```bash
npm run typecheck
npm test   # Runs 39 Vitest security & email sanitizer tests
```

### 2. Preview Cloud Changes (Dry Run / Diff)
```bash
./scripts/setup/deploy-infra.sh --dry-run
# or
npx sst diff --stage production
```

### 3. Deploy Platform Infrastructure
```bash
./scripts/setup/deploy-infra.sh --stage production
# or
npx sst deploy --stage production
```

### 4. Wire Caddy ACME Credentials into Appliance
Upon deployment, SST outputs `caddyAcmeAccessKeyId` in plaintext while `caddyAcmeSecretAccessKey` is redacted from CLI logs (`[REDACTED — retrieve from Pulumi state or rotate IAM AccessKey]` per `#408`). Retrieve the secret from Pulumi state (or rotate the IAM AccessKey) and place these into the repository root `.env` as:
```bash
BRAINSOS_INFRA_AWS_ACCESS_KEY_ID=<caddyAcmeAccessKeyId>
BRAINSOS_INFRA_AWS_SECRET_ACCESS_KEY=<caddyAcmeSecretAccessKey>
BRAINSOS_INFRA_AWS_REGION=us-east-1
BRAINSOS_DOMAIN=brainsos.<yourdomain>
ACME_DNS_PROVIDER=route53
```
Then recompile `config/caddy/tls_policy.caddy` and reload Caddy:
```bash
./scripts/control/reload-env.sh
```
