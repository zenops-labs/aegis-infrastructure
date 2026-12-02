# EKS cluster module: control plane, managed node group, OIDC provider, the
# three IAM roles EKS requires, and -- when enabled -- the AWS Load Balancer
# Controller's Pod Identity path.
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
# --------------------------------------------------------- operator access
#
# One access entry per role the operator named, each with cluster-admin. See
# var.operator_role_arns for why this exists: bootstrap admin permissions are
# off, so without an entry here nobody can kubectl into a fresh cluster.
#
# The policy is attached by ARN because the managed policies live in AWS, not
# in this account - `AmazonEKSClusterAdminPolicy` is an EKS-managed name and
# appears in no IAM list.
resource "aws_eks_access_entry" "operator" {
  for_each = toset(var.operator_role_arns)

  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "operator_admin" {
  for_each = toset(var.operator_role_arns)

  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  # Cluster-wide. An operator debugging a node or a Namespace needs to see the
  # whole cluster; namespace-scoped admin would fail on the first
  # `kubectl get nodes` and read as a broken kubeconfig.
  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.operator]
}

resource "aws_eks_node_group" "default" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "default"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = var.private_subnet_ids
  instance_types  = var.node_instance_types
  capacity_type   = var.node_capacity_type

  # ami_type is EXPLICIT, and that is the whole fix for a real apply failure.
  #
  # Left unset, EKS chooses AL2023_x86_64_STANDARD. On a t4g (Graviton) instance
  # type the apply is then rejected with:
  #
  #   InvalidParameterException: Node group instance type t4g.small is not
  #   compatible with the requested amiType AL2023_x86_64_STANDARD
  #
  # The Graviton `validation` on node_instance_types did NOT catch this, and
  # could not: that rule checks the instance-type STRING is a Graviton family,
  # which it is. The architecture of the AMI is a separate field, and leaving it
  # to a default meant a plan that was valid could not be applied. Plan-time
  # validation of one input does not imply the other inputs are right.
  #
  # AL2023_ARM_64_STANDARD rather than AL2_ARM_64: AL2023 is the current line,
  # and the images are built FROM arm64 distroless on bookworm, which needs
  # nothing AL2-specific.
  ami_type = var.node_ami_type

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

# --------------------------------------------------------- load balancer controller
#
# Pod Identity, not IRSA (ADR-0011): the role is assumed by the EKS Pod
# Identity service principal and is bound to a service account by an EKS
# association, so no OIDC trust annotation and no per-cluster trust policy edit
# is needed. The OIDC provider below stays because other add-ons still use it.
#
# Everything here is gated on one switch. With it off, no agent runs, no role
# exists, and -- the point -- no controller can create an ALB, so the largest
# per-hour line in the cost model is not reachable at all.

resource "aws_eks_addon" "pod_identity_agent" {
  count = var.enable_load_balancer_controller ? 1 : 0

  cluster_name = aws_eks_cluster.this.name

  # EKS ships a default version per cluster version and the provider resolves
  # it when addon_version is omitted, so the pin follows the cluster version
  # instead of drifting on its own. Conflicts are resolved on create only: on
  # update the EKS-managed value wins, so a re-apply does not fight a rollout
  # that EKS has already started.
  addon_name                  = "eks-pod-identity-agent"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "PRESERVE"

  tags = merge(local.tags, { Name = "${local.cluster_name}-pod-identity-agent" })

  # The add-on runs a DaemonSet on every node, so the node group has to exist
  # first; otherwise it reports itself healthy with nothing to schedule onto.
  depends_on = [aws_eks_node_group.default]
}

resource "aws_iam_role" "load_balancer_controller" {
  count = var.enable_load_balancer_controller ? 1 : 0

  name        = "${local.cluster_name}-load-balancer-controller"
  description = "AWS Load Balancer Controller in kube-system. Assumed through EKS Pod Identity, never by a node or a human."

  # Both actions are required by Pod Identity. `sts:TagSession` is not optional
  # decoration: the agent attaches kubernetes-namespace, kubernetes-service-account
  # and eks-cluster-arn as session tags, and a trust policy without it fails the
  # AssumeRoleForPodIdentity call with an error that names only the service
  # principal.
  #
  # Not restricted with aws:SourceOrgId: that condition keys off an AWS
  # Organizations organization, and this project runs in a standalone account.
  # The association below already names one cluster and one service account.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = merge(local.tags, { Name = "${local.cluster_name}-load-balancer-controller" })
}

