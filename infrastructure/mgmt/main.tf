module "k8s" {
  source = "../modules/k8s"

  cluster_name     = var.cluster_name
  num_worker_nodes = var.num_worker_nodes

  # Expose ArgoCD UI (30080 → host 30082)
  extra_port_mappings = var.extra_port_mappings
}

module "argocd" {
  source = "../modules/argocd"

  # Depends on cluster being ready
  depends_on = [module.k8s]

  namespace           = "argocd"
  server_service_type = "NodePort"
  server_nodeport     = 30080
  enable_insecure     = true # For local management without TLS

  # Lab sizing for the hub ArgoCD (one app-config app per app per cluster). Requests are
  # ~measured idle usage; limits leave headroom for sync/render spikes.
  # Chart defaults (no requests, 20/10 processors, 120s reconcile) are
  # sized for hundreds of apps.
  values_override = yamlencode({
    controller = {
      resources = {
        requests = { cpu = "50m", memory = "192Mi" }
        # 512Mi was OOM-killed once mgmt also managed the telemetry pipeline
        limits   = { memory = "1Gi" }
      }
    }
    repoServer = {
      resources = {
        requests = { cpu = "20m", memory = "64Mi" }
        limits   = { memory = "512Mi" }
      }
    }
    server = {
      resources = {
        requests = { cpu = "10m", memory = "48Mi" }
        limits   = { memory = "256Mi" }
      }
    }
    applicationSet = {
      resources = {
        requests = { cpu = "10m", memory = "48Mi" }
        limits   = { memory = "256Mi" }
      }
    }
    redis = {
      resources = {
        requests = { cpu = "10m", memory = "16Mi" }
        limits   = { memory = "128Mi" }
      }
    }
    configs = {
      cm = {
        "timeout.reconciliation" = "300s"
      }
      params = {
        "controller.status.processors"    = 10
        "controller.operation.processors" = 5
        "reposerver.parallelism.limit"    = 2
      }
    }
  })
}

# -----------------------------------------------------------------------------
# Observability: the namespace and Honeycomb keys for the processors that mgmt's
# ArgoCD deploys (platform/appsets/observability-central.yaml).
# -----------------------------------------------------------------------------

resource "kubernetes_namespace" "observability" {
  metadata {
    name = "observability"
  }

  depends_on = [module.k8s]
}

locals {
  honeycomb_api_keys = {
    dev  = var.honeycomb_api_key_dev
    prod = var.honeycomb_api_key_prod
  }
}

# Without a key the processor still runs, and kept traces wait in Kafka
resource "kubernetes_secret" "honeycomb" {
  for_each = toset([for env, key in local.honeycomb_api_keys : env if nonsensitive(key != "")])

  metadata {
    name      = "honeycomb-${each.key}"
    namespace = kubernetes_namespace.observability.metadata[0].name
  }

  data = {
    HONEYCOMB_API_KEY = local.honeycomb_api_keys[each.key]
  }
}
