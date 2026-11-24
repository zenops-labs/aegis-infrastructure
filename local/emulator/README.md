# Local AWS-API acceptance layer

This directory holds what is needed to run the AWS Emulator on loopback and to
probe it. It is ADR-0002 **Layer 2**: infrastructure code may be checked for
provider-schema and dependency errors here, and nothing observed here says
anything about real AWS, about a working cluster, or about a security control.

| File | Purpose |
| --- | --- |
| `Dockerfile` | The emulator image. Vendor Dockerfile plus the `aarch64` package these hosts need. |
| `aws-probe.py` | Signs one AWS request with SigV4 and prints the literal status and body. |

The image is started by `make emulator-up` in `aegis-project`, which publishes
only `127.0.0.1` and sets `EMULATOR_TELEMETRY=off`. The two repositories are not
siblings in every checkout layout, so `make emulator-build` finds this
Dockerfile through `CDPATH` or `EMULATOR_DOCKERFILE`.

## Stopping it leaves files behind

`make emulator-down` runs `docker rm -f`, which kills the container without the
emulator's own shutdown, so `~/.aws/emulator/<port>/` keeps `ca.pem`, `config`,
`emulator_credentials` and `truststore.p12`. All are mode `0600` and inert once
the container is gone: nothing listens and the keys belong to the stopped run.
They are still credential-shaped files on disk. Either `rm -rf ~/.aws/emulator`
when finished, or stop the container with SIGTERM so the emulator cleans up
the directory itself. Emulated state is always lost on stop; only these files
survive.

## Why a probe instead of the AWS CLI

The AWS CLI is deliberately **not** installed on this project's machines, and
the `aws agent-toolkit add-skill aws-emulator` route was not taken. Both are
recorded as not approved in `coordination/APPROVALS.md` under the limits of the
2026-11-25 batch approval. The emulator is driven through `make` and `docker`.

An unsigned `curl` proves only that request authentication is enforced: every
unsigned call returns `403 MissingAuthenticationToken` whatever the operation.
To learn whether an operation is implemented, the request must be signed with
the emulator's own throwaway keys, which is all `aws-probe.py` does.

```bash
python3 local/emulator/aws-probe.py sts GetCallerIdentity
python3 local/emulator/aws-probe.py ec2 DescribeVpcs
python3 local/emulator/aws-probe.py ec2 CreateVpc --param CidrBlock=10.20.0.0/16
python3 local/emulator/aws-probe.py s3 ListBuckets
```

It prints one JSON line per call so a report can quote it verbatim:

```json
{"operation": "DescribeVpcs", "service": "ec2", "status": 200, "body": "..."}
```

Exit status is `0` whenever a response was received, whatever its status: the
probe asks what the emulator says, so recording a `501` is a successful probe.
A non-zero exit means the request never reached the emulator.

Credentials, the CA bundle and the endpoint are read from
`~/.aws/emulator/<port>/`, which the emulator writes per run. Those keys work
only against that run and are never printed or copied into this repository.

## Reading the results honestly

- EC2 and STS are called with the **query protocol** (`Action=X&Version=Y`).
  IAM and S3 are called with their own protocols. A service rejecting the
  protocol assumption returns a protocol error; a report must not record that
  as "unimplemented".
- S3 is path-style using the emulator's `signature_version = s3v4`.
- The resource endpoints the emulator opens on other ports are **not
  signature-checked**; this probe does not touch them.
- No response is cached or replayed. Re-run the probe against a running
  emulator to reproduce any line in the evidence report.
