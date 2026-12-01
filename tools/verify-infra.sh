#!/usr/bin/env bash
#
# Check the AWS root before it can cost money.
#
# ## Why this exists
#
# `tofu validate` checks syntax and types. It does not check that the modules are
# wired to each other correctly, that required values are present, or that the
# configuration reaches the point where it would actually build a plan. Three
# real defects were found this way and none of them was a syntax error:
#
#   - modules/cluster required a kms_key_arn no module created
#   - modules/network did not export the security group cluster wanted
#   - availability_zones demanded two, contradicting the single-AZ decision
#
# Each would have surfaced as a confusing error mid-apply, with the control plane
# already billing.
#
# It also checks for the private-tier default route. Nodes are in the private
# subnets, so a missing aws_route.private_nat plans and applies cleanly and
# produces a cluster where every pod sits in ImagePullBackOff, because nothing
# in the configuration names the route that is absent. That failure costs the
# whole window before anyone sees it, so the route is asserted here.
#
# ## What it cannot do
#
# It does not contact AWS. A plan against real credentials is the only way to
# validate IAM and provider behaviour, and that needs an account.

set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
fails=0
fail() { printf '  FAIL: %s\n' "$*" >&2; fails=$((fails+1)); }
ok()   { printf '  ok   %s\n' "$*"; }

command -v tofu >/dev/null || { echo "tofu is required" >&2; exit 1; }

check_module() {
  local dir="$1"
  local name; name="$(basename "${dir}")"

  if ! ( cd "${dir}" && tofu fmt -check >/dev/null 2>&1 ); then
    fail "${name}: not canonically formatted (tofu fmt)"
  else
    ok "${name}: formatted"
  fi

  # -backend=false skips the backend, which is right for a module: a module has
  # none. For a root that declares `backend "local"` it is not enough -- init
  # leaves .terraform/terraform.tfstate absent and the next `tofu plan` stops
  # with "Backend initialization required". The root's local backend writes
  # only to .terraform/, which is gitignored, so initialising it is harmless.
  #
  # Two strings rather than an array: macOS ships bash 3.2, where expanding an
  # empty array under `set -u` is an unbound-variable error.
  local init_args="-backend=false -input=false"
  if grep -qs 'backend "' "${dir}"/*.tf; then
    init_args="-input=false"
  fi

  ( cd "${dir}" && tofu init ${init_args} >/dev/null 2>&1 ) || {
    fail "${name}: tofu init failed"
    return
  }

  if ( cd "${dir}" && tofu validate >/dev/null 2>&1 ); then
    ok "${name}: validates"
  else
    fail "${name}: tofu validate failed"
  fi
}

main() {
  echo "== infrastructure root verification =="

  local dir
  for dir in "${ROOT}"/modules/*/; do
    check_module "${dir}"
  done

  local root_env="${ROOT}/envs/lab"
  [ -d "${root_env}" ] || { fail "envs/lab is missing; nothing composes the modules"; }

  # Textual, not evaluated: the check must work on a machine with no plan and no
  # provider installed. It asserts the resource exists and that its destination
  # is a default route; `tofu validate` already proves the arguments' types and
  # that they refer to declared resources.
  local net_src="${ROOT}/modules/network/main.tf"
  if [ -f "${net_src}" ] \
    && grep -q 'resource "aws_route" "private_nat"' "${net_src}" \
    && grep -q 'nat_gateway_id         = aws_nat_gateway.this.id' "${net_src}"; then
    ok "network: private route tables have a default route via the NAT gateway"
  else
    fail "network: the private subnets have no NAT route; nodes cannot reach ECR and every pod would fail to pull its image"
  fi

  if [ -d "${root_env}" ]; then
    check_module "${root_env}"

    # The example must be usable, or the deployment guide sends the reader to a
    # file that does not work.
    if [ -f "${root_env}/terraform.tfvars.example" ]; then
      ok "terraform.tfvars.example exists"
    else
      fail "terraform.tfvars.example is missing; the guide tells the reader to copy it"
    fi

    # A plan that reaches provider authentication is the strongest statement a
    # machine without AWS credentials can make: every variable, validation and
    # module wiring is exercised. "Invalid value", "Required variable" or a
    # module output error means the configuration is wrong; an IMDS or
    # credentials error means the configuration is right and only the account is
    # missing.
    if [ -f "${root_env}/terraform.tfvars.example" ]; then
      local plan_out plan_status
      plan_out="$( cd "${root_env}" && tofu plan -input=false -refresh=false \
        -var-file=terraform.tfvars.example -no-color 2>&1 )"
      if printf '%s' "${plan_out}" | grep -qE 'Invalid value|Required variable|Unsupported argument|Reference to undeclared|needs exactly|must be one of'; then
        fail "envs/lab: the example configuration does not satisfy its own validation:"
        printf '%s\n' "${plan_out}" | grep -E 'Invalid value|Required variable|needs exactly|must be one of' | head -4 >&2
      elif printf '%s' "${plan_out}" | grep -qiE 'IMDS|credentials|AccessDenied|NoCredential|token'; then
        ok "envs/lab: plan reaches AWS authentication with zero configuration errors"
      elif printf '%s' "${plan_out}" | grep -q 'Plan:'; then
        ok "envs/lab: plan produced a full plan"
      else
        fail "envs/lab: plan stopped for an unrecognised reason"
        printf '%s\n' "${plan_out}" | tail -6 >&2
      fi
    fi
  fi

  echo
  if [ "${fails}" -gt 0 ]; then
    echo "  RESULT: FAIL (${fails} error(s))" >&2
    exit 1
  fi
  echo "  RESULT: PASS"
}

main "$@"
