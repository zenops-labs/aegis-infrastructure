# Applies the real modules/network module against the AWS Emulator.
#
# ADR-0002 Layer 2. A successful apply here shows that the provider schema
# accepts these arguments, that the resources are in a workable dependency
# order, and that the emulator's EC2 surface persists what was created. It does
# not show that a packet routes, that a node exists, that IAM authorises, or
# that any security control works. Never describe a result here as a working
# network.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
  }
}

provider "aws" {
  region = var.region

  # The emulator serves HTTPS on loopback with its own self-signed CA, so the
  # endpoint and the CA bundle are set together: without the endpoint the
  # provider would call real AWS, and without the CA every call fails
  # verification.
  endpoints {
    ec2 = var.endpoint_url
    sts = var.endpoint_url
    iam = var.endpoint_url
    s3  = var.endpoint_url
  }

  # Credentials arrive from the environment, never from this configuration.
  # They are the emulator's per-run throwaway keys and are not committed.
  # Region and credential validation are skipped because the emulator does not
  # implement the metadata/region endpoints the provider checks against.
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_region_validation      = true
  skip_requesting_account_id  = true

  # One certificate serves every service, so the provider's per-service
  # hostname expectations do not apply, and S3 must be path-style.
  s3_use_path_style = true

  default_tags {
    tags = local.mandatory_tags
  }
}

locals {
  mandatory_tags = {
    project = var.project
    owner   = var.owner
    env     = var.env
    expiry  = var.expiry
  }
}

module "network" {
  source = "../modules/network"

  project              = var.project
  owner                = var.owner
  env                  = var.env
  expiry               = var.expiry
  availability_zones   = ["${var.region}a", "${var.region}b"]
  public_subnet_cidrs  = ["10.20.0.0/20", "10.20.16.0/20"]
  private_subnet_cidrs = ["10.20.32.0/20", "10.20.48.0/20"]
}
