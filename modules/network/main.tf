locals {
  # All resources go through one tag set, defined once so a resource cannot be
  # forgotten and so `tags` cannot silently replace the mandatory four.
  tags = merge(
    {
      project = var.project
      owner   = var.owner
      env     = var.env
      expiry  = var.expiry
    },
    var.tags,
  )

  az_count = length(var.availability_zones)
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-vpc" })
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-igw" })
}

# Flow logs are the only record of traffic the security groups allowed or
# denied -- an incident asked "did anything reach the database port" cannot be
# answered from CloudTrail, which records API calls, not packets.
#
# Always created, with no toggle: a flag that defaults to off is a flag nobody
# turns on, and this is one of the cheapest resources in the stack. REJECT-only
# rather than ALL keeps the delivery cost bounded while capturing exactly the
# traffic a security review asks about.
resource "aws_cloudwatch_log_group" "flow" {
  name = "/aws/vpc/${var.env}-${var.project}-flow"
  # Matches the control-plane log group in envs/lab: bounded, reviewed.
  retention_in_days = var.flow_log_retention_days
  # Encrypted with the caller's key, the same one the EKS log group uses. Flow
  # logs carry source and destination IPs and ports, which is exactly the
  # metadata a compromised account would want. Optional because a caller that
  # has no key should still be able to use this module; envs/lab passes one.
  kms_key_id = var.kms_key_arn

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-flow" })
}

resource "aws_iam_role" "flow" {
  name = "${var.env}-${var.project}-flow-logs"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
    }]
  })

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-flow-logs" })
}

# Scoped to the one log group this module creates. The AWS-documented policy
# grants these actions on "*", which would let the flow-log delivery role
# write to any log group in the account.
resource "aws_iam_role_policy" "flow" {
  name = "write-flow-logs"
  role = aws_iam_role.flow.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogStream",
        "logs:DescribeLogStreams",
        "logs:PutLogEvents",
      ]
      Resource = "${aws_cloudwatch_log_group.flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "this" {
  vpc_id                   = aws_vpc.this.id
  traffic_type             = "REJECT"
  log_destination_type     = "cloud-watch-logs"
  log_destination          = aws_cloudwatch_log_group.flow.arn
  iam_role_arn             = aws_iam_role.flow.arn
  max_aggregation_interval = 60

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-flow" })
}

# --- public tier -----------------------------------------------------------

resource "aws_subnet" "public" {
  count = local.az_count

  vpc_id = aws_vpc.this.id
  # Public subnets carry load balancers and a NAT gateway, and neither needs
  # auto-assigned public IPs: a load balancer's nodes get theirs from its own
  # scheme, and a NAT gateway uses an elastic IP.
  #
  # It was `true`, which meant any instance later launched into this subnet
  # would receive a public IPv4 address silently -- a cost, and an exposure. The
  # justification in the old comment ("instances launched here must get a public
  # address") described a workload this design does not have: every node and the
  # database live in the private subnets.
  #
  # Found by `trivy config` (AWS-0164). Set explicitly rather than omitted so
  # the intent is visible in the diff.
  #
  # This tier exists for load balancers, which receive addresses through their
  # own ENIs and do not use this flag. Nothing in the stack launches an instance
  # here. Re-enable per subnet only when something launched here genuinely needs
  # an outbound address.
  cidr_block              = var.public_subnet_cidrs[count.index]
  availability_zone       = var.availability_zones[count.index]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name = "${var.env}-${var.project}-public-${var.availability_zones[count.index]}"
    tier = "public"

    # Discovery tags for the AWS Load Balancer Controller. Not decoration: with
    # them absent the controller cannot find a subnet and every Ingress fails
    # to reconcile with
    #
    #   couldn't auto-discover subnets: unable to resolve at least one subnet
    #   (0 match VPC and tags: [kubernetes.io/role/elb])
    #
    # which names the tag it wants but not where to put it. An internet-facing
    # ALB lives in the public subnets, so `elb` goes here; the private subnets
    # carry the internal variant.
    "kubernetes.io/role/elb"                          = "1"
    "kubernetes.io/cluster/${var.env}-${var.project}" = "shared"
  })
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-public", tier = "public" })
}

# The only route to the internet. 0.0.0.0/0 here is egress on a public tier,
# which is its purpose. Every 0.0.0.0/0 in this module is accounted for in
# README.md, and none of them is on a data port.
resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  count = local.az_count

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# --- private tier ----------------------------------------------------------

resource "aws_subnet" "private" {
  count = local.az_count

  vpc_id = aws_vpc.this.id
  # Nodes and the database live here and must not receive public addresses.
  cidr_block              = var.private_subnet_cidrs[count.index]
  availability_zone       = var.availability_zones[count.index]
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name = "${var.env}-${var.project}-private-${var.availability_zones[count.index]}"
    tier = "private"

    # `internal-elb`, not `elb`. An internal load balancer is placed in private
    # subnets and discovered by this tag. Adding `elb` here too would make the
    # controller consider private subnets for an internet-facing Ingress, which
    # fails because they have no route to the internet gateway.
    "kubernetes.io/role/internal-elb"                 = "1"
    "kubernetes.io/cluster/${var.env}-${var.project}" = "shared"
  })
}

