# Multi-Cluster Deployment Setup Guide

This guide provides step-by-step instructions for setting up and testing the multi-cluster deployment system.

## Overview

The multi-cluster deployment architecture uses:
- **Management Cluster (`kind-mgmt`)**: Central ArgoCD control plane
- **Dev Cluster (`kind-dev`)**: Development environment for all teams
- **Prod Cluster (`kind-prod`)**: Production environment for all teams
- **ApplicationSets**: Auto-discover and deploy team apps to both clusters

## Prerequisites

- Docker
- Terraform
- kubectl
- Kind (Kubernetes in Docker)
- Helm 3

## Step 1: Create Infrastructure

### 1.1 Create Dev Cluster

```bash
cd infrastructure/dev
terraform init
terraform apply

# Note the outputs
terraform output kubeconfig_path
terraform output argocd_admin_password_command
```

### 1.2 Create Prod Cluster

```bash
cd ../prod
terraform init
terraform apply

# Note the outputs
terraform output kubeconfig_path
terraform output argocd_admin_password_command
```

### 1.3 Create Management Cluster

**IMPORTANT:** This step automatically registers dev and prod clusters with the management ArgoCD.

```bash
cd ../mgmt
terraform init
terraform apply

# This will:
# 1. Create the management cluster
# 2. Install ArgoCD
# 3. Read dev and prod cluster credentials from their Terraform state
# 4. Register both clusters with management ArgoCD

# View registered clusters
terraform output registered_clusters
```

## Step 2: Verify Cluster Registration

```bash
# Set context to management cluster
export KUBECONFIG=~/.kube/kind-kind-mgmt

# List cluster secrets
kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=cluster

# Expected output:
# cluster-kind-dev
# cluster-kind-prod

# Verify ArgoCD can reach clusters
kubectl exec -it -n argocd deployment/argocd-server -- argocd cluster list
```

**Troubleshooting:**
- If secrets are missing, check Terraform state files exist in dev/prod directories
- Run `terraform apply` again in mgmt directory
- Check logs: `kubectl logs -n argocd deployment/argocd-server`

## Step 3: Deploy the app-config ApplicationSet

mgmt's ArgoCD doesn't deploy apps itself. It puts each app's ArgoCD config onto dev and
prod, and their own ArgoCD deploys the app. See [docs/PLATFORM-APPS.md](docs/PLATFORM-APPS.md).

```bash
export KUBECONFIG=~/.kube/kind-kind-mgmt
kubectl apply -f k8s/argocd-appsets/app-config.yaml
kubectl get applicationset app-config -n argocd
```

To test config on a pushed branch before merging, use the deploy tool instead:
`./infrastructure/deploy-clusters.sh --git-revision <branch>`.

## Step 4: Verify Generated Config

```bash
# mgmt: one app-config Application per app per environment
kubectl get applications -n argocd
# Expected: backend-dev, backend-prod, frontend-dev, frontend-prod

# dev: the main apps plus the branch deployment ApplicationSets
KUBECONFIG=~/.kube/kind-kind-dev kubectl get applications,applicationsets -n argocd
# Expected: applications frontend, backend; applicationsets frontend-branches, backend-branches

# prod: the main apps only
KUBECONFIG=~/.kube/kind-kind-prod kubectl get applications,applicationsets -n argocd
# Expected: applications frontend, backend; no applicationsets
```

**Troubleshooting:**
- If Applications aren't created on mgmt, check the ApplicationSet controller logs:
  ```bash
  kubectl logs -n argocd -l app.kubernetes.io/name=argocd-applicationset-controller
  ```
- Preview what a cluster should get: `helm template frontend-dev k8s/platform/app-config -f k8s/team-apps/frontend/config.yaml --set environment=dev`

## Step 5: Monitor Deployment Progress

### Via kubectl

```bash
# Watch application sync status
watch kubectl get applications -n argocd

# Check specific application health
KUBECONFIG=~/.kube/kind-kind-dev kubectl describe application frontend -n argocd

# View sync errors (if any)
KUBECONFIG=~/.kube/kind-kind-dev kubectl get application frontend -n argocd -o jsonpath='{.status.conditions[*].message}'
```

### Via ArgoCD UI

```bash
# Get ArgoCD admin password
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d && echo

# Open ArgoCD UI
open http://localhost:30082

# Login:
# Username: admin
# Password: <from above command>

# Navigate to Applications
# mgmt UI shows the 4 app-config applications; the dev (30080) and prod UIs show the apps
# Click each to see deployment details
```

## Step 6: Verify Deployments on Target Clusters

### Dev Cluster

```bash
# Switch to dev cluster
export KUBECONFIG=~/.kube/kind-kind-dev

# Check namespaces
kubectl get namespaces | grep -E 'frontend|backend'

# Expected:
# frontend
# backend

# Check pods
kubectl get pods -n frontend
kubectl get pods -n backend

# Expected: 1 replica each (dev environment)

# Check HTTPRoutes (frontend only - backend is internal)
kubectl get httproute -n frontend

# Check Gateway
kubectl get gateway -n istio-system cuddly-disco-gateway
```

### Prod Cluster

```bash
# Switch to prod cluster
export KUBECONFIG=~/.kube/kind-kind-prod

# Check namespaces
kubectl get namespaces | grep -E 'frontend|backend'

# Check pods
kubectl get pods -n frontend
kubectl get pods -n backend

# Expected: 1 replica each (see values-prod.yaml)

# Check HTTPRoutes (frontend only - backend is internal)
kubectl get httproute -n frontend
```

