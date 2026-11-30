# EKS cluster module: control plane, managed node group, OIDC provider and the
# three IAM roles EKS requires.
#
# This is real cloud code. It has never been planned against real AWS, because
# there is no account (Q-03) and no spend ceiling (Q-04). It has also not been
# planned against the emulator, because that build returns 403 on
# `eks:CreateCluster` (recorded in aegis-project/docs/research/EMULATOR_COVERAGE.md).
#
# So its status is deliberately precise: `tofu validate` passes, and nothing
# beyond validation has been proven. The AWS readiness document says the same
# thing. Do not describe a validated module as a working cluster.
#
# Teardown order matters here more than in the network module. Node groups must
# go before the control plane, and the control plane before its IAM roles,
# because a role still attached to a cluster cannot be deleted. OpenTofu derives
# this from the references below; nothing needs a manual pre-destroy step except
# the EKS-created security group, which AWS deletes with the cluster.

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.74"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
      # Only used to build the OIDC thumbprint for Pod Identity / IRSA trust.
    }
  }
}

locals {
  cluster_name = "${var.env}-${var.project}"

  tags = {
    project = var.project
    owner   = var.owner
    env     = var.env
    expiry  = var.expiry
  }
}

# --------------------------------------------------------------- control plane
resource "aws_eks_cluster" "this" {
  name     = local.cluster_name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids              = var.private_subnet_ids
    endpoint_private_access = true
    # Public access is off by default. Turning it on is a deliberate trade-off
    # for an operator outside the VPC, and it widens the attack surface on a
    # control plane whose only protection would then be IAM.
    #
    # The CIDR list is sent even when public access is off, rather than
    # collapsed to []. An empty list does not mean "nobody": AWS substitutes
    # 0.0.0.0/0 and stores it in state, so it reads as permissive to every
    # scanner and every future reader -- and it is exactly the value that
    # becomes live the moment someone flips the boolean. Keeping the real list
    # makes the worst case visible on the plan that would enable it.
    endpoint_public_access = var.endpoint_public_access
    public_access_cidrs    = var.public_access_cidrs
    security_group_ids     = [var.cluster_security_group_id]
  }

  # Audit logs are the evidence trail for "who changed what" on the control
  # plane. They cost money per GB, which is why the retention decision lives in
  # the log group rather than being unbounded here.
  enabled_cluster_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]

  # Envelope encryption of Kubernetes secrets with a customer-managed KMS key.
  # Without this, secrets sit in etcd encrypted only at the volume level.
  encryption_config {
    provider {
      key_arn = var.kms_key_arn
    }
    resources = ["secrets"]
  }

  access_config {
    # API_AND_CONFIG_MAP keeps the config-map path working while access entries
    # are the future. Pure CONFIG_MAP is deprecated; pure API removes a path
    # some tooling still needs.
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = false
  }

  tags = merge(local.tags, { Name = local.cluster_name })

  timeouts {
    # Destroy can take a long time when a node group is draining. Failing the
    # apply on timeout leaves a half-built cluster, which is worse than waiting.
    create = "45m"
    update = "60m"
    delete = "30m"
  }
}

# ------------------------------------------------------------------- node group
resource "aws_eks_node_group" "default" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "default"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = var.private_subnet_ids
  instance_types  = var.node_instance_types
  capacity_type   = var.node_capacity_type

  scaling_config {
    desired_size = var.node_desired_size
    min_size     = var.node_min_size
    max_size     = var.node_max_size
  }

  update_config {
    # Rolling, one node at a time, so a small cluster keeps serving during an
    # upgrade. max_unavailable = 1 with a min_size of at least 2 leaves one node
    # serving throughout. Setting it to 0 would block the update entirely on a
    # two-node group, which looks safe and is not.
    max_unavailable = 1
  }

  # The launch template and remote access are deliberately absent. A node
  # group without SSH is the default this project wants: there is no bastion,
  # and `kubectl debug` covers the case that would tempt someone to add one.

  tags = merge(local.tags, { Name = "${local.cluster_name}-default" })

  lifecycle {
    # Node groups are replaced, not patched in place. ignore_changes on the
    # AMI release version would silently freeze the nodes on an old image; the
    # explicit version field is what makes an upgrade a reviewable change.
    create_before_destroy = true
  }

  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy_attachment.node_registry,
  ]
}

# ------------------------------------------------------------------ OIDC provider
# Needed by Pod Identity and by IRSA. Created explicitly rather than looked up,
# because a data source that quietly returns nothing would make every
# service-account trust silently broken.
data "tls_certificate" "eks_oidc" {
  url = aws_eks_cluster.this.identity[0].oidc[0].issuer
}

resource "aws_iam_openid_connect_provider" "this" {
  url             = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.eks_oidc.certificates[0].sha1_fingerprint]

  tags = merge(local.tags, { Name = "${local.cluster_name}-oidc" })
}
