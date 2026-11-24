# aegis-infrastructure

OpenTofu for everything in AWS, and for the local AWS-API acceptance tests that run without an account.

**Status: scaffold only.** No modules exist. No AWS account exists. Nothing has been provisioned and nothing may be until G3 approval.

## Responsibility

| Owns | Does not own |
| --- | --- |
| VPC, subnets, routing, endpoints, security groups | Kubernetes objects (that is `aegis-gitops`) |
| EKS control plane, node groups, add-ons, access entries | application images (those are the service repositories) |
| RDS, parameter groups, scoped DB roles | image promotion decisions |
| ECR, IAM roles and policies, KMS | dashboards and policies inside the cluster |
| Remote state, bootstrap, teardown and cost scripts | |

One reconciler per field. OpenTofu creates the cluster and installs the GitOps controller once; after that, `aegis-gitops` owns Kubernetes state and OpenTofu does not touch it again.

## Layout

```
modules/     reusable cloud modules: network, eks, rds, iam, ecr
roots/       per-lifecycle roots with separate state:
               bootstrap   state bucket, lock table or lockfile
               network     VPC and endpoints
               cluster     EKS and node groups
               data        RDS and secrets wiring
local/       the same modules applied against the AWS Emulator, to catch
             provider-schema and dependency errors with no account and no cost
scripts/     cost estimate helpers, teardown, residual scan
```

Separate roots by blast radius, not by convenience. A single root that can create a database and a VPC in one apply is one mistake away from a very bad day.

## What the local layer may and may not prove

Verified on 2026-11-24 against AWS Emulator `v1.0.603` (evidence in `aegis-project/coordination/reports/AEGIS-020/`):

**May prove:** the AWS provider accepts our schema, create calls succeed, the dependency order is right, and IAM policy documents are well-formed.

**May not prove:** that a node runs, a pod schedules, IAM authorises, a packet routes, the RDS auth path works, or any security control.

Do not write "validated on EKS" from a local apply. Write "validated against the emulator's API surface".

## Rules

1. Never commit state, plan files, `terraform.tfvars`, or outputs containing secrets.
2. Pin the provider version; record it with the source and date in `aegis-project/docs/research/SOURCES.md`.
3. Every resource carries `project`, `owner`, `env`, `expiry` tags. Untagged resources cannot be found during a residual scan.
4. Teardown is approved **before** provisioning. See `aegis-project/docs/finops/TEARDOWN_PLAN.md`.
5. No apply against real AWS without an approved ceiling and a verified estimate.
6. Deleting `Service type=LoadBalancer` objects and PVCs is a **pre**-destroy step, not an afterthought — they own load balancers and EBS volumes.

## Verification

```bash
tofu fmt -check -recursive
tofu init -backend=false
tofu validate
```

`tofu validate` offline requires no credentials. `tofu plan` against AWS does, and is a G3 action.

## Canonical context

- Cloud design: `aegis-project/docs/architecture/CLOUD_EKS.md`
- Cost model: `aegis-project/docs/finops/COST_MODEL.md`
- Teardown: `aegis-project/docs/finops/TEARDOWN_PLAN.md`
- Emulator coverage: `aegis-project/docs/research/EMULATOR_COVERAGE.md`

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.