## Step 7: Test Application Access

### Frontend Dev

```bash
# Test routing
curl -v -H "Host: dev.cuddly-disco.ai.localhost" http://localhost:3000/

# Expected: HTTP 200 with message from Development environment
```

### Frontend Prod

```bash
# Test routing
curl -v -H "Host: cuddly-disco.ai.localhost" http://localhost:3001/

# Expected: HTTP 200 with message from Sydney (Production)
```

### Backend (Internal Only)

```bash
# Backend is internal only, test from within a cluster pod
export KUBECONFIG=~/.kube/kind-kind-dev
kubectl run -it --rm debug --image=curlimages/curl --restart=Never -- \
  curl http://backend.backend.svc.cluster.local:5000/health

# Expected: {"status": "healthy"}
```

## Step 8: Test Adding a New Team App

```bash
cp -r k8s/team-apps/frontend k8s/team-apps/team-analytics
# Edit k8s/team-apps/team-analytics/config.yaml: name, namespace, environments, branchDeployments
# Edit Chart.yaml, values.yaml (teamName, nameOverride, namespace.name, routePath) and values-<env>.yaml
git add k8s/team-apps/team-analytics && git commit -m "feat: Add team-analytics app" && git push

# mgmt creates team-analytics-dev and team-analytics-prod within a few minutes
KUBECONFIG=~/.kube/kind-kind-mgmt kubectl get applications -n argocd | grep team-analytics
# dev/prod each get an Application named team-analytics
KUBECONFIG=~/.kube/kind-kind-dev kubectl get application team-analytics -n argocd
```

## Verification Checklist

- [ ] Management cluster created and running
- [ ] Dev cluster created and running
- [ ] Prod cluster created and running
- [ ] Both clusters registered in management ArgoCD
- [ ] ApplicationSet deployed to management cluster
- [ ] 4 Applications auto-generated (frontend × 2, backend × 2)
- [ ] All Applications synced successfully
- [ ] Pods running in dev cluster (1 replica each)
- [ ] Pods running in prod cluster (frontend: 3 replicas, backend: 2 replicas)
- [ ] HTTPRoute created for frontend namespace
- [ ] Gateway API route working for frontend
- [ ] Frontend dev accessible at `/` on dev hostname
- [ ] Frontend prod accessible at `/` on prod hostname
- [ ] Backend accessible internally within cluster
- [ ] New team app auto-created when directory added

## Common Issues and Solutions

### Issue: Cluster secrets not created

**Symptom:** `kubectl get secrets -n argocd` shows no cluster secrets

**Solution:**
```bash
cd infrastructure/mgmt
terraform destroy -auto-approve
cd ../dev && terraform apply
cd ../prod && terraform apply
cd ../mgmt && terraform apply
```

### Issue: Applications not syncing

**Symptom:** Applications stuck in "OutOfSync" state

**Solution:**
```bash
# Check application health
kubectl describe application frontend-dev -n argocd

# Force sync
kubectl patch application frontend-dev -n argocd \
  --type merge \
  -p '{"operation":{"initiatedBy":{"username":"admin"},"sync":{}}}'
```

### Issue: HTTPRoute not working

**Symptom:** 404 when accessing frontend URL

**Solution:**
```bash
# Verify Gateway exists
export KUBECONFIG=~/.kube/kind-kind-dev
kubectl get gateway -n istio-system

# Check HTTPRoute
kubectl get httproute -n frontend -o yaml

# Verify Gateway status
kubectl describe gateway -n istio-system cuddly-disco-gateway
```

### Issue: ApplicationSet not generating Applications

**Symptom:** `kubectl get applications -n argocd` shows no Applications

**Solution:**
```bash
# Check ApplicationSet logs
kubectl logs -n argocd -l app.kubernetes.io/name=argocd-applicationset-controller

# Verify Git repo is accessible
kubectl exec -it -n argocd deployment/argocd-server -- git ls-remote https://github.com/natosullivan/cuddly-disco.git

# Check ApplicationSet spec
kubectl get applicationset team-apps -n argocd -o yaml
```

## Cleanup

To tear down the entire infrastructure:

Deleting things in mgmt deliberately doesn't cascade to dev/prod (see
[docs/PLATFORM-APPS.md](docs/PLATFORM-APPS.md)), so to remove everything destroy the clusters:

```bash
./infrastructure/cleanup-clusters.sh

# Or manually
cd infrastructure/mgmt && terraform destroy -auto-approve
cd ../prod && terraform destroy -auto-approve
cd ../dev && terraform destroy -auto-approve
```

## Next Steps

Once the multi-cluster deployment is working:

1. **Add CI/CD integration:** Update `.github/workflows/ci.yml` to update Helm charts on new releases
2. **Implement version pinning:** Use `config.yaml` version field to control `targetRevision`
3. **Add resource quotas:** Limit CPU/memory per team namespace
4. **Implement RBAC:** Restrict team access to their namespaces
5. **Add monitoring:** Deploy Prometheus/Grafana for observability
6. **Progressive delivery:** Integrate Argo Rollouts for canary deployments

## Reference

- **CLAUDE.md:** Complete documentation of multi-cluster patterns
- **k8s/team-apps/README.md:** Team onboarding guide
- **Terraform modules:** `infrastructure/modules/argocd-cluster-registration/`
- **ApplicationSet:** `k8s/argocd-appsets/app-config.yaml`
- **Platform chart:** `k8s/platform/app-config`
- **Design and branch deployments:** [docs/PLATFORM-APPS.md](docs/PLATFORM-APPS.md)
