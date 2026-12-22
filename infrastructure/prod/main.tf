module "k8s" {
  source = "../modules/k8s"

  cluster_name       = var.cluster_name
  cluster_provider   = var.cluster_provider
  kubernetes_version = var.kubernetes_version
  num_worker_nodes   = var.num_worker_nodes

  # Expose ArgoCD UI (30080 → host 30081) and Gateway API (30001 → host 3001); see terraform.tfvars
  extra_port_mappings = var.extra_port_mappings
}

module "argocd" {
  source = "../modules/argocd"

  # Depends on cluster being ready
  depends_on = [module.k8s]

  namespace           = "argocd"
  server_service_type = "NodePort"
  server_nodeport     = 30080
  enable_insecure     = false # TLS enabled for production
}

module "istio" {
  source = "../modules/istio"

  # Depends on cluster being ready
  depends_on = [module.k8s]

  kubeconfig_path  = module.k8s.kubeconfig_path
  namespace        = "istio-system"
  gateway_hostname = "cuddly-disco.ai.localhost"
  gateway_name     = "cuddly-disco-gateway"
}
