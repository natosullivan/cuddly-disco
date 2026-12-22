# Production Kubernetes Cluster

Terraform configuration for the local prod cluster (`prod`), with ArgoCD and Istio.
You'll usually create it with `../deploy-clusters.sh` rather than by hand.

## Configuration

- **Cluster Name:** `prod`
- **Kubernetes Version:** v1.37 (`rancher/k3s:v1.37.3-k3s1`)
- **Worker Nodes:** 0 (control-plane only)
- **ArgoCD UI:** http://localhost:30081 (NodePort 30080)
- **Frontend:** http://cuddly-disco.ai.localhost:3001

Prod runs the main instance of each app only. Branch deployments are dev only.
How apps get here: [docs/PLATFORM-APPS.md](../../docs/PLATFORM-APPS.md).

## Usage

```bash
cd infrastructure/prod
terraform init
terraform apply

export KUBECONFIG=~/.kube/cuddly-disco-prod
kubectl get nodes

# ArgoCD admin password
eval "$(terraform output -raw argocd_admin_password_command)"; echo

# Apps deployed by this cluster's ArgoCD
kubectl get applications -n argocd
```

Create dev and prod before mgmt: mgmt reads their credentials from Terraform state to register them.

## Destroy

```bash
terraform destroy
```

## Outputs

- `kubeconfig_path`, `cluster_name`, `cluster_endpoint`, `cluster_endpoint_internal`
- `argocd_server_url`, `argocd_admin_password_command`, `argocd_namespace`
- `kubeconfig`, `client_certificate`, `client_key`, `cluster_ca_certificate` (sensitive)
