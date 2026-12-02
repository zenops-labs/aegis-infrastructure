variable "project" {
  description = "Project tag. Every resource carries it so a residual scan can find it."
  type        = string
  default     = "aegis"

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.project))
    error_message = "project must be lower-case alphanumeric or hyphen."
  }
}

variable "owner" {
  description = "Owner tag. Required: an untagged resource cannot be attributed during teardown."
  type        = string

  validation {
    condition     = length(trimspace(var.owner)) > 0
    error_message = "owner must not be empty. Set it to the person or role accountable for tearing this down."
  }
}

variable "env" {
  description = "Environment name, used as a resource name prefix and as a tag."
  type        = string

  validation {
    condition     = contains(["dev", "staging", "prod", "local", "lab"], var.env)
    error_message = "env must be one of dev, staging, prod, local, lab."
  }
}

variable "expiry" {
  description = "Date this environment must be destroyed by. Required, because a lab resource without an expiry becomes permanent by accident."
  type        = string

  validation {
    condition     = can(regex("^\\d{4}-\\d{2}-\\d{2}$", var.expiry))
    error_message = "expiry must be an ISO date, YYYY-MM-DD."
  }
}

variable "kubernetes_version" {
  description = "EKS control plane version. Pin it: a drifting minor version changes behaviour under a running cluster."
  type        = string
  default     = "1.31"
}

variable "private_subnet_ids" {
  description = "Private subnets for the control plane ENIs and the node group. At least two AZs, or EKS refuses to create the cluster."
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "EKS requires subnets in at least two availability zones."
  }
}

variable "cluster_security_group_id" {
  description = <<-EOT
    Security group from the network module attached to the control plane ENIs.

    The name is historical. It is the network module's `nodes` group, not the
    group EKS creates for the cluster: an EKS cluster always keeps its own
    managed group, and this one is attached *in addition* so a rule that names
    this group can be written without knowing the EKS-generated ID.

    It is NOT used as the node group's security group. That was tried and
    produced a node group that never became ACTIVE, because the group has no
    ingress rules; the launch template now leaves the field to EKS. See the
    comment on `aws_launch_template.nodes`.
  EOT
  type        = string
}

variable "kms_key_arn" {
  description = "KMS key used to envelope-encrypt Kubernetes secrets in etcd."
  type        = string
}

variable "node_instance_types" {
  description = "Instance types for the managed node group. Two small instances beat one large one for failure isolation. Must be Graviton: the service images are linux/arm64 only."
  type        = list(string)
  default     = ["t4g.small"]

  validation {
    # Every image this cluster runs is built for linux/arm64. An x86 node does
    # not fail at plan time or at node join -- it accepts the pod, schedules it,
    # and then the container exits with `exec format error`, which reads like a
    # broken image during an apply-day panic. The architecture coupling belongs
    # here, where the choice is made, so the only way to get an x86 node is to
    # change this line deliberately rather than to pass a familiar type name.
    condition = alltrue([
      for t in var.node_instance_types : can(regex("^(t4g|m6g|m7g|c6g|c7g|r6g|r7g)\\.", t))
    ])
    error_message = "node_instance_types must all be Graviton (t4g, m6g/m7g, c6g/c7g, r6g/r7g) with a size suffix, because the container images are linux/arm64 only. An x86 node fails at runtime with exec format error."
  }
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT. SPOT is cheaper and can be reclaimed, which is a failure mode worth teaching deliberately rather than meeting by accident."
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.node_capacity_type)
    error_message = "node_capacity_type must be ON_DEMAND or SPOT."
  }
}

# The AMI architecture is a SECOND field from the instance type, and the first
# real apply proved the two can disagree: `t4g.small` is a valid Graviton type,
# but with ami_type unset EKS defaulted to AL2023_x86_64_STANDARD and rejected
# the node group after the control plane was already running and billing.
#
# The instance-type validation above could not catch that, because it only ever
# inspects the instance-type string. Setting ami_type explicitly in the node
# group is the fix; this variable exists so the value is not a literal buried
# in a resource, and so its single legal value is stated where it can be read.
variable "node_ami_type" {
  description = "EKS node AMI type. AL2023_ARM_64_STANDARD, because every node is Graviton and every image is linux/arm64."
  type        = string
  default     = "AL2023_ARM_64_STANDARD"

  validation {
    condition     = var.node_ami_type == "AL2023_ARM_64_STANDARD"
    error_message = "node_ami_type must be AL2023_ARM_64_STANDARD. Any _x86_64_ AMI type is rejected by EKS against a t4g instance type, and accepting one here would only move that error from plan time to apply time - after the control plane is already running."
  }
}

variable "node_desired_size" {
  description = "Desired node count."
  type        = number
  default     = 2
}

