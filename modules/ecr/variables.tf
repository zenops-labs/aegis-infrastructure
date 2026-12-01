variable "project" {
  type    = string
  default = "aegis"
}

variable "owner" {
  type = string
}

variable "env" {
  type = string
}

variable "expiry" {
  description = "ISO date by which these repositories must be destroyed."
  type        = string
}

variable "kms_key_arn" {
  description = "KMS key for image-layer encryption at rest."
  type        = string
}

variable "repository_names" {
  description = "One repository per service. Names match the two service repositories, not the manifests."
  type        = list(string)
  default     = ["aegis-api", "aegis-shipment"]
}

variable "namespaces" {
  description = <<-EOT
    Repository path prefixes, one per environment that pulls images. Each
    (namespace, service) pair becomes its own repository, named
    `<namespace>/<service>`.

    These are the Kubernetes namespace names from aegis-gitops, not AWS
    environment names. They were previously derived from var.env, which meant
    a single-environment stack could only ever serve one of the three overlays.
  EOT
  type        = list(string)
  default     = ["dev", "staging", "prod-sim"]

  validation {
    condition = alltrue([
      for ns in var.namespaces : can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", ns))
    ])
    error_message = <<-EOT
      Every namespace must be a lowercase DNS label: letters, digits and single
      hyphens, no leading or trailing hyphen. ECR rejects anything else at apply
      time with a message that does not name the offending value, and an invalid
      prefix also breaks the image reference every overlay builds from it.
    EOT
  }
}
