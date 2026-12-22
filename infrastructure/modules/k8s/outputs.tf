output "kubeconfig" {
  description = "Raw kubeconfig file content for the cluster"
  value       = data.local_sensitive_file.k3d_kubeconfig.content
  sensitive   = true
}

output "kubeconfig_path" {
  description = "Path to the kubeconfig file"
  value       = local.kubeconfig_path
  # Consumers (e.g. kubectl local-exec) need the file to exist, not just the path
  depends_on = [null_resource.k3d_cluster]
}

output "cluster_name" {
  description = "Name of the cluster (also its kubeconfig context and ArgoCD cluster name)"
  value       = var.cluster_name
}

output "cluster_endpoint" {
  description = "Kubernetes API server endpoint (from the host)"
  value       = nonsensitive(local.k3d_cluster.server)
}

output "cluster_endpoint_internal" {
  description = "Kubernetes API server endpoint on the shared Docker network (used by the mgmt ArgoCD)"
  value       = "https://k3d-${var.cluster_name}-server-0:6443"
}

output "client_certificate" {
  description = "Client certificate for cluster authentication (PEM)"
  value       = base64decode(local.k3d_user["client-certificate-data"])
  sensitive   = true
}

output "client_key" {
  description = "Client key for cluster authentication (PEM)"
  value       = base64decode(local.k3d_user["client-key-data"])
  sensitive   = true
}

output "cluster_ca_certificate" {
  description = "Cluster CA certificate (PEM)"
  value       = base64decode(local.k3d_cluster["certificate-authority-data"])
  sensitive   = true
}
