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
    condition     = contains(["dev", "staging", "prod", "local"], var.env)
    error_message = "env must be one of dev, staging, prod, local."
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
  description = "Two AZs, in order. Subnets are allocated one public and one private CIDR per AZ."
  type        = list(string)

  validation {
    condition     = length(var.availability_zones) == 2
    error_message = "exactly two availability zones are supported: the private tier spans both for EKS and RDS placement."
  }
}

variable "public_subnet_cidrs" {
  description = "One CIDR per AZ, in the same order as availability_zones."
  type        = list(string)
  default     = ["10.20.0.0/20", "10.20.16.0/20"]

  validation {
    condition     = length(var.public_subnet_cidrs) == 2
    error_message = "public_subnet_cidrs needs exactly two entries, one per AZ."
  }
}

variable "private_subnet_cidrs" {
  description = "One CIDR per AZ, in the same order as availability_zones."
  type        = list(string)
  default     = ["10.20.32.0/20", "10.20.48.0/20"]

  validation {
    condition     = length(var.private_subnet_cidrs) == 2
    error_message = "private_subnet_cidrs needs exactly two entries, one per AZ."
  }
}

variable "tags" {
  description = "Extra tags merged into the mandatory set. Cannot override project, owner, env or expiry."
  type        = map(string)
  default     = {}
}
