/// <reference path="../../.sst/platform/config.d.ts" />

/**
 * Split-Horizon DNS resolver: when `createZone` is true, provisions a new public Route 53
 * hosted zone; otherwise looks up an existing zone. Local `.local` appliance DNS stays separate.
 */
export function setupRoute53Zone(zoneName: string, createZone: boolean = false) {
  let zoneId: any;
  let zoneArn: any;

  if (createZone) {
    const zone = new aws.route53.Zone("BrainsOSHostedZone", {
      name: zoneName,
      comment: "brainsOS Split-Horizon Public DNS Zone",
    });
    zoneId = zone.zoneId;
    zoneArn = zone.arn;
  } else {
    const zone = aws.route53.getZoneOutput({
      name: zoneName,
    });
    zoneId = zone.zoneId;
    zoneArn = zone.arn;
  }

  return {
    zoneId,
    zoneArn,
  };
}
