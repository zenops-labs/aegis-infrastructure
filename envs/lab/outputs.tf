# What an operator needs after an apply.
#
# No secret appears here: the cluster CA is marked sensitive, and nothing else
# would be safe to paste into a ticket.

output "configure_kubectl" {
  description = "The one command that points kubectl at this cluster."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.cluster.cluster_name}"
}

output "cluster_name" {
  value = module.cluster.cluster_name
}

output "cluster_endpoint" {
  value = module.cluster.cluster_endpoint
}

output "region" {
  value = var.region
}

output "ecr_repository_urls" {
  description = "Registry URL per service, for the image push step."
  value       = module.ecr.repository_urls
}

output "oidc_provider_arn" {
  description = "Needed to create IRSA roles for cluster add-ons."
  value       = module.cluster.oidc_provider_arn
}

output "load_balancer_controller_role_arn" {
  description = "Role for the AWS Load Balancer Controller, bound through Pod Identity to kube-system/aws-load-balancer-controller. Null when enable_load_balancer_controller is false."
  value       = module.cluster.load_balancer_controller_role_arn
}

output "vpc_id" {
  value = module.network.vpc_id
}

# The teardown order, printed so nobody has to remember it.
output "teardown_order" {
  description = "Delete in this order to avoid orphans and to stop the bill first."
  value = [
    "1. Delete the Kubernetes workloads: kubectl delete -k aegis-gitops/overlays/<env>",
    "2. Delete any LoadBalancer Services, or their ELBs survive the cluster",
    "   (with enable_load_balancer_controller = false no ELB can be created at all)",
    "3. tofu destroy in envs/${var.env} (node group, control plane, VPC)",
    "4. Confirm the ECR repositories are gone; images cost money while they exist",
    "5. tofu destroy in bootstrap/ only when no other environment uses that state bucket",
    "6. Check the Billing console for the region: the NAT gateway and its elastic",
    "   IP are the usual survivors, and both keep billing every hour",
  ]
}

output "node_group_name" {
  description = "Managed node group name, for a rollout check that does not hardcode the generated suffix."
  value       = module.cluster.node_group_name
}

output "vpc_cni_addon_version" {
  description = "VPC CNI add-on build. Empty when enable_network_policy is false."
  value       = module.cluster.vpc_cni_addon_version
}
