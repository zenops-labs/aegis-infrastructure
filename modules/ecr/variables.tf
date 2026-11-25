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