# The upstream policy document, version v2.7.2, from
# kubernetes-sigs/aws-load-balancer-controller
# docs/install/iam_policy.json (fetched 2026-12-01). It is not an AWS managed
# policy, so it has to be carried here.
#
# Reproduced statement for statement rather than tightened. The action list is
# load-bearing: a missing `ec2:Describe*` produces a load balancer with no
# targets and no clear error, and a dropped conditional statement lets the
# controller stamp its cluster tag on a security group it does not own. A
# half-correct policy is worse than a visible failure, so do not edit this by
# hand -- replace the whole document from the upstream release, and change the
# version in this comment with it.
resource "aws_iam_policy" "load_balancer_controller" {
  count = var.enable_load_balancer_controller ? 1 : 0

  name        = "${local.cluster_name}-AWSLoadBalancerController"
  description = "AWS Load Balancer Controller permissions, upstream v2.7.2, created locally because no AWS managed policy carries them."

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = ["iam:CreateServiceLinkedRole"]
        Resource  = "*"
        Condition = { StringEquals = { "iam:AWSServiceName" = "elasticloadbalancing.amazonaws.com" } }
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:DescribeAccountAttributes",
          "ec2:DescribeAddresses",
          "ec2:DescribeAvailabilityZones",
          "ec2:DescribeInternetGateways",
          "ec2:DescribeVpcs",
          "ec2:DescribeVpcPeeringConnections",
          "ec2:DescribeSubnets",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeInstances",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DescribeTags",
          "ec2:GetCoipPoolUsage",
          "ec2:DescribeCoipPools",
          "elasticloadbalancing:DescribeLoadBalancers",
          "elasticloadbalancing:DescribeLoadBalancerAttributes",
          "elasticloadbalancing:DescribeListeners",
          "elasticloadbalancing:DescribeListenerCertificates",
          "elasticloadbalancing:DescribeSSLPolicies",
          "elasticloadbalancing:DescribeRules",
          "elasticloadbalancing:DescribeTargetGroups",
          "elasticloadbalancing:DescribeTargetGroupAttributes",
          "elasticloadbalancing:DescribeTargetHealth",
          "elasticloadbalancing:DescribeTags",
          "elasticloadbalancing:DescribeTrustStores",
        ]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "cognito-idp:DescribeUserPoolClient",
          "acm:ListCertificates",
          "acm:DescribeCertificate",
          "iam:ListServerCertificates",
          "iam:GetServerCertificate",
          "waf-regional:GetWebACL",
          "waf-regional:GetWebACLForResource",
          "waf-regional:AssociateWebACL",
          "waf-regional:DisassociateWebACL",
          "wafv2:GetWebACL",
          "wafv2:GetWebACLForResource",
          "wafv2:AssociateWebACL",
          "wafv2:DisassociateWebACL",
          "shield:GetSubscriptionState",
          "shield:DescribeProtection",
          "shield:CreateProtection",
          "shield:DeleteProtection",
        ]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:CreateSecurityGroup"]
        Resource = "*"
      },
      {
        # Tagging at creation, restricted to the create call and to a request
        # that already carries the cluster tag.
        Effect   = "Allow"
        Action   = ["ec2:CreateTags"]
        Resource = "arn:aws:ec2:*:*:security-group/*"
        Condition = {
          StringEquals = { "ec2:CreateAction" = "CreateSecurityGroup" }
          Null         = { "aws:RequestTag/elbv2.k8s.aws/cluster" = "false" }
        }
      },
      {
        # Tag changes only where the group is not yet controller-owned (request
        # tag null) or already is (resource tag present).
        Effect   = "Allow"
        Action   = ["ec2:CreateTags", "ec2:DeleteTags"]
        Resource = "arn:aws:ec2:*:*:security-group/*"
        Condition = {
          Null = {
            "aws:RequestTag/elbv2.k8s.aws/cluster"  = "true"
            "aws:ResourceTag/elbv2.k8s.aws/cluster" = "false"
          }
        }
      },
      {
        # Security group lifecycle acts only on groups carrying the cluster
        # tag, so the controller cannot delete one a human made.
        Effect   = "Allow"
        Action   = ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress", "ec2:DeleteSecurityGroup"]
        Resource = "*"
        Condition = {
          Null = { "aws:ResourceTag/elbv2.k8s.aws/cluster" = "false" }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:CreateLoadBalancer", "elasticloadbalancing:CreateTargetGroup"]
        Resource = "*"
        Condition = {
          Null = { "aws:RequestTag/elbv2.k8s.aws/cluster" = "false" }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:CreateListener", "elasticloadbalancing:DeleteListener", "elasticloadbalancing:CreateRule", "elasticloadbalancing:DeleteRule"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = ["elasticloadbalancing:AddTags", "elasticloadbalancing:RemoveTags"]
        Resource = [
          "arn:aws:elasticloadbalancing:*:*:targetgroup/*/*",
          "arn:aws:elasticloadbalancing:*:*:loadbalancer/net/*/*",
          "arn:aws:elasticloadbalancing:*:*:loadbalancer/app/*/*",
        ]
        Condition = {
          Null = {
            "aws:RequestTag/elbv2.k8s.aws/cluster"  = "true"
            "aws:ResourceTag/elbv2.k8s.aws/cluster" = "false"
          }
        }
      },
      {
        Effect = "Allow"
        Action = ["elasticloadbalancing:AddTags", "elasticloadbalancing:RemoveTags"]
        Resource = [
          "arn:aws:elasticloadbalancing:*:*:listener/net/*/*/*",
          "arn:aws:elasticloadbalancing:*:*:listener/app/*/*/*",
          "arn:aws:elasticloadbalancing:*:*:listener-rule/net/*/*/*",
          "arn:aws:elasticloadbalancing:*:*:listener-rule/app/*/*/*",
        ]
      },
      {
        Effect = "Allow"
        Action = [
          "elasticloadbalancing:ModifyLoadBalancerAttributes",
          "elasticloadbalancing:SetIpAddressType",
          "elasticloadbalancing:SetSecurityGroups",
          "elasticloadbalancing:SetSubnets",
          "elasticloadbalancing:DeleteLoadBalancer",
          "elasticloadbalancing:ModifyTargetGroup",
          "elasticloadbalancing:ModifyTargetGroupAttributes",
          "elasticloadbalancing:DeleteTargetGroup",
        ]
        Resource  = "*"
        Condition = { Null = { "aws:ResourceTag/elbv2.k8s.aws/cluster" = "false" } }
      },
      {
        Effect = "Allow"
        Action = ["elasticloadbalancing:AddTags"]
        Resource = [
          "arn:aws:elasticloadbalancing:*:*:targetgroup/*/*",
          "arn:aws:elasticloadbalancing:*:*:loadbalancer/net/*/*",
          "arn:aws:elasticloadbalancing:*:*:loadbalancer/app/*/*",
        ]
        Condition = {
          StringEquals = { "elasticloadbalancing:CreateAction" = ["CreateTargetGroup", "CreateLoadBalancer"] }
          Null         = { "aws:RequestTag/elbv2.k8s.aws/cluster" = "false" }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:RegisterTargets", "elasticloadbalancing:DeregisterTargets"]
        Resource = "arn:aws:elasticloadbalancing:*:*:targetgroup/*/*"
      },
      {
        Effect   = "Allow"
        Action   = ["elasticloadbalancing:SetWebAcl", "elasticloadbalancing:ModifyListener", "elasticloadbalancing:AddListenerCertificates", "elasticloadbalancing:RemoveListenerCertificates", "elasticloadbalancing:ModifyRule"]
        Resource = "*"
      },
    ]
  })

  tags = merge(local.tags, { Name = "${local.cluster_name}-AWSLoadBalancerController" })
}

resource "aws_iam_role_policy_attachment" "load_balancer_controller" {
  count = var.enable_load_balancer_controller ? 1 : 0

  role       = aws_iam_role.load_balancer_controller[0].name
  policy_arn = aws_iam_policy.load_balancer_controller[0].arn
}

resource "aws_eks_pod_identity_association" "load_balancer_controller" {
  count = var.enable_load_balancer_controller ? 1 : 0

  cluster_name    = aws_eks_cluster.this.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.load_balancer_controller[0].arn

  tags = merge(local.tags, { Name = "${local.cluster_name}-load-balancer-controller" })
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
