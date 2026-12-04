/// <reference path="./.sst/platform/config.d.ts" />
import { setupPublicRedirectFlow } from "./src/flows/public-redirect.js";
import { setupEmailIngressFlow } from "./src/flows/email-ingress.js";

// Best-effort .env load: local operators run from .env, while GitHub Actions CI
// injects environment variables directly (no .env file exists on CI runners).
try {
  process.loadEnvFile?.(process.cwd().endsWith("/infra") ? "../.env" : ".env");
} catch { }

const parseList = (val?: string) =>
  val?.split(",").map((s) => s.trim()).filter(Boolean) ?? [];

// SST Ion app entry point: configures `removal: "retain"` in production so
// deleting a stack never wipes live S3 buckets or Route 53 zones.
export default $config({
  app(input) {
    return {
      name: "brainsos-infra",
      removal: input?.stage === "production" ? "retain" : "remove",
      home: "aws",
      providers: {
        aws: {
          region: (process.env.BRAINSOS_INFRA_AWS_REGION || process.env.AWS_REGION || "us-east-1") as any,
          version: "6.50.0",
        },
      },
    };
  },
  async run() {
    const stage = $app.stage;
    const zoneName = process.env.BRAINSOS_ZONE_NAME || "brainsos.ai";
    const subdomain = process.env.BRAINSOS_SUBDOMAIN || "brainsos";
    const redirectUrl = process.env.BRAINSOS_REDIRECT_URL || "https://github.com/patternsatscale/brainsOS.ai/tree/brainsos";
    const createZone = process.env.BRAINSOS_CREATE_ZONE === "true";
    const sesDomains = parseList(process.env.SES_DOMAINS);
    const ingressDomains = parseList(
      process.env.BRAINSOS_EMAIL_DOMAIN || process.env.BRAINSOS_EXTERNAL_EMAIL_DOMAIN
    );
    if (ingressDomains.length === 0) {
      ingressDomains.push(`${stage}.public.${zoneName}`);
    }

    // Flow 1: Public Split-Horizon DNS & Redirect Flow
    const redirectFlow = setupPublicRedirectFlow({
      zoneName,
      subdomain,
      redirectUrl,
      createZone,
    });

    // Flow 2: Multi-Stage Email Ingress Flow
    const emailIngressFlow = setupEmailIngressFlow({
      stage,
      ingressDomains,
      sesDomains,
      zoneId: redirectFlow.zoneId,
      zoneName,
    });

    // Strip raw IAM secret keys before returning stack outputs so `sst deploy` /
    // `sst output` never prints plaintext credentials into terminal or CI logs;
    // the real encrypted secrets remain safely stored in Pulumi state.
    const { caddyAcmeSecretAccessKey: _caddySecret, ...publicRedirectOutputs } = redirectFlow.outputs;
    const { mailWorkerSecretAccessKey: _mailWorkerSecret, ...publicEmailIngressOutputs } = emailIngressFlow.outputs;

    return {
      stage,
      sesDomains,
      ...publicRedirectOutputs,
      caddyAcmeSecretAccessKey: $util.secret("[REDACTED — retrieve from Pulumi state or rotate IAM AccessKey]"),
      ...publicEmailIngressOutputs,
      mailWorkerSecretAccessKey: $util.secret("[REDACTED — retrieve from Pulumi state or rotate IAM AccessKey]"),
    };
  },
});
