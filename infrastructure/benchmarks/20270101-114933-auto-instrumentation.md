# Cluster footprint: auto-instrumentation

- Docker host: 8 CPUs, 11.6 GiB memory
- CPU sample window: 15s

## Totals

| Cluster | Provider | Nodes | Memory (MiB) | CPU (m) | Requested CPU (m) | Requested memory (MiB) |
|---|---|---:|---:|---:|---:|---:|
| dev | k3d | 1 | 2693 | 308 | 520 | 684 |
| mgmt | k3d | 1 | 2800 | 555 | 650 | 1788 |
| prod | k3d | 1 | 2560 | 301 | 620 | 812 |
| **All** | | | **8053** | **1164** | **1790** | **3284** |

## dev

| Namespace | Pods | Memory (MiB) | CPU (m) | Requested CPU (m) | Requested memory (MiB) |
|---|---:|---:|---:|---:|---:|
| argocd | 5 | 408.8 | 11.8 | 0.0 | 0.0 |
| observability | 2 | 204.4 | 4.0 | 70.0 | 160.0 |
| istio-system | 2 | 148.2 | 6.9 | 150.0 | 256.0 |
| kube-system | 3 | 115.0 | 11.6 | 200.0 | 140.0 |
| backend | 1 | 83.5 | 30.8 | 50.0 | 64.0 |
| frontend | 1 | 70.2 | 12.6 | 50.0 | 64.0 |
| (node overhead) |  | 1662.9 |  |  |  |

## mgmt

| Namespace | Pods | Memory (MiB) | CPU (m) | Requested CPU (m) | Requested memory (MiB) |
|---|---:|---:|---:|---:|---:|
| observability | 6 | 1180.9 | 276.9 | 350.0 | 1280.0 |
| argocd | 5 | 446.6 | 22.0 | 100.0 | 368.0 |
| kube-system | 3 | 96.6 | 10.8 | 200.0 | 140.0 |
| (node overhead) |  | 1075.5 |  |  |  |

## prod

| Namespace | Pods | Memory (MiB) | CPU (m) | Requested CPU (m) | Requested memory (MiB) |
|---|---:|---:|---:|---:|---:|
| argocd | 5 | 376.8 | 12.4 | 0.0 | 0.0 |
| observability | 2 | 208.9 | 7.0 | 70.0 | 160.0 |
| istio-system | 2 | 168.5 | 6.9 | 150.0 | 256.0 |
| kube-system | 3 | 108.5 | 8.9 | 200.0 | 140.0 |
| backend | 1 | 83.1 | 31.3 | 100.0 | 128.0 |
| frontend | 1 | 58.0 | 10.1 | 100.0 | 128.0 |
| (node overhead) |  | 1556.2 |  |  |  |
