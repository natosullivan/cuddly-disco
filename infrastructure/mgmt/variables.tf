variable "cluster_name" {
  description = "Cluster name (also its kubeconfig context and ArgoCD cluster name)"
  type        = string
  default     = "mgmt"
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
      container_port = 30080
      host_port      = 30082
      protocol       = "TCP"
    }
  ]
}

variable "honeycomb_api_key_dev" {
  description = "Honeycomb ingest key for the dev environment. Set with TF_VAR_honeycomb_api_key_dev. If empty, the secret isn't created and kept traces wait in Kafka."
  type        = string
  default     = ""
  sensitive   = true
}

variable "honeycomb_api_key_prod" {
  description = "Honeycomb ingest key for the prod environment. Set with TF_VAR_honeycomb_api_key_prod. If empty, the secret isn't created and kept traces wait in Kafka."
  type        = string
  default     = ""
  sensitive   = true
}
