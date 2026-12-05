# Kubernetes Cluster Module (k3d or Kind)

This Terraform module creates a local Kubernetes cluster using either
[k3d](https://k3d.io/) (k3s in Docker, the default) or
[Kind](https://kind.sigs.k8s.io/), selected with `cluster_provider`.
Both expose the same outputs, so the ArgoCD/Istio modules work unchanged.

| | k3d (default) | Kind |
|---|---|---|
| Image | `k3s_image` (`rancher/k3s:v1.37.3-k3s1`) | `kindest/node:${kubernetes_version}` |
| Control plane | k3s single process, SQLite (kine) | kubeadm: etcd + separate components |
| Requires | `k3d` CLI | nothing extra (Terraform provider bundles kind) |
| Docker network | `docker_network` (`cuddly-lab`) | `kind` |
| API endpoint for other clusters | `https://k3d-<name>-server-0:6443` | `https://<name>-control-plane:6443` |

## Features

- Creates a Kind cluster with configurable number of nodes
- Supports control-plane only or multi-node configurations
- Configurable port mappings for exposing services
- Automatic kubeconfig generation and file management
- Supports multiple Kubernetes versions

## Prerequisites

- Docker installed and running
- Terraform >= 1.0
- (Optional) Kind CLI for manual cluster management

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

  cluster_name       = "my-cluster"
  kubernetes_version = "v1.37.0"
  num_worker_nodes   = 2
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
| cluster_name | Name of the Kind cluster | `string` | n/a | yes |
| kubernetes_version | Kubernetes version for the cluster nodes | `string` | `"v1.37.0"` | no |
| num_worker_nodes | Number of worker nodes (0 = control-plane only) | `number` | `0` | no |
| extra_port_mappings | Port mappings to expose services to host | `list(object)` | `[]` | no |
| wait_for_ready | Wait for cluster to be ready before completing | `bool` | `true` | no |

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
| cluster_endpoint | Kubernetes API server endpoint | no |
| client_certificate | Client certificate for authentication | yes |
| client_key | Client key for authentication | yes |
| cluster_ca_certificate | Cluster CA certificate | yes |

## Using the Cluster

After applying the Terraform configuration, the kubeconfig file will be automatically written to `~/.kube/kind-{cluster-name}`.

To use kubectl with the cluster:

```bash
export KUBECONFIG=~/.kube/kind-{cluster-name}
kubectl get nodes
```

Or use the kubeconfig path output:

```bash
export KUBECONFIG=$(terraform output -raw kubeconfig_path)
kubectl get nodes
```

## Notes

- The kubeconfig file is automatically managed by Terraform
- Port mappings are applied to the control-plane node
- Worker nodes do not have port mappings (services should use NodePort or LoadBalancer)
- The cluster runs entirely in Docker containers

## Cleaning Up

To destroy the cluster:

```bash
terraform destroy
```

This will remove the Kind cluster and the associated kubeconfig file.
