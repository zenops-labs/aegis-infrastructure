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

# ------------------------------------------------------------ node launch template
#
# The node group had NO launch template, so the IMDS posture was whatever EKS
# chose. It chose correctly -- `HttpTokens: required`, hop limit 1 -- but that is
# an EKS default, not a decision this repository makes. A default can change, and
# nothing in the IaC would have shown the change in a diff.
#
# Codified explicitly so the posture is reviewable and drift is detectable:
#
#   http_tokens = "required"          IMDSv2 only; a v1 request is refused.
#   hop_limit   = 1                   Only the node itself (hostNetwork) reaches
#                                     IMDS. A pod cannot, which removes the
#                                     credential-theft path that IMDSv1 leaves open.
#
# `aws-node` runs with hostNetwork, so one hop is enough for the CNI to read the
# instance role. Pod Identity, not IMDS, supplies the load balancer controller,
# so no workload needs a second hop.
#
# No key_name and no user_data: there is no bastion and no SSH. `kubectl debug`
# covers the case that would tempt someone to add one.
resource "aws_launch_template" "nodes" {
  # name_prefix, not name. A launch template is immutable: changing it produces a
  # new version, and replacing the node group requires a template that can exist
  # twice at once. A fixed name would collide during create_before_destroy.
  name_prefix = "${local.cluster_name}-nodes-"

  description = "EKS ${local.cluster_name} nodes: IMDSv2 enforced, hop limit 1, no SSH."

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  # NO vpc_security_group_ids, and this is a measured decision rather than an
  # omission.
  #
  # The first version of this template attached the network module's
  # `lab-aegis-nodes` group. That group has an explicit egress rule and NO
  # ingress rules at all -- the module creates the group with the description
  # "ingress from the cluster group" but nothing ever creates those rules. The
  # result was a node group that never became ACTIVE: EKS launched three
  # instances, none of them authenticated, and EKS replaced them twice.
  #
  # The mechanism is the private API endpoint. `endpoint_private_access = true`
  # and `public_access_cidrs` permits only the operator's address, so a node
  # reaches the API through the VPC ENIs, which carry the EKS-managed cluster
  # security group. That group allows ingress from itself and from the ALB
  # group, and from nothing else -- so a node in a different group cannot open a
  # connection to :443 and cannot register.
  #
  # Omitting the field makes EKS attach the cluster security group, which is
  # exactly what a node group without a launch template gets and what the
  # cluster was proven to run with for hours. Attaching the unused node group as
  # well would only re-open the "which group is authoritative" question without
  # adding a rule.
  #
  # The dead node security group is a real defect in modules/network; it is
  # recorded rather than fixed here, because fixing it means deciding the full
  # node ingress set (pods, ALB target groups, node-to-node) in the same change
  # as the IMDS hardening, which would make a failure ambiguous.

  tag_specifications {
    resource_type = "instance"
    tags          = merge(local.tags, { Name = "${local.cluster_name}-node" })
  }

  tag_specifications {
    resource_type = "volume"
    tags          = merge(local.tags, { Name = "${local.cluster_name}-node" })
  }

  tags = merge(local.tags, { Name = "${local.cluster_name}-nodes" })
}

resource "aws_eks_node_group" "default" {
  cluster_name = aws_eks_cluster.this.name

  # A PREFIX, not a fixed name, for one operational reason: adding a launch
  # template to an existing managed node group is not an in-place change, it is a
  # replacement. With a fixed name and create_before_destroy, OpenTofu would try
  # to create the replacement first, collide on the name, and fail -- leaving the
  # cluster in a half-applied state. A prefix lets the replacement coexist with
  # the old group, which then drains and disappears once the new nodes are Ready.
  node_group_name_prefix = "${local.cluster_name}-default-"

  node_role_arn  = aws_iam_role.node.arn
  subnet_ids     = var.private_subnet_ids
  instance_types = var.node_instance_types
  capacity_type  = var.node_capacity_type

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

  # The launch template is the whole point of this block: IMDSv2 is a node
  # property, so it belongs on the node group rather than in a document.
  #
  # `latest_version` rather than a pinned version number: the template is
  # immutable and every change creates a new version, so pinning would mean the
  # node group silently ignored the next hardening edit. Pointing at the latest
  # version makes such an edit a node-group update that EKS rolls, which is the
  # behaviour a reviewer expects from the diff.
  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  update_config {
    # Rolling, one node at a time, so a small cluster keeps serving during an
    # upgrade. max_unavailable = 1 with a min_size of at least 2 leaves one node
    # serving throughout. Setting it to 0 would block the update entirely on a
    # two-node group, which looks safe and is not.
    max_unavailable = 1
  }

  # Remote access is deliberately absent even though a launch template now
  # exists. There is no bastion and no SSH key: a node that accepts a shell over
  # the network is a credential surface this lab does not need, and
  # `kubectl debug node/...` covers the same case through the API, where it is
  # subject to RBAC and audited.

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

# ----------------------------------------------------------------- VPC CNI
#
# The cluster's CNI was SELF-MANAGED -- installed by EKS bootstrap, owned by
# nobody in this repository, and running with `--enable-network-policy=false`.
# The consequence was measured, not assumed: with NetworkPolicy objects applied
# in every namespace, `dev -> staging:50051` was still reachable, because no
# component was enforcing them. The policies were documentation.
#
# Adopting the add-on here does two things at once:
#
#   1. Ownership: the CNI becomes a managed resource in this root, so its version
#      and configuration are reviewed in a diff instead of drifting silently.
#   2. Enforcement: `enableNetworkPolicy: "true"` starts the
#      aws-network-policy-agent container inside aws-node, which is the component
#      that programs the node's eBPF maps from NetworkPolicy objects.
#
# The version is PINNED to the build already running rather than left to the
# cluster-version default. Adopting a self-managed CNI is already a sensitive
# operation; letting the adoption also change the CNI version would make a
# failure ambiguous -- was it the config, or the version, or the adoption? Pinning
# keeps this change to exactly one variable.
#
# resolve_conflicts_on_create = OVERWRITE is required for adoption: the DaemonSet
# already exists, and PRESERVE would leave the self-managed pod spec (including
# `--enable-network-policy=false`) in place while reporting the add-on active --
# a state that looks healthy and enforces nothing.
resource "aws_eks_addon" "vpc_cni" {
  count = var.enable_network_policy ? 1 : 0

  cluster_name  = aws_eks_cluster.this.name
  addon_name    = "vpc-cni"
  addon_version = var.vpc_cni_addon_version

  configuration_values = jsonencode({
    enableNetworkPolicy = "true"
  })

  resolve_conflicts_on_create = "OVERWRITE"
  # OVERWRITE on update too, for the same reason in the other direction: a
  # `configuration_values` change that the add-on preserved instead of applied
  # would be a diff that changed nothing.
  resolve_conflicts_on_update = "OVERWRITE"

  tags = merge(local.tags, { Name = "${local.cluster_name}-vpc-cni" })

  # The add-on's DaemonSet needs nodes to schedule onto; adopting an existing
  # self-managed CNI does too, because it rewrites the running pod spec.
  depends_on = [aws_eks_node_group.default]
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
