# modules/network

VPC, two public subnets, two private subnets, an internet gateway, one NAT
gateway, per-tier route tables and associations, and two scoped security groups.

**Status: implemented, validated offline and applied against the AWS Emulator
only.** Nothing here has been applied to AWS; there is no AWS account. See the
local-layer evidence in
`aegis-project/coordination/reports/AEGIS-020b/emulator-matrix-and-tofu-apply.md`.

## What it creates

| Resource | Count | Purpose |
| --- | --- | --- |
| `aws_vpc` | 1 | `10.20.0.0/16`, DNS hostnames on |
| `aws_internet_gateway` | 1 | internet route for the public tier |
| `aws_eip` | 1 | public address for the NAT gateway |
| `aws_nat_gateway` | 1 | egress for the private tier, in the first public subnet |
| `aws_subnet` public | 2 | one per AZ, `map_public_ip_on_launch = false` |
| `aws_subnet` private | 2 | one per AZ, no public address |
| `aws_route_table` public | 1 | holds the `0.0.0.0/0` route |
| `aws_route_table` private | 2 | one per AZ; each holds `0.0.0.0/0` via the NAT |
| `aws_route_table_association` | 4 | every subnet associated explicitly |
| `aws_security_group` | 2 | `nodes`, `database` |
| `aws_vpc_security_group_ingress_rule` | 1 | 5432 to `database` from `nodes` |
| `aws_vpc_security_group_egress_rule` | 1 | explicit all egress from `nodes` |

## One NAT gateway, not one per AZ

Nodes run in the private subnets, and the private subnets have no other route
to the internet. Without the NAT gateway the nodes cannot reach ECR, STS or the
cluster's OIDC issuer, and every pod fails with `ImagePullBackOff`. It is not
optional infrastructure, and it was missing until this change.

There is **one** gateway, in the first public subnet, and every private route
table points at it. It is the largest recurring network cost here — about
$0.048/h plus $0.005/h for its public IPv4 — and the approved ceiling is USD
15.00 over a two-day window. A gateway per AZ would multiply that line by the AZ
count.

The trade-off, stated plainly:

- **Single AZ failure domain.** If the gateway's AZ degrades, private subnets in
  every AZ lose egress, not only the ones in that AZ.
- **Cross-AZ data charges.** A node in the other AZ egresses through this
  gateway across an AZ boundary, so its traffic is billed at the inter-AZ rate
  on top of NAT data processing.

Restoring per-AZ gateways is additive: one `aws_eip` and one `aws_nat_gateway`
per AZ, and `aws_route.private_nat` points at
`aws_nat_gateway.this[count.index].id`. The per-AZ private route tables already
exist for this.

## Deliberately absent

- **No VPC endpoints.** `ecr.api`, `ecr.dkr`, `s3` and `logs` are part of the
  target design (`docs/architecture/CLOUD_EKS.md`) but each is a separate
  resource with its own cost. They belong with the cluster root, not here.
- **No `0.0.0.0/0` on any data port.** The `0.0.0.0/0` occurrences are the
  public default route, the private default route to the NAT gateway, and node
  egress — all of them egress, and all listed below. PostgreSQL accepts 5432
  from the node security group by reference, never from a CIDR.
- **No public S3 bucket.** This module creates no bucket at all.

## Every 0.0.0.0/0, accounted for

A reviewer should be able to check this list rather than grep and hope.

| Where | Why it is correct |
| --- | --- |
| `aws_route.public_internet` destination | the default route on a public tier; a public tier without it is not public |
| `aws_route.private_nat` destination (one per AZ) | the private tier's egress to ECR, STS and telemetry through the NAT gateway; egress only, and no ingress or database rule refers to it |
| `aws_vpc_security_group_egress_rule.nodes_all` | node egress for image pulls and the control plane; egress, not ingress |
| *nothing else* | |

## Tags

Every resource carries `project`, `owner`, `env` and `expiry`. They are merged
in one `locals.tags` so a new resource cannot quietly ship untagged, and the
`tags` variable cannot override them because the mandatory four are on the left
of the `merge`.

`owner` and `expiry` have no defaults. An untagged resource cannot be found by a
residual scan, so making them optional would make the scan useless.

## Teardown

`tofu destroy` is sufficient and needs no manual pre-step: this module creates
no load balancer and no volume. OpenTofu removes rules, then groups, then
associations, then routes, then route tables, then the NAT gateway, then its
elastic IP, then the internet gateway, then subnets, then the VPC, by following
the references.

A NAT gateway destroyed through the configuration releases its EIP. One left
behind by a destroy that did not complete keeps billing for both the gateway and
the address — the residual scan in `TEARDOWN_PLAN.md` looks for exactly this.

## Verification

```bash
tofu fmt -check -recursive
tofu init -backend=false
tofu validate
```

All three pass. The provider is pinned to `~> 6.74` in `versions.tf` and the
resolved version is recorded in `aegis-project/docs/research/SOURCES.md`.

Applying this against the emulator is `local/`'s job, not this module's.
