/// <reference path="../../.sst/platform/config.d.ts" />

/**
 * Least-privilege AWS IAM users, access keys, and policies for brainsOS cloud ingress:
 *   1. Mail Worker (`brainsos-mail-worker-*`): polls SQS, reads/deletes `approved/` S3 emails, sends via SES.
 *   2. SES Sender (`brainsos-ses-sender-policy`): outbound SES send-only policy attached to the appliance role.
 *   3. Caddy ACME (`brainsos-caddy-acme-*`): DNS-01 solver restricted strictly to `_acme-challenge.*.TXT` records.
 */

export function createMailWorkerCredentials(
  stage: string,
  bucketArn: any,
  queueArn: any
) {
  const cleanStage = stage.toLowerCase().replace(/[^a-zA-Z0-9]/g, "-");

  const workerPolicy = new aws.iam.Policy(`BrainsOSMailWorkerPolicy-${cleanStage}`, {
    name: `brainsos-mail-worker-policy-${cleanStage}`,
    description: "Least-privilege policy for local brainsOS-mail consumer",
    policy: $interpolate`{
      "Version": "2012-10-17",
      "Statement": [
        {
          "Sid": "SQSConsumer",
          "Effect": "Allow",
          "Action": [
            "sqs:ReceiveMessage",
            "sqs:DeleteMessage",
            "sqs:GetQueueAttributes",
            "sqs:ChangeMessageVisibility"
          ],
          "Resource": "${queueArn}"
        },
        {
          "Sid": "S3ApprovedFetch",
          "Effect": "Allow",
          "Action": [
            "s3:GetObject",
            "s3:DeleteObject"
          ],
          "Resource": "${bucketArn}/approved/*"
        },
        {
          "Sid": "SESSend",
          "Effect": "Allow",
          "Action": [
            "ses:SendEmail",
            "ses:SendRawEmail"
          ],
          "Resource": "*"
        }
      ]
    }`,
  });

  const workerUser = new aws.iam.User(`BrainsOSMailWorkerUser-${cleanStage}`, {
    name: `brainsos-mail-worker-${cleanStage}`,
  });

  new aws.iam.UserPolicyAttachment(`BrainsOSMailWorkerAttachment-${cleanStage}`, {
    user: workerUser.name,
    policyArn: workerPolicy.arn,
  });

  // Mark secret attributes encrypted in Pulumi state and wrap with $util.secret() so
  // `sst deploy` / `sst output` never prints plaintext IAM keys to stdout or CI logs.
  const workerKey = new aws.iam.AccessKey(
    `BrainsOSMailWorkerKey-${cleanStage}`,
    { user: workerUser.name },
    { additionalSecretOutputs: ["secret", "sesSmtpPasswordV4"] }
  );

  return {
    policyArn: workerPolicy.arn,
    accessKeyId: workerKey.id,
    secretAccessKey: $util.secret(workerKey.secret),
  };
}

// Least-privilege outbound-only SES policy for verified appliance mail domains.
export function createSesSenderPolicy() {
  return new aws.iam.Policy("BrainsOSSesSenderPolicy", {
    name: "brainsos-ses-sender-policy",
    description: "Least-privilege policy allowing agent communications layer to send via verified SES identities",
    policy: JSON.stringify({
      Version: "2012-10-17",
      Statement: [
        {
          Effect: "Allow",
          Action: ["ses:SendEmail", "ses:SendRawEmail"],
          Resource: "*",
        },
      ],
    }),
  });
}

export function createCaddyAcmeCredentials(subdomain: string, zoneId: any) {
  const caddyAcmePolicy = new aws.iam.Policy("BrainsOSCaddyAcmePolicy", {
    name: `brainsos-caddy-acme-${subdomain}`,
    description: "Least-privilege policy for Caddy ACME DNS-01 challenge in Route 53",
    policy: $interpolate`{
      "Version": "2012-10-17",
      "Statement": [
        {
          "Effect": "Allow",
          "Action": "route53:GetChange",
          "Resource": "arn:aws:route53:::change/*"
        },
        {
          "Effect": "Allow",
          "Action": "route53:ChangeResourceRecordSets",
          "Resource": "arn:aws:route53:::hostedzone/${zoneId}",
          "Condition": {
            "ForAllValues:StringLike": {
              "route53:ChangeResourceRecordSetsNormalizedRecordNames": [
                "_acme-challenge.${subdomain}*"
              ],
              "route53:ChangeResourceRecordSetsRecordTypes": [
                "TXT"
              ]
            }
          }
        },
        {
          "Effect": "Allow",
          "Action": [
            "route53:ListHostedZonesByName",
            "route53:ListHostedZones"
          ],
          "Resource": "*"
        }
      ]
    }`,
  });
  // Note on the Condition block above: `ForAllValues:StringLike` locks Caddy strictly to
  // `_acme-challenge.*.TXT` records, preventing DNS hijacking of `A`, `MX`, or `NS` records.

  const caddyAcmeUser = new aws.iam.User("BrainsOSCaddyAcmeUser", {
    name: `brainsos-caddy-acme-${subdomain}`,
  });

  new aws.iam.UserPolicyAttachment("BrainsOSCaddyAcmeUserAttachment", {
    user: caddyAcmeUser.name,
    policyArn: caddyAcmePolicy.arn,
  });

  const caddyAcmeAccessKey = new aws.iam.AccessKey(
    "BrainsOSCaddyAcmeKey",
    { user: caddyAcmeUser.name },
    { additionalSecretOutputs: ["secret", "sesSmtpPasswordV4"] }
  );

  return {
    policyArn: caddyAcmePolicy.arn,
    accessKeyId: caddyAcmeAccessKey.id,
    secretAccessKey: $util.secret(caddyAcmeAccessKey.secret),
  };
}
