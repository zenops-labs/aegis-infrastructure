variable "region" {
  description = "Region the emulator is faked as. The emulator implies nothing about a real cloud region."
  type        = string
  default     = "us-east-1"
}

variable "endpoint_url" {
  description = "The emulator's HTTPS endpoint. Loopback only."
  type        = string
  default     = "https://127.0.0.1:9297"

  validation {
    condition     = startswith(var.endpoint_url, "https://127.0.0.1:")
    error_message = "The local layer may only ever target a loopback emulator. This guard exists so a stray environment variable cannot point it at AWS."
  }
}

variable "project" {
  description = "Project tag."
  type        = string
  default     = "aegis"
}

variable "owner" {
  description = "Owner tag. Required, as in the module."
  type        = string
}

variable "env" {
  description = "Environment tag. Fixed to 'local' for this layer."
  type        = string
  default     = "local"

  validation {
    condition     = var.env == "local"
    error_message = "The emulator layer is never dev, staging or prod. Use the matching root under roots/ for those."
  }
}

variable "expiry" {
  description = "Expiry tag. The emulator holds nothing after it stops, but the tag keeps the module contract honest."
  type        = string
}
