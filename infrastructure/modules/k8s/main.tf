locals {
  is_kind         = var.cluster_provider == "kind"
  is_k3d          = var.cluster_provider == "k3d"
  kubeconfig_path = pathexpand("~/.kube/kind-${var.cluster_name}")
  # Short kubeconfig context name: "dev", "prod", "mgmt" (cluster "kind-dev"
  # etc.), instead of the provider defaults "kind-kind-dev" / "k3d-kind-dev"
  context_name = trimprefix(var.cluster_name, "kind-")
}

# -----------------------------------------------------------------------------
# Kind (kubeadm control plane: etcd, kube-apiserver, ... as separate pods)
# -----------------------------------------------------------------------------

resource "kind_cluster" "this" {
  count = local.is_kind ? 1 : 0

  name            = var.cluster_name
  wait_for_ready  = var.wait_for_ready
  node_image      = "kindest/node:${var.kubernetes_version}"
  kubeconfig_path = local.kubeconfig_path

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    # Control plane node
    node {
      role = "control-plane"

      # Apply port mappings only to control plane node
      dynamic "extra_port_mappings" {
        for_each = var.extra_port_mappings
        content {
          container_port = extra_port_mappings.value.container_port
          host_port      = extra_port_mappings.value.host_port
          protocol       = extra_port_mappings.value.protocol
        }
      }
    }

    # Worker nodes (if any)
    dynamic "node" {
      for_each = range(var.num_worker_nodes)
      content {
        role = "worker"
      }
    }
  }
}

# Write kubeconfig to file for easy kubectl access, with the short context name
locals {
  kind_kc = local.is_kind ? yamldecode(kind_cluster.this[0].kubeconfig) : null
}

resource "local_file" "kubeconfig" {
  count = local.is_kind ? 1 : 0

  content = yamlencode(merge(local.kind_kc, {
    contexts          = [for c in local.kind_kc.contexts : merge(c, { name = local.context_name })]
    "current-context" = local.context_name
  }))
  filename        = local.kubeconfig_path
  file_permission = "0600"
}

# -----------------------------------------------------------------------------
# k3d (k3s: whole control plane in one process, SQLite via kine instead of
# etcd). Driven through the k3d CLI; the community Terraform providers lag
# behind k3d releases.
# -----------------------------------------------------------------------------

locals {
  k3d_port_args = join(" ", [
    for m in var.extra_port_mappings :
    "-p '${m.host_port}:${m.container_port}/${lower(m.protocol)}@server:0:direct'"
  ])
}

resource "null_resource" "k3d_cluster" {
  count = local.is_k3d ? 1 : 0

  triggers = {
    name       = var.cluster_name
    image      = var.k3s_image
    agents     = var.num_worker_nodes
    ports      = local.k3d_port_args
    network    = var.docker_network
    kubeconfig = local.kubeconfig_path
  }

  # --no-lb: single server, so skip the nginx load balancer container
  #   (port mappings then need :direct to bind on the server node itself)
  # traefik/servicelb: Istio's Gateway owns ingress (NodePort 30001)
  # gateway-api-crd: the Istio module installs the Gateway API CRD version
  #   it is tested against; k3s would otherwise manage its own copy
  # tls-san: lets other clusters on the shared network (mgmt ArgoCD) reach
  #   the API server by container name
  provisioner "local-exec" {
    command = <<-EOT
      set -e
      k3d cluster create ${self.triggers.name} \
        --image ${self.triggers.image} \
        --agents ${self.triggers.agents} \
        --network ${self.triggers.network} \
        --no-lb \
        ${self.triggers.ports} \
        --k3s-arg '--disable=traefik,servicelb,gateway-api-crd@server:0' \
        --k3s-arg '--tls-san=k3d-${self.triggers.name}-server-0@server:0' \
        --kubeconfig-update-default=false \
        --wait --timeout 300s
      mkdir -p "$(dirname ${self.triggers.kubeconfig})"
      k3d kubeconfig get ${self.triggers.name} | sed 's#https://0.0.0.0:#https://127.0.0.1:#' > ${self.triggers.kubeconfig}
      chmod 600 ${self.triggers.kubeconfig}
      kubectl --kubeconfig ${self.triggers.kubeconfig} config rename-context k3d-${self.triggers.name} ${local.context_name}
    EOT
  }

  provisioner "local-exec" {
    when    = destroy
    command = "k3d cluster delete ${self.triggers.name} && rm -f ${self.triggers.kubeconfig}"
  }
}

data "local_sensitive_file" "k3d_kubeconfig" {
  count = local.is_k3d ? 1 : 0

  filename   = local.kubeconfig_path
  depends_on = [null_resource.k3d_cluster]
}

locals {
  k3d_kc      = local.is_k3d ? yamldecode(data.local_sensitive_file.k3d_kubeconfig[0].content) : null
  k3d_cluster = local.is_k3d ? local.k3d_kc.clusters[0].cluster : null
  k3d_user    = local.is_k3d ? local.k3d_kc.users[0].user : null

  # Provider-neutral values consumed by outputs.tf. The k3d values come from
  # a sensitive file, so the endpoints below are unwrapped with nonsensitive();
  # credentials stay sensitive via the module outputs.
  out = local.is_kind ? {
    kubeconfig             = kind_cluster.this[0].kubeconfig
    client_certificate     = kind_cluster.this[0].client_certificate
    client_key             = kind_cluster.this[0].client_key
    cluster_ca_certificate = kind_cluster.this[0].cluster_ca_certificate
    } : {
    kubeconfig             = data.local_sensitive_file.k3d_kubeconfig[0].content
    client_certificate     = base64decode(local.k3d_user["client-certificate-data"])
    client_key             = base64decode(local.k3d_user["client-key-data"])
    cluster_ca_certificate = base64decode(local.k3d_cluster["certificate-authority-data"])
  }
  endpoint          = local.is_kind ? kind_cluster.this[0].endpoint : nonsensitive(local.k3d_cluster.server)
  endpoint_internal = local.is_kind ? "https://${var.cluster_name}-control-plane:6443" : "https://k3d-${var.cluster_name}-server-0:6443"
}

# Kind resources gained count when k3d support was added; keep existing
# state attached instead of recreating clusters
moved {
  from = kind_cluster.this
  to   = kind_cluster.this[0]
}

moved {
  from = local_file.kubeconfig
  to   = local_file.kubeconfig[0]
}
