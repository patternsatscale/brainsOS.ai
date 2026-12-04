/// <reference path="../../.sst/platform/config.d.ts" />

export function createMailIngressBucket(stage: string) {
  const cleanStage = stage.toLowerCase().replace(/[^a-zA-Z0-9]/g, "-");
  const caller = aws.getCallerIdentityOutput({});

  const ingressBucket = new aws.s3.BucketV2(`BrainsOSMailIngressBucket-${cleanStage}`, {
    bucket: `brainsos-mail-ingress-${cleanStage}`,
    forceDestroy: true,
  });

  // Defense-in-depth: block all 4 public S3 access vectors on raw/approved/quarantined mail.
  new aws.s3.BucketPublicAccessBlock(`BrainsOSMailIngressPAB-${cleanStage}`, {
    bucket: ingressBucket.id,
    blockPublicAcls: true,
    blockPublicPolicy: true,
    ignorePublicAcls: true,
    restrictPublicBuckets: true,
  });

  // Auto-expire email artifacts by prefix: raw/ (7d) -> approved/ (14d) -> quarantine/ (30d forensic audit).
  new aws.s3.BucketLifecycleConfigurationV2(`BrainsOSMailIngressLifecycle-${cleanStage}`, {
    bucket: ingressBucket.id,
    rules: [
      {
        id: "raw-7d-expiration",
        status: "Enabled",
        filter: { prefix: "raw/" },
        expiration: { days: 7 },
      },
      {
        id: "approved-14d-expiration",
        status: "Enabled",
        filter: { prefix: "approved/" },
        expiration: { days: 14 },
      },
      {
        id: "quarantine-30d-expiration",
        status: "Enabled",
        filter: { prefix: "quarantine/" },
        expiration: { days: 30 },
      },
    ],
  });

  // Restrict SES writes strictly to our AWS Account ID (`AWS:SourceAccount`) to prevent the
  // AWS Confused Deputy attack where another account's SES rule targets our bucket name.
  const bucketPolicy = new aws.s3.BucketPolicy(`BrainsOSMailIngressBucketPolicy-${cleanStage}`, {
    bucket: ingressBucket.id,
    policy: $interpolate`{
      "Version": "2012-10-17",
      "Statement": [
        {
          "Sid": "AllowSESPuts",
          "Effect": "Allow",
          "Principal": {
            "Service": "ses.amazonaws.com"
          },
          "Action": "s3:PutObject",
          "Resource": "${ingressBucket.arn}/raw/*",
          "Condition": {
            "StringEquals": {
              "AWS:SourceAccount": "${caller.accountId}"
            }
          }
        }
      ]
    }`,
  });

  return {
    bucket: ingressBucket,
    bucketId: ingressBucket.id,
    bucketArn: ingressBucket.arn,
    bucketPolicy,
  };
}

// CloudFront distributions require an origin resource even when a `viewer-request`
// CloudFront Function short-circuits every request with a `302` redirect before S3 is reached.
export function createDummyOriginBucket(subdomain: string, zoneName: string) {
  const cleanZone = zoneName.replace(/[^a-zA-Z0-9]/g, "-");
  const dummyBucket = new aws.s3.Bucket("BrainsOSDummyOriginBucket", {
    bucket: `brainsos-origin-${subdomain}-${cleanZone}`,
    forceDestroy: true,
  });

  new aws.s3.BucketPublicAccessBlock("BrainsOSDummyOriginPAB", {
    bucket: dummyBucket.id,
    blockPublicAcls: true,
    blockPublicPolicy: true,
    ignorePublicAcls: true,
    restrictPublicBuckets: true,
  });

  return {
    bucket: dummyBucket,
    bucketRegionalDomainName: dummyBucket.bucketRegionalDomainName,
  };
}
