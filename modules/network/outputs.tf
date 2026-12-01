# Outputs carry identifiers only. No password, key, certificate or ARN-bearing
# secret leaves this module; anything secret belongs in Secrets Manager and is
# referenced by name at the point of use.

output "vpc_id" {
  description = "VPC identifier."
  value       = aws_vpc.this.id
}

output "vpc_cidr" {
  description = "VPC CIDR block, echoed for consumers that build peer or endpoint rules."
  value       = aws_vpc.this.cidr_block
}

output "public_subnet_ids" {
  description = "Public subnet identifiers, in availability_zones order."
  value       = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  description = "Private subnet identifiers, in availability_zones order."
  value       = aws_subnet.private[*].id
}

output "internet_gateway_id" {
  description = "Internet gateway identifier."
  value       = aws_internet_gateway.this.id
}

output "public_route_table_id" {
  description = "Public route table, which carries the 0.0.0.0/0 route to the internet gateway."
  value       = aws_route_table.public.id
}

output "private_route_table_ids" {
  description = "Private route tables, in availability_zones order. Each holds a 0.0.0.0/0 route to the shared NAT gateway."
  value       = aws_route_table.private[*].id
}

output "security_group_ids" {
  description = "Security groups by role, for the EKS and data modules."
  value = {
    nodes    = aws_security_group.nodes.id
    database = aws_security_group.database.id
  }
}
