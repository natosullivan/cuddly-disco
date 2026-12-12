resource "kubernetes_namespace" "argocd" {
  count = var.create_namespace ? 1 : 0

  metadata {
    name = var.namespace
  }
}

resource "helm_release" "argocd" {
  name       = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = var.chart_version
  namespace  = var.namespace

  # Wait for namespace to be created
  depends_on = [kubernetes_namespace.argocd]

  # Core ArgoCD server configuration
  set {
    name  = "server.service.type"
    value = var.server_service_type
  }

  set {
    name  = "server.service.nodePortHttp"
    value = var.server_nodeport
  }

  # Disable TLS for local development (argocd-cmd-params-cm: server.insecure)
  dynamic "set" {
    for_each = var.enable_insecure ? [1] : []
    content {
      name  = "configs.params.server\\.insecure"
      value = "true"
    }
  }

  # Disable Dex (SSO) for local dev
  set {
    name  = "dex.enabled"
    value = "false"
  }

  # Disable notifications for simplicity
  set {
    name  = "notifications.enabled"
    value = "false"
  }

  # ApplicationSet controller is always installed by chart >= 6.x (no toggle)
  # Track resources with an annotation instead of the app.kubernetes.io/instance
  # label. mgmt's ArgoCD manages Application resources that dev/prod's ArgoCD
  # also acts on, and Helm charts set that label themselves, so label tracking
  # lets the instances think they own each other's resources.
  set {
    name  = "configs.cm.application\\.resourceTrackingMethod"
    value = "annotation"
  }

  # Additional values override
  values = var.values_override != "" ? [var.values_override] : []

  # Wait for resources to be ready
  wait          = true
  wait_for_jobs = true
  timeout       = 600
}
