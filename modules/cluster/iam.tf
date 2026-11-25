# IAM roles for EKS. Three roles, least privilege, each with a documented
# purpose. The workload identity decision (Pod Identity vs IRSA) is ADR-0011 and
# lives in aegis-project; this module creates the OIDC provider it depends on.

# ------------------------------------------------------------------ cluster role
resource "aws_iam_role" "cluster" {
  name        = "${local.cluster_name}-cluster"
  description = "EKS control plane. This role creates and manages node-shared resources."

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = merge(local.tags, { Name = "${local.cluster_name}-cluster" })
}

resource "aws_iam_role_policy_attachment" "cluster_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ------------------------------------------------------------- node group role
# The three managed policies EKS requires on a node role. Newer AWS-managed
# policies were deprecated because the node role no longer needs everything they
# granted; these three are the documented minimum for a self-managed or managed
# node group that pulls images and registers itself.
resource "aws_iam_role" "node" {
  name        = "${local.cluster_name}-node"
  description = "EKS managed node group nodes. No node here has SSH access."

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = merge(local.tags, { Name = "${local.cluster_name}-node" })
}

resource "aws_iam_role_policy_attachment" "node_worker" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_cni" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "node_registry" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}
