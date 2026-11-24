# modules/network

VPC, two public subnets, two private subnets, an internet gateway, per-tier
route tables and associations, and two scoped security groups.

**Status: implemented, validated offline and applied against the AWS Emulator
only.** Nothing here has been applied to AWS; there is no AWS account. See the
local-layer evidence in
`aegis-project/coordination/reports/AEGIS-020b/emulator-matrix-and-tofu-apply.md`.

## What it creates

| Resource | Count | Purpose |
| --- | --- | --- |
| `aws_vpc` | 1 | `10.20.0.0/16`, DNS hostnames on |
| `aws_internet_gateway` | 1 | internet route for the public tier |
| `aws_subnet` public | 2 | one per AZ, `map_public_ip_on_launch = true` |
| `aws_subnet` private | 2 | one per AZ, no public address |
| `aws_route_table` public | 1 | holds the `0.0.0.0/0` route |
| `aws_route_table` private | 2 | one per AZ, local route only |
| `aws_route_table_association` | 4 | every subnet associated explicitly |
| `aws_security_group` | 2 | `nodes`, `database` |
| `aws_vpc_security_group_ingress_rule` | 1 | 5432 to `database` from `nodes` |
| `aws_vpc_security_group_egress_rule` | 1 | explicit all egress from `nodes` |

## Deliberately absent

- **No NAT gateway.** It is the largest recurring network cost and the emulator
  cannot forward a packet, so it could not be exercised locally. Adding it is a
  separate cost-approved change and is additive to the private route tables.
- **No VPC endpoints.** `ecr.api`, `ecr.dkr`, `s3` and `logs` are part of the
  target design (`docs/architecture/CLOUD_EKS.md`) but each is a separate
  resource with its own cost. They belong with the cluster root, not here.
- **No `0.0.0.0/0` on any data port.** The only two `0.0.0.0/0` occurrences are
  the public default route and node egress. PostgreSQL accepts 5432 from the
  node security group by reference, never from a CIDR.
- **No public S3 bucket.** This module creates no bucket at all.

## Every 0.0.0.0/0, accounted for

A reviewer should be able to check this list rather than grep and hope.

| Where | Why it is correct |
| --- | --- |
| `aws_route.public_internet` destination | the default route on a public tier; a public tier without it is not public |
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
associations, then route tables, then the internet gateway, then subnets, then
the VPC, by following the references.

## Verification

```bash
tofu fmt -check -recursive
tofu init -backend=false
tofu validate
```

All three pass. The provider is pinned to `~> 6.74` in `versions.tf` and the
resolved version is recorded in `aegis-project/docs/research/SOURCES.md`.

Applying this against the emulator is `local/`'s job, not this module's.
