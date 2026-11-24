# Agent instructions — aegis-infrastructure

OpenTofu for AWS and for local AWS-API acceptance. **No modules exist yet and no AWS account exists.**

## Absolute prohibitions

- **Do not run `tofu apply` against real AWS.** It is not authorised. G3 requires an approved spend ceiling, a verified estimate and an approved teardown task.
- Do not create, modify or delete any cloud resource.
- Do not commit state, plan binaries, `terraform.tfvars`, or output containing secrets or account identifiers.
- Do not add a provider or module without recording its version, source and licence, with an access date.
- Do not make the local emulator layer claim anything about real AWS.

Local-only actions that are allowed: `tofu fmt`, `tofu init -backend=false`, `tofu validate`, and `tofu apply` against the **emulator** once that task is approved.

## Read first

1. `aegis-project/docs/architecture/CLOUD_EKS.md` — the design this code must implement.
2. `aegis-project/docs/research/EMULATOR_COVERAGE.md` — what the local layer can and cannot prove.
3. `aegis-project/docs/finops/TEARDOWN_PLAN.md` — every resource you create is a resource someone must destroy.

## Rules for any module

- Separate state root per lifecycle: `bootstrap`, `network`, `cluster`, `data`. Never one root.
- Pin the provider version with a pessimistic constraint; never `latest`.
- Every resource tagged `project`, `owner`, `env`, `expiry`.
- `prevent_destroy` on the state bucket and on the database, removed deliberately in a reviewed change, not in passing.
- No `0.0.0.0/0` on a data port.
- No public S3 bucket, ever.
- Outputs must not contain secrets; use Secrets Manager references.
- Assume the reader will run `tofu destroy` under time pressure. Make the order obvious.

## Emulator layer

`local/` applies the real modules against the emulator to catch provider-schema and ordering errors cheaply. When it fails, record the exact provider error. When it succeeds, do not describe it as a working cluster — the emulator runs no node and schedules no pod.

Emulator operational notes (verified): the container needs `--memory=2g`; telemetry off; loopback ports only; a bind mount not writable by uid 1000 makes it fail at startup; its resource endpoints are not signature-checked.

## Handoff

Report the command, the exit status and the diff summary. A plan that was not run is `Not run`.
