# Team Applications

Each folder here is one app: a Helm chart plus `config.yaml`, the app's registration.
The mgmt cluster reads every `config.yaml` and puts the app's ArgoCD config onto each
cluster it lists; that cluster's own ArgoCD then deploys the chart.

Full details (architecture, naming, branch deployments, deletes): **[docs/PLATFORM-APPS.md](../../docs/PLATFORM-APPS.md)**

## Layout

```
k8s/team-apps/<app>/
├── config.yaml        # Registration: name, namespace, environments, branchDeployments
├── Chart.yaml
├── values.yaml        # Base values (nameOverride: <app>, version.*, image, ...)
├── values-dev.yaml    # Dev overrides (image tag updated by CI on release)
├── values-prod.yaml   # Prod overrides (image tag updated by the manual prod promotion)
└── templates/
```

## Adding an App

1. Copy an existing app: `cp -r k8s/team-apps/frontend k8s/team-apps/<app>`
2. Edit `config.yaml` (`name`, `namespace`, `environments`, `branchDeployments`)
3. Edit `Chart.yaml` and `values.yaml` (`teamName`, `nameOverride`, `namespace.name`, image)
4. Check it renders:
   ```bash
   helm template <app> k8s/team-apps/<app> -f k8s/team-apps/<app>/values-dev.yaml
   helm template <app>-dev k8s/platform/app-config -f k8s/team-apps/<app>/config.yaml --set environment=dev
   ```
5. Commit and push. mgmt creates `<app>-dev` / `<app>-prod`, and dev/prod each get an Application named `<app>`.

## Instances

| Instance | Where | Name | Access |
|---|---|---|---|
| Main | every environment in `config.yaml` | `<app>` | no header |
| Branch | dev only, per labelled PR | `<app>-<branch>` | `X-Version: <branch>` |
