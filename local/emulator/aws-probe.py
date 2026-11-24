#!/usr/bin/env python3
"""Sign one AWS request with SigV4 and print the emulator's literal reply.

See README.md beside this file for why this exists instead of the AWS CLI.

The emulator enforces request authentication, so an unsigned request proves
only that authentication works, not whether an operation is implemented. This
signs with the emulator's own per-run throwaway keys and prints:

  {"operation": ..., "service": ..., "status": ..., "body": ...}

Exit status is 0 whenever a reply was received, whatever its status: the probe
reports what the emulator said, so a 501 is a successful probe. A non-zero exit
means no reply arrived and the result must not be quoted as a matrix result.
"""

from __future__ import annotations

import argparse
import configparser
import datetime
import hashlib
import hmac
import json
import os
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

# EC2, STS, IAM and RDS all use the query protocol here: sending IAM or RDS as
# AWS JSON 1.1 or REST-JSON returns InvalidAction "request is missing the
# `Action` field", which is a protocol mismatch rather than an unimplemented
# operation. EKS is the one REST-JSON service in this set.
QUERY_VERSION = {
    "ec2": "2011-06-15",
    "sts": "2011-06-15",
    "iam": "2010-05-08",
    "rds": "2014-10-31",
}

# EKS is REST-JSON: the operation is a method plus a path, and the parameters
# are a JSON body. Only the routes a probe needs are listed; this is not a
# route table for the service.
REST_JSON = {
    "eks": {
        "CreateCluster": ("POST", "/clusters"),
        "DescribeCluster": ("GET", "/clusters/{name}"),
        "CreateNodegroup": ("POST", "/clusters/{clusterName}/node-groups"),
    },
}


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def hmac_sha256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def load_emulator_conf(port: int, home_override: str | None) -> dict[str, str]:
    """Read what the emulator wrote for this run.

    The emulator deletes these files on a clean stop, so a failure here means
    "no emulator is running on this port" rather than "bad credentials".
    """
    base = home_override or os.path.expanduser("~")
    run_dir = os.path.join(base, ".aws", "emulator", str(port))
    cred_path = os.path.join(run_dir, "emulator_credentials")
    ca_path = os.path.join(run_dir, "ca.pem")
    for path in (cred_path, ca_path):
        if not os.path.exists(path):
            sys.exit(
                f"probe: {path} not found. Is the emulator running on port {port}? "
                "The emulator deletes these files when it stops."
            )
    creds = configparser.ConfigParser()
    creds.read(cred_path)
    section = creds[creds.sections()[0]]
    return {
        "access_key": section["aws_access_key_id"],
        "secret_key": section["aws_secret_access_key"],
        "ca_path": ca_path,
        "endpoint": f"https://127.0.0.1:{port}",
    }


def sign(
    *,
    method: str,
    url: str,
    headers: dict[str, str],
    body: bytes,
    access_key: str,
    secret_key: str,
    region: str,
    service: str,
) -> dict[str, str]:
    """Return the request headers plus an Authorization header.

    The canonical-request rules that matter here are sorted-and-encoded query
    pairs, lower-cased sorted signed headers, and the payload hash.
    """
    parsed = urllib.parse.urlsplit(url)
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    datestamp = now.strftime("%Y%m%d")

    query_pairs = urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)
    canonical_qs = "&".join(
        f"{urllib.parse.quote(k, safe='-_.~')}={urllib.parse.quote(v, safe='-_.~')}"
        for k, v in sorted(query_pairs)
    )

    canonical_headers_map = {
        "host": parsed.netloc,
        "x-amz-date": amz_date,
        "x-amz-content-sha256": sha256_hex(body),
    }
    for name, value in headers.items():
        canonical_headers_map[name.lower()] = value

    signed_header_names = sorted(canonical_headers_map)
    canonical_headers = "".join(
        f"{name}:{canonical_headers_map[name].strip()}\n" for name in signed_header_names
    )
    signed_headers = ";".join(signed_header_names)

    canonical_request = "\n".join(
        [
            method,
            urllib.parse.quote(parsed.path or "/", safe="/-_.~"),
            canonical_qs,
            canonical_headers,
            signed_headers,
            sha256_hex(body),
        ]
    )
    scope = f"{datestamp}/{region}/{service}/aws4_request"
    string_to_sign = "\n".join(
        ["AWS4-HMAC-SHA256", amz_date, scope, sha256_hex(canonical_request.encode())]
    )

    k_date = hmac_sha256(("AWS4" + secret_key).encode(), datestamp)
    k_region = hmac_sha256(k_date, region)
    k_service = hmac_sha256(k_region, service)
    k_signing = hmac_sha256(k_service, "aws4_request")
    signature = hmac.new(k_signing, string_to_sign.encode(), hashlib.sha256).hexdigest()

    out = dict(headers)
    out["Host"] = parsed.netloc
    out["X-Amz-Date"] = amz_date
    out["X-Amz-Content-Sha256"] = sha256_hex(body)
    out["Authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={signed_headers}, Signature={signature}"
    )
    return out