# One route table per AZ for the private tier. A single shared table is correct
# today and wrong the moment a NAT gateway is added per AZ, because an AZ-local
# route must not be reachable from another AZ's subnet. The split costs nothing
# now and avoids a recreate later.
resource "aws_route_table" "private" {
  count = local.az_count

  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${var.env}-${var.project}-private-${var.availability_zones[count.index]}"
    tier = "private"
  })
}

resource "aws_route_table_association" "private" {
  count = local.az_count

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# One NAT gateway in the FIRST public subnet, shared by every private route
# table. Nodes run in the private subnets and have no route to the internet any
# other way, so without this an apply produces a cluster whose every pod fails
# with ImagePullBackOff: the nodes cannot reach ECR for an image, STS for the
# node role credentials, or the cluster's OIDC issuer for the discovery document.
#
# Exactly one because it is the largest recurring network cost in the stack
# (~$0.048/h plus $0.005/h for its public IPv4, about $1.27/day) and the approved
# ceiling is USD 15.00 over a 2-day window. One gateway per AZ would multiply
# that by the AZ count and buy nothing a two-day lab can measure.
#
# The trade-off is deliberate and has two halves:
#   - the gateway is a single failure domain. If its AZ degrades, private subnets
#     in every AZ lose egress, not just its own.
#   - nodes in the OTHER AZ egress through it across an AZ boundary, so their
#     data is billed at the cross-AZ inter-AZ rate on top of NAT processing.
#
# Restoring per-AZ gateways is additive: add an aws_eip and an aws_nat_gateway per
# AZ, then set nat_gateway_id = aws_nat_gateway.this[count.index].id in the route
# below. The per-AZ private route tables already exist for it.
resource "aws_eip" "nat" {
  # State the domain, do not rely on the default: an EC2-Classic address is no
  # longer creatable here, but an unset attribute reads to the next reviewer as
  # though the value were undecided.
  domain = "vpc"

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-nat" })
}

resource "aws_nat_gateway" "this" {
  # The public subnet objects directly rather than an output index, so OpenTofu
  # derives the dependency from the reference instead of a depends_on that a
  # later edit could drop.
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id

  # The gateway is placed in a public subnet, and a public subnet is public only
  # through its route to the internet gateway. Creating the route first means an
  # apply cannot leave a gateway that exists but cannot reach AWS, which would
  # surface later as an image pull timeout with no error naming the cause.
  depends_on = [aws_internet_gateway.this]

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-nat" })
}

# One default route per private route table, all through the same gateway. This
# is egress on the private tier -- the pods' route to ECR, STS and telemetry --
# and not a path inbound to anything: no security-group ingress rule, and no
# database rule, refers to it.
#
# It carries no tags because `aws_route` has no tags argument in this provider
# version. That is the one resource here the mandatory four cannot reach, so the
# residual scan should find the gateway it points at instead of the route.
resource "aws_route" "private_nat" {
  count = local.az_count

  route_table_id         = aws_route_table.private[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this.id
}

# --- security groups -------------------------------------------------------

resource "aws_security_group" "nodes" {
  name        = "${var.env}-${var.project}-nodes"
  description = "EKS worker nodes: explicit egress, ingress from the cluster group"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-nodes" })
}

resource "aws_security_group" "database" {
  name        = "${var.env}-${var.project}-database"
  description = "PostgreSQL: accepts 5432 from the node security group only"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, { Name = "${var.env}-${var.project}-database" })
}

# 5432 from the node security group, not from the VPC CIDR and never from
# 0.0.0.0/0. A CIDR rule over the whole VPC reads narrower than it is: every
# future subnet, including a public one, would reach the database.
#
# No rule is created for a public tier because none exists yet. When an
# application load balancer is added in ADR-0006, its group must be referenced
# here explicitly rather than the rule being widened to a CIDR.
#
# IPv6 has no rule at all, deliberately: the VPC is IPv4-only until something
# needs otherwise, and an unspecified rule would open it.
resource "aws_vpc_security_group_ingress_rule" "database_from_nodes" {
  security_group_id            = aws_security_group.database.id
  description                  = "PostgreSQL from the node security group"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.nodes.id
}

# Egress is explicit rather than left to a default allow-all, because an
# invisible default survives review by being absent from the diff.
resource "aws_vpc_security_group_egress_rule" "nodes_all" {
  security_group_id = aws_security_group.nodes.id
  description       = "node egress for image pulls, telemetry and the control plane"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# The database group has no egress rule on purpose: the database initiates no
# connections. AWS denies everything not allowed, so omitting the rule denies
# egress, which is the intent.
