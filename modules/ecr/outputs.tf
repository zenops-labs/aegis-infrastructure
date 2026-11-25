output "repository_urls" {
  description = "Map of service name to registry URL, for the push step in CI."
  value       = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "repository_arns" {
  description = "Map of service name to repository ARN, for a push-policy grant."
  value       = { for k, r in aws_ecr_repository.this : k => r.arn }
}

output "registry_id" {
  description = "Registry ID. Used by docker login; it is an account identifier, so it belongs in state and CI variables, never in a committed artefact."
  value       = values(aws_ecr_repository.this)[0].registry_id
  sensitive   = true
}
