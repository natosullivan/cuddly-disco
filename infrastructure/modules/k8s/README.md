# Kubernetes Cluster Module (k3d)

Creates a local Kubernetes cluster with [k3d](https://k3d.io/) (k3s in Docker).

- k3s single-process control plane (SQLite via kine instead of etcd); version set by `k3s_image`
- traefik, servicelb and the bundled Gateway API CRDs are disabled so Istio owns ingress
- All clusters join the `cuddly-lab` Docker network, so mgmt's ArgoCD reaches the others
  at `https://k3d-<name>-server-0:6443`
- Writes a kubeconfig to `~/.kube/cuddly-disco-<name>` with the context named `<name>`
- Driven through the k3d CLI (the community Terraform providers lag behind k3d releases)

## Prerequisites

- Docker installed and running
- Terraform >= 1.0
- [k3d](https://k3d.io/) CLI

## Usage

### Basic Example (Control-plane only)

```hcl
module "k8s" {
  source = "../modules/k8s"

  cluster_name = "my-dev-cluster"
}
```

### Example with Worker Nodes

```hcl
module "k8s" {
  source = "../modules/k8s"

  cluster_name     = "my-cluster"
  num_worker_nodes = 2
}
```

### Example with Port Mappings

```hcl
module "k8s" {
  source = "../modules/k8s"

  cluster_name = "my-cluster"

  extra_port_mappings = [
    {
      container_port = 3000
      host_port      = 3000
      protocol       = "TCP"
    },
    {
      container_port = 5000
      host_port      = 5000
      protocol       = "TCP"
    }
  ]
}
```

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|----------|
| cluster_name | Cluster name; also the kubeconfig context and ArgoCD cluster name | `string` | n/a | yes |
| num_worker_nodes | Number of k3d agents (0 = server only) | `number` | `0` | no |
| extra_port_mappings | Port mappings to expose services to host | `list(object)` | ArgoCD 30080 | no |
| k3s_image | k3s image (sets the Kubernetes version) | `string` | `"rancher/k3s:v1.37.3-k3s1"` | no |
| docker_network | Docker network shared by all clusters | `string` | `"cuddly-lab"` | no |

### extra_port_mappings Object Structure

```hcl
{
  container_port = number  # Port inside the container
  host_port      = number  # Port on the host machine
  protocol       = string  # "TCP" or "UDP" (optional, defaults to "TCP")
}
```

## Outputs

| Name | Description | Sensitive |
|------|-------------|-----------|
| kubeconfig | Raw kubeconfig file content | yes |
| kubeconfig_path | Path to the kubeconfig file | no |
| cluster_name | Name of the created cluster | no |
| cluster_endpoint | Kubernetes API server endpoint (from the host) | no |
| cluster_endpoint_internal | API endpoint on the shared Docker network (used by mgmt's ArgoCD) | no |
| client_certificate | Client certificate for authentication | yes |
| client_key | Client key for authentication | yes |
| cluster_ca_certificate | Cluster CA certificate | yes |

## Using the Cluster

After applying the Terraform configuration, the kubeconfig file will be automatically written to `~/.kube/cuddly-disco-{cluster-name}`.

To use kubectl with the cluster:

```bash
export KUBECONFIG=~/.kube/cuddly-disco-{cluster-name}
kubectl get nodes
```

Or use the kubeconfig path output:

```bash
export KUBECONFIG=$(terraform output -raw kubeconfig_path)
kubectl get nodes
```

## Notes

- The kubeconfig file is automatically managed by Terraform
- Port mappings bind directly on the server node (`--no-lb`)
- The cluster runs entirely in Docker containers

## Cleaning Up

To destroy the cluster:

```bash
terraform destroy
```

This deletes the k3d cluster and its kubeconfig file.
