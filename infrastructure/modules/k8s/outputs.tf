output "kubeconfig" {
  description = "Raw kubeconfig file content for the cluster"
  value       = local.out.kubeconfig
  sensitive   = true
}

output "kubeconfig_path" {
  description = "Path to the kubeconfig file"
  value       = local.kubeconfig_path
  # Consumers (e.g. kubectl local-exec) need the file to exist, not just the path
  depends_on = [local_file.kubeconfig, null_resource.k3d_cluster]
}

output "cluster_name" {
  description = "Name of the created cluster"
  value       = var.cluster_name
}

output "cluster_provider" {
  description = "Cluster provider used (kind or k3d)"
  value       = var.cluster_provider
}

output "cluster_endpoint" {
  description = "Kubernetes API server endpoint (from the host)"
  value       = local.endpoint
}

output "cluster_endpoint_internal" {
  description = "Kubernetes API server endpoint on the shared Docker network (used by the mgmt ArgoCD)"
  value       = local.endpoint_internal
}

output "client_certificate" {
  description = "Client certificate for cluster authentication (PEM)"
  value       = local.out.client_certificate
  sensitive   = true
}

output "client_key" {
  description = "Client key for cluster authentication (PEM)"
  value       = local.out.client_key
  sensitive   = true
}

output "cluster_ca_certificate" {
  description = "Cluster CA certificate (PEM)"
  value       = local.out.cluster_ca_certificate
  sensitive   = true
}
