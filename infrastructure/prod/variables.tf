variable "cluster_name" {
  description = "Cluster name (also its kubeconfig context and ArgoCD cluster name)"
  type        = string
  default     = "prod"
}

variable "num_worker_nodes" {
  description = "Number of worker nodes in the cluster"
  type        = number
  default     = 2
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
      container_port = 30080
      host_port      = 30080
      protocol       = "TCP"
    },
    {
      container_port = 30001
      host_port      = 3000
      protocol       = "TCP"
    }
  ]
}
