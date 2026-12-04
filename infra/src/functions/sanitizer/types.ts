/**
 * Shared TypeScript contracts for the email sanitizer pipeline:
 *   - `ApprovedEmailPayload`: sanitized email written to S3 `approved/<messageId>.json`.
 *   - `QuarantinedEmailPayload`: rejected email + reason written to S3 `quarantine/<messageId>.json`.
 *   - `ClaimCheckMessage`: compact S3 pointer sent to SQS (`< 256 KB`).
 */

export interface ApprovedEmailPayload {
  version: "1.0";
  messageId: string;
  from: string;
  to: string;
  subject: string;
  timestamp: string;
  body: string;
  headers: Record<string, string>;
  securityVerdict: "VERIFIED_OPERATOR";
  dkimVerdict: "pass";
  spfVerdict: "pass";
}

export interface QuarantinedEmailPayload {
  version: "1.0";
  messageId: string;
  timestamp: string;
  from?: string;
  to?: string;
  subject?: string;
  rejectionReason:
    | "REJECTED_CRYPTO_AUTH"
    | "REJECTED_UNAUTHORIZED_SENDER"
    | "REJECTED_PROMPT_INJECTION"
    | "REJECTED_PARSE_ERROR";
  details: string;
  rawSample?: string;
}

export interface ClaimCheckMessage {
  version: "1.0";
  messageId: string;
  s3Bucket: string;
  s3Key: string;
  from: string;
  to: string;
  subject: string;
  timestamp: string;
}

// Discriminated union on `status` forces callers to handle both APPROVED and QUARANTINED branches at compile time.
export type PipelineVerdict =
  | {
      status: "APPROVED";
      payload: ApprovedEmailPayload;
      claimCheck: (bucket: string) => ClaimCheckMessage;
    }
  | {
      status: "QUARANTINED";
      payload: QuarantinedEmailPayload;
    };
