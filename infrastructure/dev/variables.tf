variable "cluster_name" {
  description = "Cluster name (also its kubeconfig context and ArgoCD cluster name)"
  type        = string
  default     = "dev"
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
