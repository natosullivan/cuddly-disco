# Development Kubernetes Cluster

Terraform configuration for the local dev cluster (k3d), with ArgoCD and Istio.
You'll usually create it with `../deploy-clusters.sh` rather than by hand. Dev runs the main
instance of each app plus branch deployments: see [docs/PLATFORM-APPS.md](../../docs/PLATFORM-APPS.md).

## Configuration

- **Cluster Name:** `dev`
- **Kubernetes Version:** v1.37 (`rancher/k3s:v1.37.3-k3s1`)
- **Worker Nodes:** 0 (control-plane only)
- **ArgoCD UI:** http://localhost:30080
- **Frontend:** http://dev.cuddly-disco.ai.localhost:3000 (Istio Gateway, NodePort 30001)

## Prerequisites

- Docker installed and running
- Terraform >= 1.0

## Usage

### Initialize Terraform

```bash
cd infrastructure/dev
terraform init
```

### Plan the deployment

```bash
terraform plan
```

### Create the cluster

```bash
terraform apply
```

### Access the cluster

After applying, the kubeconfig will be written to `~/.kube/cuddly-disco-dev`:

```bash
export KUBECONFIG=~/.kube/cuddly-disco-dev
kubectl get nodes
```

Or use the output:

```bash
export KUBECONFIG=$(terraform output -raw kubeconfig_path)
kubectl get nodes
```

### Destroy the cluster

```bash
terraform destroy
```

## Outputs

- `kubeconfig_path` - Path to the kubeconfig file
- `cluster_name` - Name of the cluster
- `cluster_endpoint` - API server endpoint
- `kubeconfig` - Raw kubeconfig content (sensitive)

## Port Mappings

The Istio Gateway (NodePort 30001) is exposed on host port 3000, so the frontend is at `http://dev.cuddly-disco.ai.localhost:3000`. Branch deployments are reached with an `X-Version: <branch>` header.

The backend port (5000) is NOT exposed to the host as services should communicate within the cluster.
