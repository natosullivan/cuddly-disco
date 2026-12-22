locals {
  kubeconfig_path = pathexpand("~/.kube/cuddly-disco-${var.cluster_name}")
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
      kubectl --kubeconfig ${self.triggers.kubeconfig} config rename-context k3d-${self.triggers.name} ${self.triggers.name}
    EOT
  }

  provisioner "local-exec" {
    when    = destroy
    command = "k3d cluster delete ${self.triggers.name} && rm -f ${self.triggers.kubeconfig}"
  }
}

data "local_sensitive_file" "k3d_kubeconfig" {
  filename   = local.kubeconfig_path
  depends_on = [null_resource.k3d_cluster]
}

locals {
  k3d_kc      = yamldecode(data.local_sensitive_file.k3d_kubeconfig.content)
  k3d_cluster = local.k3d_kc.clusters[0].cluster
  k3d_user    = local.k3d_kc.users[0].user
}
