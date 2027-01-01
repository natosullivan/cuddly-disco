# Kubernetes Deployment Guide

This document describes how to deploy cuddly-disco to Kubernetes using ArgoCD for GitOps-based continuous delivery.

## Table of Contents

- [Infrastructure as Code](#infrastructure-as-code)
- [Kubernetes Manifests](#kubernetes-manifests)
- [Single-Cluster Deployment](#single-cluster-deployment)
- [Multi-Cluster Deployment](#multi-cluster-deployment)
- [Branch Deployments](./PLATFORM-APPS.md)
- [Accessing Services](#accessing-services)
- [Troubleshooting](#troubleshooting)
- [Key Kubernetes Concepts](#key-kubernetes-concepts)

---

## Infrastructure as Code

### Terraform Modules (`infrastructure/modules/`)

**k8s Module:**
- Creates local clusters with **k3d** (k3s in Docker)
  - k3s `v1.37.3-k3s1`, single-process control plane (SQLite instead of etcd);
    traefik, servicelb and the bundled Gateway API CRDs are disabled so Istio owns ingress.
    Measured ~22% less memory and ~35% less CPU than the earlier Kind setup for the full
    3-cluster lab (see `infrastructure/benchmarks/`)
  - Clusters share the `cuddly-lab` Docker network so the mgmt ArgoCD reaches dev/prod by container name
- Cluster names, kubeconfig contexts and ArgoCD cluster names are `dev`, `prod`, `mgmt`, `localdev`
- Configurable node count, port mappings
- Auto-generates kubeconfig at `~/.kube/cuddly-disco-{cluster-name}`
- Default port mappings: 30080 (ArgoCD UI), 30001 (Gateway API → host 3000)

**argocd Module:**
- Installs ArgoCD via Helm chart
- NodePort service for local access
- Insecure mode for development (no TLS)
- ApplicationSet controller enabled

**istio Module:**
- Installs Istio and Gateway API for ingress
- Installs Gateway API CRDs
- Installs Istio base, istiod, and gateway charts
- Creates Gateway resource with configurable hostname
- Gateway-only mode (no service mesh/sidecar injection)
- Gateway API automatically provisions infrastructure on NodePort 30001

### Environment Configurations

**Dev Environment (`infrastructure/dev/`):**
- Creates single-node cluster (control-plane only)
- Installs ArgoCD automatically (insecure mode)
- Installs Istio with Gateway hostname: `dev.cuddly-disco.ai.localhost`
- Port mappings:
  - ArgoCD UI: NodePort 30080 → host 30080
  - Gateway API: NodePort 30001 → host 3000

**Prod Environment (`infrastructure/prod/`):**
- Creates multi-node cluster (1 control-plane + 2 workers)
- Installs ArgoCD automatically (TLS enabled)
- Installs Istio with Gateway hostname: `cuddly-disco.ai.localhost`
- Port mappings (different from dev to avoid conflicts):
  - ArgoCD UI: NodePort 30080 → host 30081
  - Gateway API: NodePort 30001 → host 3001
- Production-ready configuration for local testing

**LocalDev Environment (`infrastructure/localdev/`):**
- Creates single-node cluster (control-plane only)
- **No ArgoCD** - Optimized for direct kubectl/helm deployment
- Installs Istio with Gateway hostname: `localdev.cuddly-disco.ai.localhost`
- Port mappings (avoids conflicts with other clusters):
  - Gateway API: NodePort 30001 → host 8080
- Personal development sandbox for direct deployment testing
- Use for local experimentation without GitOps automation

### Terraform Commands

```bash
# Dev environment
cd infrastructure/dev
terraform init
terraform plan
terraform apply

# Get ArgoCD admin password
eval $(terraform output -raw argocd_admin_password_command)

# Access ArgoCD UI
open http://localhost:30080  # Login: admin/<password>

# Prod environment
cd infrastructure/prod
terraform init
terraform plan
terraform apply

# Access ArgoCD UI (prod)
open http://localhost:30081  # Login: admin/<password>

# LocalDev environment (no ArgoCD)
cd infrastructure/localdev
terraform init
terraform plan
terraform apply

# Configure kubectl for localdev
export KUBECONFIG=~/.kube/cuddly-disco-localdev

# Deploy directly with kubectl or helm
kubectl apply -f your-manifest.yaml
helm install myapp path/to/chart
```

---

## Kubernetes Manifests

Each app's Helm chart lives in `apps/<app>/chart/`, next to its code, and the app is
registered with `apps/<app>/config.yaml`. The ArgoCD config that deploys them is
generated from `platform/app-config`.
See **[Platform: App Deployment and Branch Deployments](./PLATFORM-APPS.md)** for how apps are
registered, named and deployed, including single-cluster mode (`deploy-clusters.sh --mode single`).

---

## Multi-Cluster Deployment

A management cluster puts each app's ArgoCD config onto dev and prod, and each cluster's own ArgoCD
deploys the apps. Full details: **[PLATFORM-APPS.md](./PLATFORM-APPS.md)**.

- **Management (`mgmt`):** ArgoCD with the `app-config` ApplicationSet; registers dev/prod via Terraform. UI: http://localhost:30082
- **Dev (`dev`):** main instance of each app plus branch deployments. Gateway: `dev.cuddly-disco.ai.localhost:3000`
- **Prod (`prod`):** main instance of each app only. Gateway: `cuddly-disco.ai.localhost:3001`

### Cluster Registration

The management cluster uses the official ArgoCD Terraform provider to register dev and prod clusters.

**Provider Configuration (`infrastructure/mgmt/versions.tf` and `provider.tf`):**

```hcl
# versions.tf
terraform {
  required_providers {
    argocd = {
      source  = "argoproj-labs/argocd"
      version = "~> 7.0"
    }
  }
}

# provider.tf
provider "argocd" {
  username = "admin"
  password = data.kubernetes_secret.argocd_admin.data["password"]

  port_forward_with_namespace = "argocd"
  insecure                   = true
  plain_text                  = true
  grpc_web                    = true

  kubernetes {
    host                   = module.k8s.cluster_endpoint
    cluster_ca_certificate = module.k8s.cluster_ca_certificate
    client_certificate     = module.k8s.client_certificate
    client_key             = module.k8s.client_key
  }
}
```

**Cluster Registration (`infrastructure/mgmt/clusters.tf`):**

```hcl
resource "argocd_cluster" "dev" {
  server = data.terraform_remote_state.dev.outputs.cluster_endpoint_internal
  name   = data.terraform_remote_state.dev.outputs.cluster_name

  config {
    tls_client_config {
      ca_data   = data.terraform_remote_state.dev.outputs.cluster_ca_certificate
      cert_data = data.terraform_remote_state.dev.outputs.client_certificate
      key_data  = data.terraform_remote_state.dev.outputs.client_key
    }
  }

  depends_on = [module.argocd]
}
```

**Key Points:**
- **Internal Endpoints**: Uses Docker network hostnames (`https://k3d-dev-server-0:6443`) instead of localhost addresses, allowing ArgoCD pods to reach target clusters
- **Port Forwarding**: Provider uses `port_forward_with_namespace` to connect to ArgoCD API running in the cluster
- **Automatic Authentication**: Provider authenticates using admin credentials from Kubernetes secret
- **Proper Secret Format**: Provider creates cluster secrets in the correct ArgoCD format automatically

**Cluster Endpoint Outputs** (added to `infrastructure/dev/outputs.tf` and `infrastructure/prod/outputs.tf`):

```hcl
output "cluster_endpoint" {
  description = "Kubernetes API server endpoint (external/localhost)"
  value       = module.k8s.cluster_endpoint
}

output "cluster_endpoint_internal" {
  description = "Kubernetes API server endpoint (internal/Docker network)"
  value       = "https://${module.k8s.cluster_name}-control-plane:6443"
}
```

**Setup:**

```bash
# 1. Create all clusters
cd infrastructure/dev && terraform apply
cd ../prod && terraform apply
cd ../mgmt && terraform init -upgrade  # Install ArgoCD provider
cd ../mgmt && KUBECONFIG=~/.kube/cuddly-disco-mgmt terraform apply

# 2. Verify cluster registration
export KUBECONFIG=~/.kube/cuddly-disco-mgmt
kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=cluster
# Expected output:
# cluster-k3d-dev-server-0-...
# cluster-k3d-prod-server-0-...

# 3. View registered clusters in ArgoCD UI
open http://localhost:30082
# Login: admin/<password from terraform output>
# Navigate to Settings → Clusters
```

**Why This Approach:**
- **Official Provider**: Uses the maintained `argoproj-labs/argocd` provider
- **Correct Format**: Automatically creates properly formatted cluster secrets
- **Type Safety**: Terraform validates configuration at plan time
- **Idempotent**: Can be re-applied safely without manual cleanup
- **GitOps-Ready**: Cluster registration is declarative and version-controlled

### Team Applications and Branch Deployments

See **[PLATFORM-APPS.md](./PLATFORM-APPS.md)**: registering an app (`config.yaml`), naming,
branch deployments with `X-Version` header routing (dev only), and why deletes don't cascade from mgmt.

---

### Telemetry Pipeline

Multi-cluster mode also deploys the telemetry pipeline: an OpenTelemetry agent on dev and
prod, and Kafka plus one processor per environment on mgmt. To send traces to Honeycomb, set an
ingest key for each Honeycomb environment before deploying:

```bash
# Use the key exactly as Honeycomb shows it: it already includes the Key ID
export TF_VAR_honeycomb_api_key_dev="$(cat ~/.config/cuddly-disco/honeycomb-dev)"
export TF_VAR_honeycomb_api_key_prod="$(cat ~/.config/cuddly-disco/honeycomb-prod)"
./infrastructure/deploy-clusters.sh
```

Without keys everything still runs, and the traces that would be sent wait in Kafka for up to 24 hours.

```bash
# Test what survives a crash or an outage (uses a stand-in for Honeycomb, takes about 12 minutes)
./infrastructure/smoke-tests/resilience/telemetry-pipeline.sh

# Bring back traces lost in the last 15 minutes, without repeating any
./platform/observability/replay/replay.sh dev 15m
```

Apps are traced if their `config.yaml` turns on
[auto-instrumentation](./PLATFORM-APPS.md#auto-instrumentation).

See [Observability Design](./OBSERVABILITY-DESIGN.md) for how it works.

## Accessing Services

### Frontend

- **Local (Dev):** http://localhost:3000 with Host header `dev.cuddly-disco.ai.localhost`
  - Via curl: `curl -H "Host: dev.cuddly-disco.ai.localhost" http://localhost:3000`
  - Via browser: Add `127.0.0.1 dev.cuddly-disco.ai.localhost` to `/etc/hosts`, then visit `http://dev.cuddly-disco.ai.localhost:3000`
- **Local (Prod):** http://localhost:3001 with Host header `cuddly-disco.ai.localhost`
  - Via curl: `curl -H "Host: cuddly-disco.ai.localhost" http://localhost:3001`
  - Via browser: Add `127.0.0.1 cuddly-disco.ai.localhost` to `/etc/hosts`, then visit `http://cuddly-disco.ai.localhost:3001`
- **Local (LocalDev):** http://localhost:8080 with Host header `localdev.cuddly-disco.ai.localhost`
  - Via curl: `curl -H "Host: localdev.cuddly-disco.ai.localhost" http://localhost:8080`
  - Via browser: Add `127.0.0.1 localdev.cuddly-disco.ai.localhost` to `/etc/hosts`, then visit `http://localdev.cuddly-disco.ai.localhost:8080`
- **In-cluster:** `http://frontend.frontend.svc.cluster.local:3000`
- **Architecture:**
  - Dev: Gateway API (NodePort 30001 → host 3000) → HTTPRoute → ClusterIP Service
  - Prod: Gateway API (NodePort 30001 → host 3001) → HTTPRoute → ClusterIP Service
  - LocalDev: Gateway API (NodePort 30001 → host 8080) → HTTPRoute → ClusterIP Service

### Backend

- **Local:** Not exposed (ClusterIP only)
- **In-cluster:** `http://backend.backend.svc.cluster.local:5000`
- **Testing:** Use `kubectl port-forward` for local testing
  ```bash
  kubectl port-forward -n backend svc/backend 5000:5000
  curl http://localhost:5000/health
  ```

### ArgoCD

- **UI (Dev):** http://localhost:30080 (NodePort)
- **UI (Prod):** http://localhost:30081 (NodePort)
- **UI (LocalDev):** Not available (LocalDev cluster has no ArgoCD)
- **Username:** `admin`
- **Password:** `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d`

### Istio Gateway

- **Service:** `kubectl get svc -n istio-system istio-ingressgateway`
- **Gateway Resource:** `kubectl get gateway -n istio-system cuddly-disco-gateway`
- **Status:** `kubectl describe gateway -n istio-system cuddly-disco-gateway`

---

## Troubleshooting

### Basic Diagnostics

```bash
# Check pod status
kubectl get pods -n cuddly-disco-frontend
kubectl get pods -n cuddly-disco-backend
kubectl get pods -n istio-system

# View pod logs
kubectl logs -n cuddly-disco-frontend -l app=frontend
kubectl logs -n cuddly-disco-backend -l app=backend
kubectl logs -n istio-system -l app=istio-ingressgateway

# Describe pod for events
kubectl describe pod -n cuddly-disco-frontend <pod-name>
kubectl describe pod -n cuddly-disco-backend <pod-name>
```

### Gateway API Resources

```bash
# Check Gateway API resources
kubectl get gateway -n istio-system
kubectl get httproute -n cuddly-disco-frontend
kubectl describe gateway -n istio-system cuddly-disco-gateway
kubectl describe httproute -n cuddly-disco-frontend

# Check Gateway status (Accepted, Programmed, Ready)
kubectl get gateway -n istio-system cuddly-disco-gateway -o jsonpath='{.status.conditions[*].type}'

# Check Istio gateway service
kubectl get svc -n istio-system istio-ingressgateway
kubectl describe svc -n istio-system istio-ingressgateway
```

### ArgoCD Troubleshooting

```bash
# Check ArgoCD app status (dev/prod only, not localdev)
kubectl get application frontend -n argocd -o yaml
kubectl get application backend -n argocd -o yaml

# Force sync (dev/prod only, not localdev)
argocd app sync frontend --force
argocd app sync backend --force
```

### Connectivity Testing

```bash
# Test Gateway directly
curl -v -H "Host: dev.cuddly-disco.ai.localhost" http://localhost:3000      # Dev
curl -v -H "Host: cuddly-disco.ai.localhost" http://localhost:3001          # Prod
curl -v -H "Host: localdev.cuddly-disco.ai.localhost" http://localhost:8080 # LocalDev

# Test backend connectivity from frontend pod
kubectl exec -it -n cuddly-disco-frontend <frontend-pod> -- sh
# Inside pod: curl http://backend.backend.svc.cluster.local:5000/health
```

### Multi-Cluster Troubleshooting

**ApplicationSet Not Generating Applications:**

```bash
export KUBECONFIG=~/.kube/cuddly-disco-mgmt

# Check ApplicationSet status
kubectl get applicationset app-config -n argocd -o yaml

# View ApplicationSet controller logs
kubectl logs -n argocd -l app.kubernetes.io/name=argocd-applicationset-controller

# Verify Git directory exists
ls apps/*/config.yaml
```

**Cluster Not Registered:**

```bash
# List cluster secrets
kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=cluster

# Verify cluster connectivity
kubectl exec -it -n argocd deployment/argocd-server -- argocd cluster list

# Re-run Terraform to register
cd infrastructure/mgmt && terraform apply
```

**Application Sync Failed:**

```bash
# View application details
kubectl get application team-a-dev -n argocd -o yaml

# Check sync errors
kubectl describe application team-a-dev -n argocd

# Force sync
kubectl patch application team-a-dev -n argocd \
  --type merge \
  -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{}}}'
```

**HTTPRoute Not Working:**

```bash
# Check Gateway on target cluster
export KUBECONFIG=~/.kube/cuddly-disco-dev
kubectl get gateway -n istio-system cuddly-disco-gateway
kubectl get httproute -n team-a

# Test routing
curl -v -H "Host: dev.cuddly-disco.ai.localhost" http://localhost:3000/team-a
```

---

## Key Kubernetes Concepts

### Namespaces

- `argocd` - ArgoCD installation
- `istio-system` - Istio control plane and Gateway resources
- `cuddly-disco-frontend` - Frontend application
- `cuddly-disco-backend` - Backend API

### Service Types

**ClusterIP:** Internal-only service (default)
- Frontend service: ClusterIP on port 3000 (accessed via Gateway)
- Backend service: ClusterIP on port 5000 (internal only)
- Not accessible from outside the cluster

**NodePort:** Exposes service on static port on each node (30000-32767 range)
- Istio Gateway uses NodePort 30001 for external access
- The cluster node maps NodePort to host via extra_port_mappings (dev: 3000, prod: 3001)
- ArgoCD uses NodePort 30080 mapped to host (dev: 30080, prod: 30081)

### Gateway API Concepts

**Gateway:** Infrastructure-level ingress resource in istio-system namespace
- Defines listeners (protocol, port, hostname)
- Managed by Istio gateway controller
- Status conditions: Accepted, Programmed, Ready

**HTTPRoute:** Application-level routing resource in frontend namespace
- References Gateway via parentRefs (cross-namespace)
- Defines hostname matching rules
- Routes traffic to ClusterIP services
- More expressive than Ingress API

**GatewayClass:** Cluster-level resource defining controller
- `istio` GatewayClass created by Istio installation
- Multiple Gateway instances can reference same GatewayClass

### GitOps Benefits

- **Declarative:** Desired state in Git
- **Auditable:** Git history = deployment history
- **Automated:** Changes trigger deployments
- **Rollback-friendly:** Git revert = application rollback
- **Consistent:** Same process across environments

---

## See Also

- [Development Guide](../CLAUDE.md) - Local development and testing
- [CI/CD Pipeline](./CI-CD.md) - How containers are built and published
