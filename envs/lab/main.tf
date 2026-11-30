# Root: the whole AWS stack for one environment.
#
# ## Why this exists
#
# The modules under `modules/` were written separately and nothing composed them.
# Three consequences, all invisible until an apply is attempted:
#
#   1. `modules/cluster` and `modules/ecr` both require a `kms_key_arn` that no
#      module creates, so neither could be called at all.
#   2. `modules/cluster` requires a `cluster_security_group_id` that
#      `modules/network` does not export -- it exports a map of role SGs.
#   3. Nothing wired them in a dependency order, so a reader had to assemble the
#      call graph by hand and could get it wrong without knowing.
#
# This root fixes all three and is the only thing an operator applies.
#
# ## State is deliberately separate
#
# Following the repository rule that a state root must match a lifecycle:
#   bootstrap/  the state bucket        (created once, deleted last)
#   envs/<env>/ this stack              (created per environment, deleted often)
# A single root for both would mean the state bucket can never be destroyed
# without losing the state that describes it.
#
# ## Ordering, for a reader running destroy under time pressure
#
# OpenTofu derives it from the references below: ECR goes last in destroy because
# nothing depends on it, then the node group before the control plane, then the
# VPC last. The KMS key goes after everything that encrypts with it. Nothing
# here needs a manual pre-destroy step, which is the point -- the teardown plan
# exists so this ordering is never improvised.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
  }

  # A local backend is the default so this can be planned without any AWS
  # resource existing. The S3 backend block in bootstrap/ is what a real
  # environment uses; comment it in and out rather than having two roots.
  backend "local" {}
}

provider "aws" {
  region = var.region

  # Every resource carries the project tags. Setting them at the provider level as
  # well as per-module means a resource added by a future module is tagged by
  # default rather than by remembering to.
  default_tags {
    tags = {
      project = var.project
      owner   = var.owner
      env     = var.env
      expiry  = var.expiry
      managed = "opentofu"
    }
  }
}

# ------------------------------------------------------------------ the KMS key
#
# One customer-managed key for everything that needs encryption at rest: EKS
# secrets envelope encryption, ECR image layers, and the CloudWatch log group.
#
# One key rather than three because the alternative is three keys nobody rotates
# and a key policy per key to review. Access is granted through the key policy
# below, which is the security boundary that matters -- not the number of keys.
resource "aws_kms_key" "main" {
  description             = "${var.env}-${var.project} at-rest encryption"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountAdmin"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        # The services that encrypt with this key act as themselves, not as the
        # human who ran tofu. Without this the first apply fails on EKS secret
        # encryption with a KMS permission error that names no principal.
        Sid    = "AllowAwsServices"
        Effect = "Allow"
        Principal = {
          Service = [
            "eks.amazonaws.com",
            "logs.${var.region}.amazonaws.com",
            "ecr.amazonaws.com",
          ]
        }
        Action = [
          "kms:Decrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey",
          "kms:Encrypt",
          "kms:ReEncrypt*",
          "kms:CreateGrant",
        ]
        Resource = "*"
      },
    ]
  })

  tags = { Name = "${var.env}-${var.project}" }
}

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------- network
module "network" {
  source = "../../modules/network"

  project = var.project
  owner   = var.owner
  env     = var.env
  expiry  = var.expiry

  vpc_cidr             = var.vpc_cidr
  availability_zones   = var.availability_zones
  public_subnet_cidrs  = var.public_subnet_cidrs
  private_subnet_cidrs = var.private_subnet_cidrs

  flow_log_retention_days = var.flow_log_retention_days

  # The network module creates the VPC and the flow-log group, but the key
  # belongs to the root: one key for everything that encrypts at rest, so
  # rotation and the key policy are reviewed in one place.
  kms_key_arn = aws_kms_key.main.arn
}

# ------------------------------------------------------------------ cluster
module "cluster" {
  source = "../../modules/cluster"

  project = var.project
  owner   = var.owner
  env     = var.env
  expiry  = var.expiry

  kubernetes_version        = var.kubernetes_version
  private_subnet_ids        = module.network.private_subnet_ids
  cluster_security_group_id = module.network.security_group_ids.nodes
  kms_key_arn               = aws_kms_key.main.arn
  node_instance_types       = var.node_instance_types
  node_capacity_type        = var.node_capacity_type
  node_desired_size         = var.node_desired_size
  node_min_size             = var.node_min_size
  node_max_size             = var.node_max_size
  endpoint_public_access    = var.endpoint_public_access
  public_access_cidrs       = var.public_access_cidrs
}

# ------------------------------------------------------------------------ ECR
module "ecr" {
  source = "../../modules/ecr"

  project = var.project
  owner   = var.owner
  env     = var.env
  expiry  = var.expiry

  kms_key_arn      = aws_kms_key.main.arn
  repository_names = var.repository_names
}

# ------------------------------------------------------------ control-plane logs
#
# EKS creates the log group itself when logging is enabled, but with no retention
# -- which means logs are kept forever, which is a bill that grows silently. This
# manages the group explicitly so retention is a reviewed number.
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${module.cluster.cluster_name}/cluster"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.main.arn
}
