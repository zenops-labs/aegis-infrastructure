# local — the emulator layer

Applies `../modules/network` **unchanged** against the AWS Emulator. This is
ADR-0002 **Layer 2**: it catches provider-schema and dependency-order errors
with no account and no cost.

**What a successful apply here proves:** the provider accepts these arguments,
18 resources are in a workable order, and the emulator persists what was
created with its tags.

**What it does not prove:** that a packet routes, that a node exists, that IAM
authorises, or that any security control works. The emulator runs no node and
schedules no pod. Do not write "validated on AWS" from this.

## Run it

The emulator must be running on loopback first (`make emulator-up` in
`aegis-project`). Then, from this directory:

```bash
D="$HOME/.aws/emulator/9297"
export AWS_ENDPOINT_URL=https://127.0.0.1:9297
export AWS_SHARED_CREDENTIALS_FILE="$D/emulator_credentials"
export AWS_CONFIG_FILE="$D/config"
export AWS_CA_BUNDLE="$D/ca.pem"
export AWS_EC2_METADATA_DISABLED=true
export AWS_REGION=us-east-1 AWS_DEFAULT_REGION=us-east-1
export AWS_DISABLE_HOST_PREFIX_INJECTION=true

tofu init -backend=false
tofu validate
tofu plan  -var owner=<you> -var expiry=YYYY-MM-DD
tofu apply -var owner=<you> -var expiry=YYYY-MM-DD
tofu destroy -var owner=<you> -var expiry=YYYY-MM-DD
```

Those variables are the emulator's published settings. The credentials file is
written 0600 per run and is never copied into this repository.

`endpoint_url` is guarded: it must start with `https://127.0.0.1:`, so a stray
environment variable cannot point this root at AWS.

## Observed result, 2026-11-25

| Step | Result |
| --- | --- |
| `tofu fmt -check -recursive` | exit 0 |
| `tofu init -backend=false` | exit 0, aws v6.74.0 |
| `tofu validate` | exit 0, valid |
| `tofu apply` | exit 0, **18 added, 0 changed, 0 destroyed** |
| `tofu plan` after apply | exit 2 — one permanent diff, see below |
| `tofu destroy` | exit 0, 18 destroyed, correct order, no manual pre-step |

### The one non-converging attribute

`aws_vpc_security_group_ingress_rule.database_from_nodes` reports a diff on
every plan:

```
~ referenced_security_group_id = "000000000000/sg-000000000000000bc" -> "sg-000000000000000bc"
```

The emulator echoes the owner id inside the referenced group id, which real AWS
does not. The module is correct; the emulator's read path is not. Expect this
diff locally and ignore it. Full evidence in
`aegis-project/coordination/reports/AEGIS-020b/emulator-matrix-and-tofu-apply.md`.

## Files

| File | Purpose |
| --- | --- |
| `main.tf` | provider wiring to the emulator endpoint and the module call |
| `variables.tf` | region, endpoint guard, tag inputs |
| `outputs.tf` | module outputs passed through |
| `terraform.tfvars.example` | copy to `terraform.tfvars`; that file is ignored |
| `.terraform.lock.hcl` | committed so a fresh init resolves the same provider |

`emulator/` holds the container definition and the signed API probe; see
`emulator/README.md`.
