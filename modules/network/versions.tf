# Network module: VPC, public and private subnets across two AZs, an internet
# gateway, per-tier route tables and associations, and scoped security groups.
#
# This is real cloud code, not an emulator shim. `local/` applies this same
# module against the AWS Emulator (ADR-0002 Layer 2), which shows that the
# provider schema and dependency order are right and nothing more: it runs no
# node and routes no packet.
#
# Teardown order, for a reader running `tofu destroy` under time pressure:
# OpenTofu resolves it from the references below. Security group rules are
# removed before the groups, route table associations before the route tables,
# and the internet gateway detaches before it is deleted. Nothing here needs a
# manual pre-destroy step because nothing here creates a load balancer or a
# volume.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # Pessimistic constraint: accept patch releases, never a new minor. A
      # provider minor has changed argument semantics before; the exact version
      # is recorded in aegis-project/docs/research/SOURCES.md.
      version = "~> 6.74"
    }
  }
}
