variable "cluster_name" {
  description = "Name of the Kind cluster"
  type        = string
  default     = "kind-dev"
}

variable "kubernetes_version" {
  description = "Kubernetes version for the cluster nodes"
  type        = string
  default     = "v1.37.0"
}

variable "num_worker_nodes" {
  description = "Number of worker nodes in the cluster"
  type        = number
  default     = 0
}

variable "extra_port_mappings" {
  description = "Extra port mappings to expose services from the cluster to the host"
  type = list(object({
    container_port = number
    host_port      = number
    protocol       = optional(string, "TCP")
  }))
  default = [
    {
      container_port = 30001
      host_port      = 3000
      protocol       = "TCP"
    }
  ]
}

variable "cluster_provider" {
  description = "Cluster provider: kind or k3d (set TF_VAR_cluster_provider or use deploy-clusters.sh --provider)"
  type        = string
  default     = "k3d"
}

variable "github_token" {
  description = <<-EOT
    GitHub token used by dev's ArgoCD to poll for PRs labelled for branch
    deployments (read-only access to the repo's pull requests is enough).
    Set with TF_VAR_github_token. If empty, the secret isn't created: the main
    apps still deploy, but branch deployments won't be generated.
  EOT
  type        = string
  default     = ""
  sensitive   = true
}
