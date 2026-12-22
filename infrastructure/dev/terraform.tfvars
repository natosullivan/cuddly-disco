# Development environment configuration
cluster_name     = "dev"
num_worker_nodes = 0

# Expose ArgoCD UI and frontend ports
extra_port_mappings = [
  {
    container_port = 30080 # ArgoCD UI NodePort
    host_port      = 30080
    protocol       = "TCP"
  },
  {
    container_port = 30001 # Frontend NodePort
    host_port      = 3000
    protocol       = "TCP"
  }
]
