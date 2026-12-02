variable "project" {
  description = "Project tag, used in every resource name and as a tag."
  type        = string
  default     = "aegis"
}

variable "owner" {
  description = "Owner tag. Required: an untagged resource cannot be attributed during teardown."
  type        = string

  validation {
    condition     = length(trimspace(var.owner)) > 0
    error_message = "owner must name the person or role accountable for destroying this."
  }
}

variable "env" {
  description = "Environment name. Determines resource names and tags."
  type        = string
  default     = "lab"
}

variable "expiry" {
  description = "ISO date by which this stack must be destroyed. Required, because a lab resource without an expiry becomes permanent by accident."
  type        = string

  validation {
    condition     = can(regex("^\\d{4}-\\d{2}-\\d{2}$", var.expiry))
    error_message = "expiry must be an ISO date, YYYY-MM-DD."
  }
}

# ------------------------------------------------------------------ placement
variable "region" {
  description = "AWS region. Left unset deliberately: no value is a safe default, and the choice drives price, AZ count and EKS version availability."
  type        = string
}

variable "availability_zones" {
  description = "Availability zones. ONE by default, matching the owner's single-AZ decision. Two or more is the production shape; see AWS_DEPLOYMENT_READINESS.md for what single-AZ loses."
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) >= 1
    error_message = "at least one availability zone is required."
  }
}

variable "vpc_cidr" {
  description = "VPC CIDR. /16 gives room for the pod network if the VPC CNI is used later."
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_cidrs" {
  description = "Public subnet CIDRs, one per AZ. A load balancer needs these."
  type        = list(string)
  default     = ["10.0.0.0/20"]
}

variable "private_subnet_cidrs" {
  description = "Private subnet CIDRs, one per AZ. Nodes and the control plane ENIs live here."
  type        = list(string)
  default     = ["10.0.16.0/20"]
}

# ---------------------------------------------------------------------- cluster
variable "kubernetes_version" {
  description = "EKS control plane version. Pinned: a drifting minor changes behaviour under a running cluster."
  type        = string
  default     = "1.31"
}

variable "node_instance_types" {
  description = "Node instance types. t4g is ARM64 and cheapest; the images are arm64-only, which is why this is not a free choice."
  type        = list(string)
  default     = ["t4g.small"]

  validation {
    # Mirrors modules/cluster. The module can be called without this root, so
    # the same rule has to hold here or the guarantee depends on which root
    # called it -- and this root is the one a reader edits.
    #
    # Why it exists: the service images are linux/arm64 only. An x86 node
    # accepts the scheduling and then every container dies with `exec format
    # error`, which looks like a bad image rather than a bad instance type.
    condition = alltrue([
      for t in var.node_instance_types : can(regex("^(t4g|m6g|m7g|c6g|c7g|r6g|r7g)\\.", t))
    ])
    error_message = "node_instance_types must all be Graviton (t4g, m6g/m7g, c6g/c7g, r6g/r7g) with a size suffix, because the container images are linux/arm64 only. An x86 node fails at runtime with exec format error."
  }
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT. SPOT is cheap and can be reclaimed, which is a failure mode worth meeting deliberately rather than by accident."
  type        = string
  default     = "SPOT"
}

variable "node_desired_size" {
  # Three, not two, and the reason is a hard ENI limit rather than CPU.
  #
  # A t4g.small allocates 11 pods per node (the VPC CNI ceiling for its
  # instance class), so two nodes give 22 slots. The stack needs roughly 33:
  # Argo CD is nine pods on its own, kube-system takes eight, and each of the
  # three environment overlays runs two Deployments plus a database and a
  # broker. The first real apply proved it - the Argo CD redis init job could
  # not schedule at all:
  #
  #   0/2 nodes are available: 2 Too many pods
  #
  # Three nodes give 33 slots, which fits with no headroom. The ALB controller
  # runs one replica in this lab for that reason rather than two.
  #
  # This is not a CPU decision and raising the instance size would not be the
  # equivalent fix: a t4g.medium gives 17 slots per node at roughly twice the
  # hourly cost, so two nodes would be both smaller and dearer than three
  # small ones.
  type    = number
  default = 3
}

variable "node_min_size" {
  description = "Never zero: a self-drained cluster has no node to run the scheduler that would scale it back."
  type        = number
  default     = 1

  validation {
    condition     = var.node_min_size >= 1
    error_message = "node_min_size must be at least 1."
  }
}

