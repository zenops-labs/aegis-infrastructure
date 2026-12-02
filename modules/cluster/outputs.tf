output "cluster_name" {
  description = "EKS cluster name."
  value       = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  description = "Kubernetes API endpoint. Not a secret, but it is a reachable address; do not put it in a public artefact."
  value       = aws_eks_cluster.this.endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64 CA bundle for the API server."
  value       = aws_eks_cluster.this.certificate_authority[0].data
  sensitive   = true
}

output "cluster_security_group_id" {
  description = "The security group EKS created for the control plane ENIs."
  value       = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
}

output "node_role_arn" {
  description = "The node group role. Workloads must not use this; it is for kubelet and CNI only."
  value       = aws_iam_role.node.arn
}

output "load_balancer_controller_role_arn" {
  description = "Role the AWS Load Balancer Controller assumes through Pod Identity. Null when enable_load_balancer_controller is false. Put it on the kube-system/aws-load-balancer-controller service account annotation only if the chart is switched to IRSA; with Pod Identity the association is the binding and no annotation is needed."
  value       = one(aws_iam_role.load_balancer_controller[*].arn)
}

output "oidc_provider_arn" {
  description = "OIDC provider ARN, used by Pod Identity and IRSA trust policies."
  value       = aws_iam_openid_connect_provider.this.arn
}

output "oidc_issuer_url" {
  description = "OIDC issuer URL, for constructing service-account trust conditions."
  value       = aws_eks_cluster.this.identity[0].oidc[0].issuer
}

output "cluster_version" {
  description = "The Kubernetes version actually running, which may differ from the requested one during an upgrade."
  value       = aws_eks_cluster.this.version
}

output "node_group_name" {
  description = "The managed node group name. A prefix is used, so the exact name includes a generated suffix and is read here rather than guessed in a script."
  value       = aws_eks_node_group.default.node_group_name
}

output "vpc_cni_addon_version" {
  description = "The VPC CNI add-on build actually installed. Null when policy enforcement is disabled and the add-on is not adopted."
  value       = one(aws_eks_addon.vpc_cni[*].addon_version)
}