variable "node_min_size" {
  description = "Minimum node count. Zero would let the cluster drain itself to nothing during an upgrade."
  type        = number
  default     = 1

  validation {
    condition     = var.node_min_size >= 1
    error_message = "node_min_size must be at least 1; a self-draining cluster cannot recover."
  }
}

variable "node_max_size" {
  description = "Maximum node count. A ceiling is a cost control, not an optimisation."
  type        = number
  default     = 3
}

variable "enable_load_balancer_controller" {
  description = "Create the AWS Load Balancer Controller's Pod Identity agent, IAM policy and role. On by default because the cluster needs an ingress path once ADR-0006 is accepted; off is the cost-conscious shape, where nothing can create an ALB and therefore nothing can bill per hour. Turning it off also removes an ELB that a LoadBalancer Service would otherwise leave behind after the cluster is destroyed."
  type        = bool
  default     = true
}

variable "endpoint_public_access" {
  description = "Allow the Kubernetes API from outside the VPC. Off by default; turning it on widens the attack surface on a control plane protected only by IAM."
  type        = bool
  default     = false
}

variable "public_access_cidrs" {
  description = "CIDRs allowed to reach a public endpoint. Ignored while endpoint_public_access is false, but still validated: a value that only fails when it is switched on fails at the worst moment."
  type        = list(string)
  default     = []

  validation {
    # Mirrors envs/lab. The module can be called without that root, so the same
    # rule has to hold here or the guarantee depends on which root called it.
    condition = alltrue([
      for cidr in var.public_access_cidrs : can(cidrhost(cidr, 0)) && cidrhost(cidr, 0) != "0.0.0.0"
    ])
    error_message = "public_access_cidrs must be specific address ranges such as 203.0.113.7/32, not 0.0.0.0/0."
  }
}

variable "operator_role_arns" {
  description = <<-EOT
    IAM roles that get cluster-admin via an EKS access entry.

    `bootstrap_cluster_creator_admin_permissions = false` is deliberate: no
    identity is admin just because it created the cluster. The consequence is
    that a fresh apply leaves the cluster unreachable by kubectl -- anyone who
    tries gets

      error: You must be logged in to the server (Unauthorized)

    which says nothing about access entries. This variable is the other half:
    the roles that ARE allowed in, named explicitly and reviewed in a diff.

    It was added after a live apply, because the operator's access entry had
    only been created with `aws eks create-access-entry` by hand. That worked,
    and it was invisible to the next person who destroyed and recreated the
    cluster.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for arn in var.operator_role_arns : can(regex("^arn:aws:iam::\\d{12}:role/", arn))
    ])
    error_message = "operator_role_arns must contain IAM ROLE ARNs (arn:aws:iam::<12 digits>:role/...), not users, groups or STS session ARNs. An assumed-role ARN is rejected at apply time with 'invalid principal'."
  }
}

variable "enable_network_policy" {
  description = <<-EOT
    Adopt the VPC CNI as a managed add-on with `enableNetworkPolicy: "true"`.

    NetworkPolicy objects are inert without an enforcing dataplane. On this
    cluster they were applied for weeks while `dev -> staging` stayed reachable,
    because the CNI ran with `--enable-network-policy=false` and no policy agent
    existed. The policies proved nothing; they only described an intent.

    Turning this on starts the aws-network-policy-agent container inside
    `aws-node`. It is a cluster-wide change with a real blast radius: a policy
    that is missing an allow will start dropping traffic that used to work. Test
    the allowed paths, not only the denied one, before believing it.
  EOT
  type        = bool
  default     = true
}

variable "vpc_cni_addon_version" {
  description = <<-EOT
    The exact VPC CNI add-on build to install.

    Pinned rather than defaulted to the cluster-version default, because this
    add-on is being ADOPTED over a self-managed CNI that is already running. If
    the version also changed, a failure could not be attributed to the
    configuration or to the version, and recovering would mean guessing which.

    The value must match, or deliberately supersede, the image in the running
    `aws-node` DaemonSet. Read it with:

      kubectl -n kube-system get ds aws-node \
        -o jsonpath='{.spec.template.spec.containers[0].image}'

    and take the tag after the final colon, for example `v1.22.4-eksbuild.14`.
  EOT
  type        = string
  default     = "v1.22.4-eksbuild.14"

  validation {
    condition     = can(regex("^v\\d+\\.\\d+\\.\\d+-eksbuild\\.\\d+$", var.vpc_cni_addon_version))
    error_message = "vpc_cni_addon_version must look like v1.22.4-eksbuild.14. A bare image tag or 'latest' is rejected: the add-on API resolves a version string, not an image reference, and 'latest' makes the pin meaningless."
  }
}
