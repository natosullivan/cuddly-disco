variable "cluster_name" {
  description = "Name of the Kind cluster"
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version for the cluster nodes (e.g., v1.37.0)"
  type        = string
  default     = "v1.37.0"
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

variable "wait_for_ready" {
  description = "Wait for the cluster to be ready before completing"
  type        = bool
  default     = true
}

variable "cluster_provider" {
  description = "How to run the cluster: kind (kubeadm) or k3d (k3s)"
  type        = string
  default     = "k3d"

  validation {
    condition     = contains(["kind", "k3d"], var.cluster_provider)
    error_message = "cluster_provider must be \"kind\" or \"k3d\"."
  }
}

variable "k3s_image" {
  description = "k3s image for k3d clusters. Keep the minor version in step with kubernetes_version (k3s tags trail kindest/node tags differently)."
  type        = string
  default     = "rancher/k3s:v1.37.3-k3s1"
}

variable "docker_network" {
  description = "Docker network shared by all k3d clusters, so the mgmt cluster can reach the others by container name (Kind always uses the \"kind\" network)"
  type        = string
  default     = "cuddly-lab"
}
