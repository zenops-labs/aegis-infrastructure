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
  description = "Date this environment must be destroyed by, ISO-8601. A tag, not an enforcement."
  type        = string

  validation {
    condition     = can(regex("^\\d{4}-\\d{2}-\\d{2}$", var.expiry))
    error_message = "expiry must be YYYY-MM-DD."
  }
}

variable "vpc_cidr" {
  description = "VPC CIDR block. The design uses 10.20.0.0/16 (docs/architecture/CLOUD_EKS.md)."
  type        = string
  default     = "10.20.0.0/16"
}

variable "availability_zones" {
  description = "AZs, in order. One public and one private subnet are allocated per AZ. One is the cost-optimised lab shape; two or more is the availability shape. See aegis-project/docs/AWS_DEPLOYMENT_READINESS.md for what a single AZ loses."
  type        = list(string)

  # Deliberately not fixed at 2. The owner chose a single AZ to control cost, and
  # an earlier version of this module rejected that: it demanded exactly two,
  # which made the documented decision impossible to apply. The count is a
  # deployment choice; what must hold is that subnets and AZs agree one-for-one,
  # which is checked on the subnet variables.
  validation {
    condition     = length(var.availability_zones) >= 1
    error_message = "at least one availability zone is required."
  }
}

variable "public_subnet_cidrs" {
  description = "One CIDR per AZ, in the same order as availability_zones."
  type        = list(string)
  default     = ["10.20.0.0/20", "10.20.16.0/20"]

  # Must match availability_zones one-for-one, not equal 2. The count is a
  # deployment choice: the owner chose a single AZ for cost, and a module that
  # refuses fewer than two makes that choice impossible. A per-AZ mismatch is
  # still rejected, because a subnet with no AZ is a routing bug that surfaces
  # only when a node group tries to use it.
  validation {
    condition     = length(var.public_subnet_cidrs) == length(var.availability_zones)
    error_message = "public_subnet_cidrs needs exactly one entry per availability zone."
  }
}

variable "private_subnet_cidrs" {
  description = "One CIDR per AZ, in the same order as availability_zones."
  type        = list(string)
  default     = ["10.20.32.0/20", "10.20.48.0/20"]

  # Must match availability_zones one-for-one, not equal 2. The count is a
  # deployment choice: the owner chose a single AZ for cost, and a module that
  # refuses fewer than two makes that choice impossible. A per-AZ mismatch is
  # still rejected, because a subnet with no AZ is a routing bug that surfaces
  # only when a node group tries to use it.
  validation {
    condition     = length(var.private_subnet_cidrs) == length(var.availability_zones)
    error_message = "private_subnet_cidrs needs exactly one entry per availability zone."
  }
}

variable "tags" {
  description = "Extra tags merged into the mandatory set. Cannot override project, owner, env or expiry."
  type        = map(string)
  default     = {}
}

variable "flow_log_retention_days" {
  description = "CloudWatch retention for VPC flow logs. Bounded because an unbounded log group is a bill that grows silently and nobody notices until the invoice."
  type        = number
  default     = 7

  validation {
    condition     = var.flow_log_retention_days >= 1
    error_message = "flow_log_retention_days must be at least 1; 0 means never expire."
  }
}

variable "kms_key_arn" {
  description = "KMS key for the flow-log group. Null leaves the group on the AWS-managed default, which encrypts at rest but not under a key this project controls or rotates."
  type        = string
  default     = null
}