variable "node_max_size" {
  description = "A ceiling is a cost control, not an optimisation."
  type        = number
  # Four, so a rolling update has somewhere to put the replacement node while
  # the old one drains. A max_size equal to desired_size makes max_unavailable
  # the only lever, and that removes capacity during the update instead of
  # adding it.
  default = 4
}

variable "enable_load_balancer_controller" {
  description = "Create the AWS Load Balancer Controller's Pod Identity agent, IAM policy and role. On by default; turn it off for a deployment that must not be able to create an ALB, because an ALB bills per hour whether or not anything uses it and outlives the cluster destroy."
  type        = bool
  default     = true
}

variable "endpoint_public_access" {
  description = "Expose the Kubernetes API outside the VPC. On by default in this lab because the operator is on a laptop; a production cluster should use a bastion or SSM instead."
  type        = bool
  default     = true
}

variable "public_access_cidrs" {
  description = "CIDRs allowed to reach a public endpoint. Required when endpoint_public_access is true, and must not be a non-routable range such as 0.0.0.0/0. Run `curl -s https://checkip.amazonaws.com` and pass that address with /32."
  type        = list(string)
  default     = []

  validation {
    # The obvious check -- "is 0.0.0.0/0 in the list" -- misses 0.0.0.0/0
    # written another way (/0 masks through every address anyway), and it
    # cannot express "is this range routable at all". Parsing the CIDR asks the
    # question that matters: a range with /0 or belonging to a reserved block
    # never names the operator, and EKS would reject it long after the review.
    condition = alltrue([
      for cidr in var.public_access_cidrs : can(cidrhost(cidr, 0)) && cidrhost(cidr, 0) != "0.0.0.0"
    ])
    error_message = "public_access_cidrs must be specific address ranges such as 203.0.113.7/32, not 0.0.0.0/0. Use the operator's own address."
  }

  validation {
    condition     = !var.endpoint_public_access || length(var.public_access_cidrs) > 0
    error_message = "endpoint_public_access is true but public_access_cidrs is empty. An empty list means EKS applies 0.0.0.0/0, which opens the control plane to the internet."
  }
}

# -------------------------------------------------------------------------- ECR
variable "repository_names" {
  type    = list(string)
  default = ["aegis-api", "aegis-shipment"]
}

# ------------------------------------------------------------------ observability
variable "log_retention_days" {
  description = "EKS control-plane log retention. EKS keeps logs forever by default, which is a bill that grows silently."
  type        = number
  default     = 7
}

variable "flow_log_retention_days" {
  description = "VPC flow-log retention. Same reasoning as log_retention_days: bounded, not infinite."
  type        = number
  default     = 7
}

# ---------------------------------------------------------------------- budget
variable "budget_alert_email" {
  description = "Address AWS Budgets sends the threshold alerts to. Required with no default: a budget whose alert goes nowhere is a guardrail that reports nothing, and defaulting it would let that happen silently."
  type        = string

  validation {
    # A malformed subscriber only fails at notification time, by which point the
    # spend has happened. The shape is checked here, where a plan still stops.
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.budget_alert_email))
    error_message = "budget_alert_email must be a single email address, with no spaces and a domain containing a dot."
  }
}

variable "operator_role_name" {
  description = <<-EOT
    IAM role NAME (not ARN) that gets cluster-admin through an EKS access entry.
    The account id is filled in at plan time from the caller identity, so this
    value is the same in every account and nothing account-specific is committed.

    Default is the role this project's operator assumes. A fork with a different
    role sets this to its own, and the access entry follows.
  EOT
  type        = string
  default     = "managed/AccountFullAccessRole"

  validation {
    condition     = can(regex("^[A-Za-z0-9+=,.@_/-]+$", var.operator_role_name))
    error_message = "operator_role_name must be a role name or role path, without the arn:aws:iam prefix or an account id."
  }
}

# ------------------------------------------------------------------ CNI policy
#
# Both values are repeated here rather than relying on the module defaults: a
# reader of this root should see the cluster-wide policy decision in the root
# that describes this environment, not have to open the module to discover it.
variable "enable_network_policy" {
  description = "Adopt the VPC CNI add-on with NetworkPolicy enforcement on. See modules/cluster for what it changes and why the policies were inert until now."
  type        = bool
  default     = true
}

variable "vpc_cni_addon_version" {
  description = "Exact EKS add-on build for the VPC CNI. Pinned to the build already running so adoption changes one thing, not two."
  type        = string
  default     = "v1.22.4-eksbuild.14"
}
