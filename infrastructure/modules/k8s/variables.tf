variable "cluster_name" {
  description = "Cluster name: dev, prod, mgmt or localdev. Also the kubeconfig context and, for dev and prod, the name mgmt's ArgoCD registers them under"
  type        = string
}

variable "num_worker_nodes" {
  description = "Number of worker nodes in the cluster (0 means control-plane only)"
  type        = number
  default     = 0

  validation {
    condition     = var.num_worker_nodes >= 0 && var.num_worker_nodes <= 10
    error_message = "Number of worker nodes must be between 0 and 10."
  }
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
    }
  ]
}

variable "k3s_image" {
  description = "k3s image for k3d clusters. Sets the Kubernetes version."
  type        = string
  default     = "rancher/k3s:v1.37.3-k3s1"
}

variable "docker_network" {
  description = "Docker network shared by all k3d clusters, so the mgmt cluster can reach the others by container name"
  type        = string
  default     = "cuddly-lab"
}
