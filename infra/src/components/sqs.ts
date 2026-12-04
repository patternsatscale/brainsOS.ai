/// <reference path="../../.sst/platform/config.d.ts" />

export function createMailIngressQueues(stage: string) {
  const cleanStage = stage.toLowerCase().replace(/[^a-zA-Z0-9]/g, "-");

  // Dead Letter Queue (DLQ): catches "poison-pill" messages that fail processing 5 times
  // so they stop blocking healthy emails and can be inspected later for up to 14 days.
  const dlq = new aws.sqs.Queue(`BrainsOSMailIngressDlq-${cleanStage}`, {
    name: `brainsos-mail-ingress-dlq-${cleanStage}`,
    messageRetentionSeconds: 1209600, // 14 days
    sqsManagedSseEnabled: true,
  });

  const ingressQueue = new aws.sqs.Queue(`BrainsOSMailIngressQueue-${cleanStage}`, {
    name: `brainsos-mail-ingress-queue-${cleanStage}`,
    messageRetentionSeconds: 1209600, // 14 days
    // Lock an in-flight message for 60s while the consumer reads S3 and delivers to Postfix.
    visibilityTimeoutSeconds: 60,
    // 20s long polling waits for messages instead of returning empty responses immediately, cutting API cost.
    receiveWaitTimeSeconds: 20,
    // Encrypt queue payloads at rest using SQS-managed keys.
    sqsManagedSseEnabled: true,
    redrivePolicy: $interpolate`{"deadLetterTargetArn":"${dlq.arn}","maxReceiveCount":5}`,
  });

  return {
    queue: ingressQueue,
    queueUrl: ingressQueue.id,
    queueArn: ingressQueue.arn,
    dlq,
    dlqUrl: dlq.id,
    dlqArn: dlq.arn,
  };
}
