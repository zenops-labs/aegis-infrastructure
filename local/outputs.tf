# Proxies the module outputs so an apply prints what was created. Identifiers
# only; the emulator has no secret to expose and none is read here.

output "vpc_id" {
  description = "Emulated VPC identifier."
  value       = module.network.vpc_id
}

output "public_subnet_ids" {
  description = "Emulated public subnet identifiers."
  value       = module.network.public_subnet_ids
}

output "private_subnet_ids" {
  description = "Emulated private subnet identifiers."
  value       = module.network.private_subnet_ids
}

output "internet_gateway_id" {
  description = "Emulated internet gateway identifier."
  value       = module.network.internet_gateway_id
}

output "private_route_table_ids" {
  description = "Emulated private route table identifiers."
  value       = module.network.private_route_table_ids
}

output "security_group_ids" {
  description = "Emulated security group identifiers by role."
  value       = module.network.security_group_ids
}
