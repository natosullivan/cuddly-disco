# Platform: App Deployment and Branch Deployments

How apps get onto the dev and prod clusters, and how branch deployments work in dev.

## Overview

Two layers of ArgoCD, each with one job:

- **mgmt ArgoCD decides what runs where.** It deploys ArgoCD config (Applications and
  ApplicationSets) into the `argocd` namespace of dev and prod. It never deploys an app itself.
- **Each cluster's ArgoCD deploys the apps.** It turns that config into the app's
  Deployment, Service and HTTPRoute, syncing from git.

```
mgmt ArgoCD
  └─ ApplicationSet "app-config"       (platform/appsets/app-config.yaml)
       reads apps/*/config.yaml × [dev, prod]
       ├─ frontend-dev   → dev       ns argocd ─┐
       ├─ frontend-prod  → prod      ns argocd  │ each renders the shared chart
       ├─ backend-dev    → dev       ns argocd  │ platform/app-config
       └─ backend-prod   → prod      ns argocd ─┘
                    │
   dev ArgoCD                                  prod ArgoCD
   ├─ Application frontend    (main)           ├─ Application frontend
   ├─ Application backend     (main)           └─ Application backend
   ├─ ApplicationSet frontend-branches
   │    └─ frontend-<branch>  (one per labelled PR)
   └─ ApplicationSet backend-branches
        └─ backend-<branch>
```

**Why:** mgmt gives one place to see and change which apps run on which cluster, but
it isn't a single point of failure. The config lives on each cluster, so if mgmt is
down the cluster's ArgoCD keeps syncing from git: new versions still roll out to dev
and fixes still reach prod. Deleting the mgmt cluster doesn't touch dev or prod.

## Exception: Platform Infrastructure on mgmt

mgmt never deploys a team app, but it does run one thing itself: the central half of the
telemetry pipeline (Kafka and a processor each for dev and prod), from
`platform/appsets/observability-central.yaml`. It lives there to save laptop memory.

The agents and the OpenTelemetry Operator on dev and prod follow the normal layering: `platform/appsets/platform-config.yaml`
puts `otel-agent` and `otel-operator` Applications on each cluster, and that cluster's ArgoCD
deploys them.

If mgmt is down, apps are unaffected and agents hold spans on disk until it's back.
See [Observability Design](./OBSERVABILITY-DESIGN.md).

## Registering an App

Everything about an app lives in its folder, `apps/<app>/`. Next to the code and
Dockerfile, the platform needs two things:

1. A Helm chart in `chart/` (`Chart.yaml`, `templates/`, `values.yaml`, `values-<env>.yaml`)
2. `config.yaml`, the app's registration:

```yaml
name: frontend                 # must match the folder; also the main instance name
namespace: frontend
environments: [dev, prod]      # clusters the app runs on

branchDeployments:             # dev only
  enabled: true

autoInstrumentation:           # optional: trace every request
  enabled: true
  language: nodejs             # nodejs | python
```

A PR gets a branch deployment of the app when it changes anything in the app's
folder. The folder is also the docker build context (`.dockerignore` keeps `chart/`
and `config.yaml` out of the image). A PR that only changes `chart/` or `config.yaml`
skips the app's code tests.

Push it and mgmt picks it up. No ArgoCD resources to write.

The app's chart must:
- name resources after the Helm release (`nameOverride: <app>` with the standard
  `fullname` helper does this)
- support `version.name`, `version.isDefault`, `image.tag` and `namespace.create`
  (branch deployments set these)
- if it has an HTTPRoute, add an `X-Version: <version.name>` header match when
  `version.isDefault` is false
- add `podAnnotations` to its pods, if it uses `autoInstrumentation`

## Auto-Instrumentation

With `autoInstrumentation.enabled`, every instance of the app is traced, in dev and prod,
with no change to its code or image. Traces go through the
[telemetry pipeline](./OBSERVABILITY-DESIGN.md) to Honeycomb.

1. `platform/app-config` turns the setting into pod annotations, on the main instance and
   on branch deployments.
2. The OpenTelemetry Operator on that cluster (`platform/observability/operator/values.yaml`)
   sees the annotations when a pod is created, and adds the SDK for that language.
3. The SDK sends spans to the cluster's agent.

Branch deployments share their app's dataset in Honeycomb. Filter by `cuddly_disco.version`,
which is `main` or the branch name. Every branch trace is kept.

**Only new pods are traced.** A pod created while the operator is down or not yet installed
starts normally, without tracing, and stays that way until it restarts. `deploy-clusters.sh`
restarts any app this happens to, and the smoke tests check for it. The same goes for turning
the setting on for the first time on a new cluster, or changing the operator's settings:

```bash
KUBECONFIG=~/.kube/cuddly-disco-dev kubectl rollout restart deployment frontend -n frontend
```

Single-cluster mode has no operator, so nothing is traced there.

## Naming

| Thing | Name | Example |
|---|---|---|
| mgmt Application | `<app>-<env>` | `frontend-dev` |
| Main instance (Application, release, Deployment, Service) | `<app>` | `frontend` |
| Branch instance | `<app>-<branch>` | `frontend-add-user-auth` |
| Header for a branch instance | `X-Version: <branch>` | `X-Version: add-user-auth` |
| Branch image tag | `<branch>-<first 8 of SHA>` | `add-user-auth-3f9c2a1b` |
| PR label | `branch-<app>` | `branch-frontend` |
| dev ApplicationSet | `<app>-branches` | `frontend-branches` |

