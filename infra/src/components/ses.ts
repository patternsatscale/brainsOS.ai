/// <reference path="../../.sst/platform/config.d.ts" />

export function setupSesIdentities(
  domains: string[],
  zoneId: any,
  zoneName: string,
  region: string = "us-east-1"
) {
  const sesResources: Record<string, any> = {};

  for (const domain of domains) {
    const cleanId = domain.replace(/[^a-zA-Z0-9]/g, "-");

    // 1. SES Domain Identity
    const domainIdentity = new aws.ses.DomainIdentity(`SesIdentity-${cleanId}`, {
      domain,
    });

    // 2. SES Domain DKIM (Easy DKIM)
    const domainDkim = new aws.ses.DomainDkim(`SesDkim-${cleanId}`, {
      domain: domainIdentity.domain,
    });

    // 3. Route 53 DNS Records (DKIM + Inbound SES MX)
    if (domain === zoneName || domain.endsWith(`.${zoneName}`)) {
      // MX record directs incoming SMTP mail for this domain to AWS SES's regional endpoint.
      new aws.route53.Record(`SesMxRecord-${cleanId}`, {
        zoneId,
        name: domain,
        type: "MX",
        ttl: 300,
        records: [`10 inbound-smtp.${region}.amazonaws.com`],
      });

      // Easy DKIM publishes 3 CNAME public keys so recipients can verify cryptographic signatures on outbound mail.
      for (let i = 0; i < 3; i++) {
        new aws.route53.Record(`SesDkimRecord-${cleanId}-${i}`, {
          zoneId,
          name: $interpolate`${domainDkim.dkimTokens[i]}._domainkey.${domain}`,
          type: "CNAME",
          ttl: 600,
          records: [$interpolate`${domainDkim.dkimTokens[i]}.dkim.amazonses.com`],
        });
      }

      // SPF TXT record authorizes Amazon SES servers to send mail on behalf of this domain.
      new aws.route53.Record(`SesSpfRecord-${cleanId}`, {
        zoneId,
        name: domain,
        type: "TXT",
        ttl: 300,
        records: ["v=spf1 include:amazonses.com ~all"],
      });

      // DMARC policy TXT record instructs receiving mail servers how to report/handle SPF/DKIM failures.
      new aws.route53.Record(`SesDmarcRecord-${cleanId}`, {
        zoneId,
        name: `_dmarc.${domain}`,
        type: "TXT",
        ttl: 300,
        records: ["v=DMARC1; p=none;"],
      });
    }

    sesResources[cleanId] = {
      domain,
      verificationToken: domainIdentity.verificationToken,
    };
  }

  return sesResources;
}

export function createMailReceiptRule(
  stage: string,
  ingressDomains: string[],
  bucketId: any,
  lambdaArn?: any,
  dependsOn?: any[]
) {
  const cleanStage = stage.toLowerCase().replace(/[^a-zA-Z0-9]/g, "-");

  const ruleSet = new aws.ses.ReceiptRuleSet(`BrainsOSMailIngressRuleSet-${cleanStage}`, {
    ruleSetName: `brainsos-mail-ingress-rules-${cleanStage}`,
  });

  // `scanEnabled: true` makes SES evaluate spam/virus/SPF/DKIM/DMARC verdicts before
  // running `position: 1` (write raw MIME to S3) and `position: 2` (async Lambda trigger).
  const receiptRule = new aws.ses.ReceiptRule(
    `BrainsOSMailIngressRule-${cleanStage}`,
    {
      name: `brainsos-mail-ingress-rule-${cleanStage}`,
      ruleSetName: ruleSet.ruleSetName,
      recipients: ingressDomains,
      enabled: true,
      scanEnabled: true,
      s3Actions: [
        {
          bucketName: bucketId,
          objectKeyPrefix: "raw/",
          position: 1,
        },
      ],
      ...(lambdaArn
        ? {
            lambdaActions: [
              {
                functionArn: lambdaArn,
                invocationType: "Event",
                position: 2,
              },
            ],
          }
        : {}),
    },
    { dependsOn: dependsOn || [] }
  );

  // AWS SES permits only ONE ActiveReceiptRuleSet per AWS account and region.
  const activeRuleSet = new aws.ses.ActiveReceiptRuleSet(`BrainsOSMailActiveRuleSet-${cleanStage}`, {
    ruleSetName: ruleSet.ruleSetName,
  }, { dependsOn: [receiptRule] });

  return {
    ruleSet,
    ruleSetName: ruleSet.ruleSetName,
    receiptRule,
    ruleName: receiptRule.name,
    activeRuleSet,
  };
}
