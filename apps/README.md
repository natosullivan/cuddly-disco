# Apps

Each folder here is one app, with everything about it in one place: its code and
Dockerfile, its Helm chart (`chart/`) and `config.yaml`, the app's registration.
The mgmt cluster reads every `config.yaml` and puts the app's ArgoCD config onto each
cluster it lists; that cluster's own ArgoCD then deploys the chart.

Full details (architecture, naming, branch deployments, deletes): **[docs/PLATFORM-APPS.md](../docs/PLATFORM-APPS.md)**

## Layout

```
apps/<app>/
├── config.yaml          # Registration: name (= folder name), namespace, environments, branchDeployments
├── Dockerfile           # Built from this folder; .dockerignore keeps chart/ and config.yaml out
├── ...                  # App code and tests
└── chart/
    ├── Chart.yaml
    ├── values.yaml      # Base values (nameOverride: <app>, version.*, image, ...)
    ├── values-dev.yaml  # Dev overrides (image tag updated by CI on release)
    ├── values-prod.yaml # Prod overrides (image tag updated by the manual prod promotion)
    └── templates/
```

A PR that changes anything in the folder gets a branch deployment (if enabled). A PR
that only changes `chart/` or `config.yaml` skips the app's code tests; the Helm checks
still run.

## Adding an App

1. Create `apps/<app>/` with the app code and a Dockerfile (plus a `.dockerignore` for `chart` and `config.yaml`)
2. Copy a chart: `cp -r apps/backend/chart apps/<app>/chart`, then edit `Chart.yaml` and `values.yaml` (`nameOverride`, `namespace.name`, image)
3. Copy and edit `config.yaml` (`name` must match the folder name)
4. Check it renders:
   ```bash
   helm template <app> apps/<app>/chart -f apps/<app>/chart/values-dev.yaml
   helm template <app>-dev platform/app-config -f apps/<app>/config.yaml --set environment=dev
   ```
5. Commit and push. mgmt creates `<app>-dev` / `<app>-prod`, and dev/prod each get an Application named `<app>`.

## Instances

| Instance | Where | Name | Access |
|---|---|---|---|
| Main | every environment in `config.yaml` | `<app>` | no header |
| Branch | dev only, per labelled PR | `<app>-<branch>` | `X-Version: <branch>` |
