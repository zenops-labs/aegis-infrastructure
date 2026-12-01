# ECR module: one repository per service, immutable tags, scan on push.
#
# `image_tag_mutability = "IMMUTABLE"` is the control that makes a digest
# meaningful. With MUTABLE tags, `aegis-api:v42` can be republished with
# different bytes and every manifest pinning that tag silently runs different
# code. That is the same class of failure ADR-0003 exists to prevent for
# contracts, applied to images.
#
# `scan_on_push` asks ECR's basic scanner to run on every push. It finds
# known CVEs in OS packages; it is not a substitute for the CI scan, which runs
# `trivy` before the push and can block it. Both exist because the registry scan
# is after the fact and the CI scan is before.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
  }
}

locals {
  tags = {
    project = var.project
    owner   = var.owner
    env     = var.env
    expiry  = var.expiry
  }
}

resource "aws_ecr_repository" "this" {
  # One repository per (namespace, service). The namespace defaults to
  # `var.env`, which is the single-environment case, but the overlays in
  # aegis-gitops carry per-environment repository PATHS (`dev/aegis-api`,
  # `staging/aegis-api`) because a namespace is a Kubernetes fact, not an AWS
  # account boundary. Coupling the two meant the overlays referenced
  # repositories that this module would never create: `lab/aegis-api` existed
  # and `dev/aegis-api` did not, so an EKS deploy would fail to pull.
  #
  # Decoupling them is the fix, and it costs three extra repositories. An ECR
  # repository holds no data until something is pushed, so three empty ones
  # are free; the alternative was renaming the Kubernetes namespaces to match
  # an AWS naming accident, which would have been the tail wagging the dog.
  for_each = toset(flatten([
    for ns in var.namespaces : [
      for n in var.repository_names : "${ns}/${n}"
    ]
  ]))

  # for_each keys are the full path, so `name` is the key verbatim. Splitting it
  # back into parts here would be a second place for the two to disagree.
  name                 = each.key
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = var.kms_key_arn
  }

  tags = merge(local.tags, { Name = each.value })
}

# A lifecycle policy that keeps the last N images. Without it the registry
# grows forever and the storage bill grows with it, which is exactly the
# leaked-resource failure the teardown plan warns about.
resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this

  repository = each.value.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Expire untagged images after 14 days; any push that failed midway leaves one."
      selection = {
        tagStatus   = "untagged"
        countType   = "sinceImagePushed"
        countUnit   = "days"
        countNumber = 14
      }
      action = { type = "expire" }
    }]
  })
}
