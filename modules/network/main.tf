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
  # Found by `trivy config` (AWS-0164). Set explicitly rather than omitted so the
  # intent is visible in the diff.
  map_public_ip_on_launch = false
  cidr_block              = var.public_subnet_cidrs[count.index]
  availability_zone       = var.availability_zones[count.index]

  tags = merge(local.tags, {
    Name = "${var.env}-${var.project}-public-${var.availability_zones[count.index]}"
    tier = "public"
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

# There is deliberately no NAT gateway and no route to one. A NAT gateway is
# the largest recurring network cost, and the emulator layer cannot forward a
# packet so it could not be exercised there either. Adding it is a separate,
# cost-approved change and is additive to the route tables above.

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