def build_request(
    service: str, operation: str, params: dict[str, str], endpoint: str
) -> tuple[str, str, dict[str, str], bytes, str]:
    """Return (method, url, headers, body, signing_service)."""
    if service in QUERY_VERSION:
        # The query protocol allows the parameters in the query string or in a
        # form-encoded body. EC2 reads the body, and returns InvalidAction
        # "request is missing the `Action` field" when they arrive in the
        # query string instead, so send them the way EC2 reads them.
        pairs = [
            ("Action", operation),
            ("Version", QUERY_VERSION[service]),
            *params.items(),
        ]
        return (
            "POST",
            f"{endpoint}/",
            {"Content-Type": "application/x-www-form-urlencoded"},
            urllib.parse.urlencode(pairs).encode("utf-8"),
            service,
        )

    if service in REST_JSON:
        method, path_template = REST_JSON[service][operation]
        path = path_template
        for key, value in params.items():
            placeholder = "{" + key + "}"
            if placeholder in path:
                path = path.replace(placeholder, value)
        body = json.dumps(dict(params)).encode("utf-8")
        return (
            method,
            f"{endpoint}{path}",
            {"Content-Type": "application/json"},
            body,
            service,
        )

    if service == "s3":
        # Path-style, matching the emulator's own config
        # (signature_version = s3v4): the bucket is the first path segment.
        bucket = params.get("bucket", "")
        key = params.get("key", "")
        method = params.get("method", "GET").upper()
        body = params.get("_body", "").encode("utf-8")
        query = params.get("_query", "")
        path = "/" + "/".join(p for p in (bucket, key) if p)
        url = f"{endpoint}{path}" + (f"?{query}" if query else "")
        headers = {"Content-Type": "application/octet-stream"} if body else {}
        return method, url, headers, body, "s3"

    sys.exit(f"probe: unsupported service {service!r}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("service", help="ec2, sts, iam, s3, eks, rds")
    parser.add_argument("operation", help="e.g. DescribeVpcs")
    parser.add_argument(
        "--param",
        action="append",
        default=[],
        metavar="KEY=VALUE",
        help="request parameter, repeatable",
    )
    parser.add_argument(
        "--port", type=int, default=int(os.environ.get("EMULATOR_PORT", "9297"))
    )
    parser.add_argument("--region", default=os.environ.get("AWS_REGION", "us-east-1"))
    parser.add_argument("--home", default=None, help="override HOME holding .aws/emulator")
    args = parser.parse_args(argv)

    params: dict[str, str] = {}
    for item in args.param:
        if "=" not in item:
            sys.exit(f"probe: --param needs KEY=VALUE, got {item!r}")
        key, value = item.split("=", 1)
        params[key] = value

    conf = load_emulator_conf(args.port, args.home)
    method, url, headers, body, signing_service = build_request(
        args.service, args.operation, params, conf["endpoint"]
    )
    signed = sign(
        method=method,
        url=url,
        headers=headers,
        body=body,
        access_key=conf["access_key"],
        secret_key=conf["secret_key"],
        region=args.region,
        service=signing_service,
    )

    request = urllib.request.Request(url, data=body or None, headers=signed, method=method)
    context = ssl.create_default_context(cafile=conf["ca_path"])
    try:
        with urllib.request.urlopen(request, context=context, timeout=30) as response:
            status = response.status
            payload = response.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as err:
        # A refusal is the answer. Read it instead of turning a documented
        # error reply into a traceback.
        status = err.code
        payload = err.read().decode("utf-8", "replace")

    print(
        json.dumps(
            {
                "operation": args.operation,
                "service": args.service,
                "status": status,
                "body": payload,
            }
        )
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