`<branch>` is the git branch name: lowercased, one type prefix (`feature/`, `fix/`,
`bugfix/`, `hotfix/`, `release/`, `feat/`, `chore/`, `docs/`, `test/`, `refactor/`)
stripped, runs of other characters replaced with `-`, trimmed, max 40 characters.
`feature/Add_User-Auth` → `add-user-auth`.

It's computed in two places that must agree:
- CI: `infrastructure/sanitize-branch-name.sh`
- ArgoCD: `app-config.branchSlug` in `platform/app-config/templates/_helpers.tpl`

`infrastructure/test-sanitize-branch-name.sh` checks they give the same result.

## Branch Deployments (dev only)

Nothing is committed to git for a branch deployment.

1. Open a PR against `main`.
2. `.github/workflows/branch-deployments.yml` works out which apps the PR changes
   (any app whose folder it touches), builds `ghcr.io/<repo>/<app>:<branch>-<sha8>`
   for each, then adds the `branch-<app>` label. Labelling happens after the push, so
   ArgoCD never deploys a tag that doesn't exist yet.
3. dev's `<app>-branches` ApplicationSet (ArgoCD PR generator) polls GitHub every
   3 minutes for open PRs with that label and creates `<app>-<branch>` from the PR's
   head commit, so chart changes in the PR are tested too.
4. Each push updates the SHA, so the new image rolls out automatically.
5. Closing or merging the PR removes the Application and, via its finalizer, the deployment.
6. `.github/workflows/cleanup-branch-images.yml` then deletes that branch's images from GHCR.
   A weekly run also deletes branch images not updated for 14 days whose PR isn't open.
   Only versions whose tags are all `<branch>-<sha8>` are deleted, never release images.

You can also add or remove a `branch-<app>` label by hand (the image must exist).

Access:

```bash
# Main version
curl http://dev.cuddly-disco.ai.localhost:3000/
# Branch version
curl -H "X-Version: add-user-auth" http://dev.cuddly-disco.ai.localhost:3000/
```

The backend has no HTTPRoute: a branch backend gets its own Service, `backend-<branch>`.
All frontends talk to the main `backend` by default (`config.backendUrl`).

Branch deployments can only exist in dev: the `app-config` chart renders the
`<app>-branches` ApplicationSet only when the environment is `dev`.

**Requirement:** a GitHub token in dev's `argocd` namespace (secret `github-token`, key
`token`). Terraform creates it when `TF_VAR_github_token` is set for `infrastructure/dev`.
Without it the main apps still deploy, but the branch ApplicationSets report an error.

## Deletes Don't Cascade Down From mgmt

If Applications at both levels had ArgoCD's resource finalizer, one delete in mgmt
(including an ApplicationSet dropping an entry because of a typo in `config.yaml`)
would delete the Application on the cluster, which would delete the app. To stop that:

- the `app-config` ApplicationSet uses `preserveResourcesOnDeletion: true`
- mgmt Applications have no finalizer and sync with `prune: false`

Main Applications on dev/prod do have the finalizer, so deleting one *on that cluster* removes the app.

**Removing an app from a cluster is two deliberate steps:**
1. Remove the environment from the app's `config.yaml` (mgmt stops managing it).
2. Delete the Application on the cluster: `kubectl delete application <app> -n argocd`.

Similarly, setting `branchDeployments.enabled: false` doesn't remove an existing
`<app>-branches` ApplicationSet: delete it on dev.

## Resource Tracking

All ArgoCD instances use annotation tracking (`application.resourceTrackingMethod:
annotation`, set in `infrastructure/modules/argocd`). With label tracking, mgmt and the
cluster ArgoCD (and Helm charts, which set `app.kubernetes.io/instance` themselves) can
think they own each other's resources.

## Deploying and Testing

```bash
# Everything, multi-cluster mode (mgmt deploys config, clusters deploy apps)
./infrastructure/deploy-clusters.sh --exclude localdev

# Test the config on a pushed branch before merging (default: HEAD)
./infrastructure/deploy-clusters.sh --git-revision feature/layered-argocd

# Without mgmt: render the same config locally and apply it to each cluster's ArgoCD.
# This is also the fallback if mgmt is unavailable.
./infrastructure/deploy-clusters.sh --mode single --clusters dev,prod
```

Check dev and prod keep deploying (main apps and branch deployments) with mgmt down.
It stops mgmt for a few minutes, then starts it again and checks nothing was recreated:

```bash
./infrastructure/smoke-tests/resilience/mgmt-down.sh
```

Preview what a cluster gets for an app:

```bash
helm template frontend-dev platform/app-config \
  -f apps/frontend/config.yaml --set environment=dev
```

Check:

```bash
KUBECONFIG=~/.kube/cuddly-disco-mgmt kubectl get applications -n argocd      # <app>-<env>
KUBECONFIG=~/.kube/cuddly-disco-dev  kubectl get applications,applicationsets -n argocd
```
