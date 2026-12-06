# Observability Design: Honeycomb + OpenTelemetry

**Status:** Draft v3, ready for review
**Feature:** Add Honeycomb observability with OpenTelemetry
**Date:** 2026-12-06

**Changelog**
- v1: per-cluster pipelines.
- v2: one central pipeline in `kind-mgmt`.
- v3: rebased onto layered Argo CD (`feature/layered-argocd`) and k3d; measured capacity; work split into a two-branch stack.

## 1. Goals

1. A single trace for every request, from the Istio gateway through the Next.js server to Flask, including branch deployments (`X-Version: <branch>`).
2. A full, production-shaped telemetry pipeline: agent tier → load-balancing tier → processing (tail-sampling) tier → Honeycomb.
3. **One shared pipeline in `kind-mgmt`** serving dev and prod, to save memory.
4. Optionally, Kafka as a durable buffer at the load-balancing tier.
5. Delivered through the layered Argo CD model and Terraform, with no secrets in Git.
6. Vendor-neutral instrumentation: only the last exporter knows about Honeycomb.

**Non-goals:** a self-hosted backend (no Grafana, Tempo or Prometheus), browser/RUM telemetry, alerting/SLOs (a later phase, done in Honeycomb).

## 2. Delivery: a two-branch stack

```
main
 └─ feature/layered-argocd              (in review: layered Argo CD + branch deployments)
     └─ feature/observability           (this branch: pipeline)
         └─ feature/otel-instrumentation (app instrumentation)
```

| Branch | Scope | Verified with |
|---|---|---|
| `feature/observability` | Agents in dev/prod, central ingest/processor (+ Kafka) in mgmt, Istio gateway tracing, Honeycomb secrets via Terraform, `OTEL_*` env wiring in the app charts (inert until apps are instrumented) | `telemetrygen` (synthetic traces with chosen errors, latency and branches) + real gateway spans |
| `feature/otel-instrumentation` | Flask + Next.js SDKs, Dockerfile changes, tests | Branch deployment in dev (`X-Version: otel-instrumentation`) sending real traces into the proven pipeline |

**Why a stack and not two siblings:** the instrumentation branch depends on the pipeline branch in two ways. It uses the `OTEL_*` env wiring, and it can only be verified end to end once the pipeline exists in dev. Instrumentation only touches `apps/`, so rebases cascading down the stack should be conflict-free.

**Merge order:** bottom-up. After each parent merges (squash), rebase the child with `git rebase --onto main <old-parent-tip>` and retarget its PR to `main`.

## 3. Current state (what this builds on)

| Area | State on `feature/layered-argocd` |
|---|---|
| Clusters | 3 lab clusters + standalone `kind-localdev`, all single-node, **k8s v1.37**. Default provider **k3d** (Kind still supported). Cluster names unchanged: `kind-mgmt`, `kind-dev`, `kind-prod` |
| Networking | Shared Docker network `cuddly-lab` (k3d) or `kind` (Kind). Nodes are reachable by container name: `k3d-<cluster>-server-0` (k3d) / `<cluster>-control-plane` (Kind). mgmt's Argo CD already relies on this (`cluster_endpoint_internal`) |
| GitOps | **Layered Argo CD.** mgmt's `app-config` ApplicationSet renders `k8s/platform/app-config` into each cluster's `argocd` namespace. Each cluster's own Argo CD deploys the apps. Deletes don't cascade from mgmt (`preserveResourcesOnDeletion`, `prune: false`). Stated principle: **mgmt never deploys an app itself and isn't a single point of failure** |
| Versions | Main instance `<app>`. Branch instances `<app>-<branch>` (dev only), routed by `X-Version: <branch>`. Branch backends get their own Service, but frontends call the main `backend` |
| Secrets pattern | `TF_VAR_github_token` → Secret in dev's `argocd` ns. We'll follow the same pattern for Honeycomb keys |
| Ingress | Istio, gateway only, **no sidecars** |
| Telemetry | None |

## 4. Target architecture

**What stays per cluster:** a lightweight **agent** in each of `dev` and `prod`. It has to be local, because it needs the cluster's own pod metadata, pod logs and kubelet stats, and the apps and gateway need a nearby OTLP endpoint.

**What runs in `mgmt`:** everything heavy (the ingest/load-balancing tier, tail sampling, Kafka and the Honeycomb exporters) runs once, in the `observability` namespace.

### 4a. Baseline (no Kafka)

```mermaid
flowchart LR
  subgraph dev["kind-dev"]
    GWd["Istio gateway"] --> FEd["frontend / frontend-&lt;branch&gt;"] --> BEd["backend"]
    GWd & FEd & BEd -. OTLP .-> AGd["Tier 1: agent<br/>DaemonSet<br/>stamps env=dev"]
  end
  subgraph prod["kind-prod"]
    GWp["Istio gateway"] --> FEp["frontend"] --> BEp["backend"]
    GWp & FEp & BEp -. OTLP .-> AGp["Tier 1: agent<br/>DaemonSet<br/>stamps env=prod"]
  end
  subgraph mgmt["kind-mgmt / ns observability"]
    LB["Tier 2: ingest + load balancer<br/>Deployment ×2, NodePort 30417<br/>loadbalancing exporter<br/>(routing_key: traceID)"] --> TS["Tier 3: processor<br/>StatefulSet ×2<br/>tail_sampling → routing<br/>connector (by env)"]
  end
  AGd -- "OTLP/gRPC via<br/>otel-gateway (ExternalName)" --> LB
  AGp -- "OTLP/gRPC" --> LB
  TS -- "key: dev" --> HCd[("Honeycomb env: dev")]
  TS -- "key: prod" --> HCp[("Honeycomb env: prod")]
```

**Reaching mgmt from dev/prod:** the mgmt hostname depends on the provider (`k3d-kind-mgmt-server-0` or `kind-mgmt-control-plane`). Terraform knows which one, so it creates an **`ExternalName` Service `otel-gateway.observability`** in dev and prod pointing at the right host. Agent config then uses a stable in-cluster name, and Git never contains provider-specific hostnames. k3d binds NodePorts directly on the server node (no load-balancer container), so `:30417` is reachable over the Docker network. No new host port mappings are needed.

### 4b. Kafka variant (option)

Tier 2 stays as the ingest point, but uses the **`kafka` exporter with `partition_traces_by_id: true`** instead of the `loadbalancing` exporter. Every span of a trace lands on the same partition, so each tier-3 consumer sees whole traces. Kafka is **only reachable inside mgmt**, so there are no cross-cluster advertised listeners.

```mermaid
flowchart LR
  AG["Agents (dev, prod)"] -- OTLP --> IN["Tier 2: ingest<br/>kafka exporter<br/>partition_traces_by_id"]
  subgraph mgmt["kind-mgmt"]
    IN --> K[("Kafka (Strimzi, KRaft)<br/>otlp_spans / otlp_metrics / otlp_logs")]
    K --> TS["Tier 3: processor<br/>kafka receiver (consumer group)<br/>tail_sampling → routing"]
  end
  TS --> HC[("Honeycomb dev / prod")]
```

| | Load-balancing exporter (4a) | Kafka (4b) |
|---|---|---|
| Trace-complete routing | Yes, consistent hashing on trace ID via the tier-3 headless service | Yes, partitioning by trace ID |
| Survives a tier-3 or Honeycomb outage | Only the in-memory retry queue | Yes, retained on disk; consumers catch up |
| Replay / extra consumers | No | Yes |
| Rebalancing | Ring changes, so traces split briefly | Consumer-group rebalance, so a brief pause |
| Extra footprint | none (tier 2 exists anyway) | ~1.25 GiB req |
| Ops complexity | Low | Medium (operator, CRDs, storage, topics) |

### 4c. Fit with the layered Argo CD principles

The layered model says mgmt **deploys config, never apps**, and **isn't a single point of failure**. The central pipeline breaks both, deliberately:

| Principle | How this design handles it |
|---|---|
| mgmt never deploys an app itself | **Exception: platform infrastructure.** The central pipeline is the first workload mgmt's own Argo CD deploys into mgmt (`in-cluster`). Documented in `PLATFORM-APPS.md` as a platform exception; team apps are unchanged |
| Agents follow the layered model | Yes. mgmt renders agent Applications into dev/prod `argocd`, and each cluster's Argo CD deploys its agent. Same delete-safety (`preserveResourcesOnDeletion`, `prune: false`) |
| mgmt isn't a single point of failure | **Accepted for telemetry only.** Apps keep running and deploying without mgmt. Telemetry is buffered in each agent's disk queue (`file_storage`) and flushed when mgmt returns; data is dropped only once the queue fills. In `--mode single` (no mgmt), agents buffer, then drop |
| Fallback if that's not acceptable | Hybrid: agents fail over straight to Honeycomb (`failover` connector). Costs Honeycomb keys in dev/prod and loses tail sampling during the outage. **Not proposed for v1** |

### 4d. Central vs per-cluster (summary from v2)

| | Per-cluster | **Central in mgmt** |
|---|---|---|
| Memory req (no Kafka) | ~1.8 GiB | **~1.0 GiB** |
| Kafka covering dev + prod | ~3.8 GiB (2 brokers) | **~2.3 GiB (1 broker)** |
| Honeycomb keys live in | dev + prod | **mgmt only** |
| Blast radius | One env | Both envs' telemetry (buffered) |
| Noisy neighbour | Isolated | Shared tier 3; `memory_limiter` + per-env routing |
| Cross-cluster traffic | None | Plaintext OTLP on the Docker bridge (lab-acceptable; prod would add TLS + `bearertokenauth`) |

## 5. Components

### 5.1 Instrumentation (branch 2: `feature/otel-instrumentation`)

**Backend (Flask)**
- Add `opentelemetry-distro`, `opentelemetry-exporter-otlp`, `opentelemetry-instrumentation-flask` and `opentelemetry-instrumentation-logging`.
- `CMD ["opentelemetry-instrument", "python", "app.py"]`. Gate `debug=True` on an env var (the reloader breaks auto-instrumentation). Add one custom span attribute in `get_message`.

**Frontend (Next.js 14)**
- `instrumentation.ts` with `@vercel/otel`, and `experimental.instrumentationHook: true` in `next.config.mjs`.
- The server-side `fetch` is auto-instrumented and injects `traceparent`. The 2s timeout abort shows up as an error span.

**Branch-deployment caveat for verification:** branch frontends call the main `backend`, so a backend branch instance gets no traffic through the gateway. Verify backend instrumentation either by deploying both apps' branch instances and pointing the branch frontend at `backend-<branch>`, or with a port-forward. The instrumentation PR touches both apps, so both get branch builds.

### 5.2 Env wiring (branch 1, inert until branch 2)

Added to both app charts' Deployment templates, derived from values the platform already sets:

```yaml
OTEL_SERVICE_NAME: {{ .Values.nameOverride }}                  # frontend / backend
OTEL_EXPORTER_OTLP_ENDPOINT: http://otel-agent.observability.svc:4318
OTEL_RESOURCE_ATTRIBUTES: >-
  service.version={{ .Values.image.tag }},
  cuddly_disco.version={{ .Values.version.name }},
  cuddly_disco.default_version={{ .Values.version.isDefault }}
OTEL_TRACES_SAMPLER: parentbased_always_on
```

`deployment.environment` and `k8s.cluster.name` are **not** set by apps. Agents stamp them, so apps can't mislabel prod traffic as dev.

**Istio gateway** (branch 1): an `opentelemetry` extension provider in istiod `meshConfig` (`infrastructure/modules/istio`) pointing at the local agent, plus a `Telemetry` resource. The gateway becomes the trace root, with the route and `X-Version` header visible.

### 5.3 Collector tiers

All tiers use the upstream `opentelemetry-collector` Helm chart with the **contrib** image. I recommend the plain chart over the OTel Operator, since we instrument in code.

| Tier | Where | Kind | Replicas | Key config |
|---|---|---|---|---|
| 1. Agent | dev, prod | DaemonSet | 1 per node | `otlp` receiver; `memory_limiter`, `k8sattributes`, `resourcedetection`; **`resource` processor upserts `deployment.environment` / `k8s.cluster.name`**; `otlp` exporter → `otel-gateway.observability:30417` with `sending_queue` on `file_storage` (hostPath); later: `filelog`, `kubeletstats` |
| 2. Ingest / LB | mgmt | Deployment, NodePort `30417` gRPC / `30418` HTTP | 2 | `otlp` receiver; `loadbalancing` exporter (`routing_key: traceID`, `resolver.k8s` → tier-3 headless svc) in 4a, or `kafka` exporter in 4b. Metrics and logs bypass tail sampling |
| 3. Processor | mgmt | StatefulSet + headless svc | 2 | `tail_sampling` → `routing` connector on `deployment.environment` → `otlp/honeycomb-dev`, `otlp/honeycomb-prod` (`api.honeycomb.io:443`, `x-honeycomb-team` from Secrets); `batch`, `transform`/`redaction` |

**Proposed tail-sampling policy** (most specific first):
1. Keep 100% of traces with an error status.
2. Keep 100% of traces slower than 500ms (catches the 2s backend timeout).
3. Keep 100% of **branch-deployment traffic** (`cuddly_disco.default_version = false` on any span). A branch frontend calling the main backend is still one trace, so the whole trace is kept.
4. Keep 10% of everything else.

> ⚠️ **Honeycomb count accuracy:** Honeycomb reweights counts using a `SampleRate` attribute. OTel `tail_sampling` doesn't set one, so policy-4 traffic would be under-counted about 10×. Either tag that branch with `SampleRate=10` in tier 3, or use Honeycomb **Refinery** instead (D3).

### 5.4 Honeycomb layout

- Two **environments**, `dev` and `prod`, each with its own ingest key, held **only in mgmt**.
- Datasets come from `service.name`: `frontend`, `backend`, `istio-ingressgateway`. Branch instances share their app's dataset and are filtered by `cuddly_disco.version`. Metrics go to `k8s-metrics` via `x-honeycomb-dataset`.
- Free tier (~20M events/month) is plenty.

### 5.5 GitOps layout

```
k8s/
  argocd-appsets/
    app-config.yaml                     # existing (team apps)
    platform-config.yaml                # NEW (mgmt): agent config → kind-dev, kind-prod
                                        #   (same layered pattern + delete safety as app-config)
    observability-central.yaml          # NEW (mgmt): central tier → in-cluster (platform exception)
  platform/
    app-config/                         # existing
    observability/                      # NEW
      agent/values{,-dev,-prod}.yaml
      central/
        ingest-values.yaml
        processor-values.yaml
        kafka/                          # only if 4b approved
          strimzi-operator-values.yaml
          kafka-cluster.yaml            # Kafka + KafkaNodePool (KRaft, single combined node)
          topics.yaml
  team-apps/{frontend,backend}/templates/deployment.yaml   # + OTEL_* env (§5.2)
```

- Platform components use Argo CD **multi-source** Applications: the upstream chart plus values files from this repo. That's why they get their own `platform-config` instead of reusing `app-config`, which assumes an in-repo chart and branch deployments.
- **Sync waves (mgmt central):** Strimzi operator (0) → Kafka + topics (1) → processor (2) → ingest (3). Agents can sync in any order thanks to their disk queue.
- **Terraform:**
  - `infrastructure/mgmt` creates `honeycomb-dev` / `honeycomb-prod` Secrets from `TF_VAR_honeycomb_api_key_dev` / `_prod` (the same pattern as `TF_VAR_github_token`).
  - `infrastructure/{dev,prod}` creates the `otel-gateway` ExternalName Service from the provider-aware mgmt hostname.
  - `infrastructure/modules/istio` adds the tracing provider.
- **`measure-footprint.sh`**: re-run after each phase, and commit benchmarks alongside the existing ones.
- **`kind-localdev`** (no mgmt): an all-in-one collector via `helm install`, for fast iteration.

## 6. Resource requirements

Estimates for new components only. Requests are what the scheduler reserves. Limits are the worst case.

| Component | Where | Replicas | CPU req | Mem req | Mem limit |
|---|---|---|---|---|---|
| Agent | dev + prod | 1 + 1 | 2 × 100m | 2 × 128Mi | 2 × 256Mi |
| Ingest / LB | mgmt | 2 | 2 × 50m | 2 × 128Mi | 2 × 256Mi |
| Processor | mgmt | 2 | 2 × 100m | 2 × 256Mi | 2 × 512Mi |
| **Pipeline total (4a)** | | | **500m** | **~1.0 GiB** | **~2.0 GiB** |
| Strimzi operator | mgmt | 1 | 200m | 256Mi | 384Mi |
| Kafka broker+controller (KRaft, heap 512m), 5–10 Gi PVC | mgmt | 1 | 500m | 1 GiB | 1.5 GiB |
| **Kafka add-on (4b)** | | | **+700m** | **+1.25 GiB** | **+1.9 GiB** |
| Kafka HA instead (3 nodes) | mgmt | 3 | +1 CPU | +2 GiB more | +3 GiB more |

Plus SDK overhead in app pods (branch 2): about 20–50Mi each. The frontend's 128Mi limit may need 192–256Mi; I'll measure with `measure-footprint.sh`.

## 7. Current capacity (measured)

From `infrastructure/benchmarks/20261206-104401-k3d-k8s1.37.md` (3 clusters, multi mode, k3d, right-sized):

| | Memory used | CPU used | Requested CPU | Requested memory |
|---|---|---|---|---|
| kind-mgmt | 1,280 MiB | 199m | 300m | 508 MiB |
| kind-dev | 1,894 MiB | 279m | 550m | 652 MiB |
| kind-prod | 1,827 MiB | 273m | 550m | 652 MiB |
| **Total** | **5,001 MiB** | **751m** | **1,400m** | **1,812 MiB** |
| Docker host | 11.6 GiB | 8 CPU | | |

**Headroom: ~6.6 GiB of memory, ~7.2 CPU.** Memory is the constraint. Most current usage is per-node overhead (~1–1.5 GiB per k3s node), not pods.

| Scenario | Mem req | Mem limit | Used + limit vs 11.6 GiB |
|---|---|---|---|
| **E. Central, no Kafka** | ~1.0 GiB | ~2.0 GiB | ~6.9 GiB ✅ comfortable |
| **F. Central + single-broker Kafka** | ~2.3 GiB | ~3.9 GiB | ~8.8 GiB ✅ fits, ~2.8 GiB spare |
| G. Central + 3-broker Kafka | ~4.3 GiB | ~6.9 GiB | ~11.8 GiB ❌ needs the WSL bump |

If more room is needed, raise the WSL2 cap (`memory=16GB` in `%UserProfile%\.wslconfig`, +4.4 GiB).

## 8. Decisions

| # | Decision | Recommendation | Status |
|---|---|---|---|
| D1 | Kafka at the LB tier? | Single broker in mgmt (scenario F) | Open |
| D2 | Separate ingest tier? | Yes: the cross-cluster entry point and the Kafka producer | Open |
| D3 | Tail sampler | OTel `tail_sampling` + `SampleRate` fix; Refinery fallback | Open |
| D4 | Pipeline placement | Central in mgmt | **Agreed** |
| D5 | Logs and metrics scope | Traces first, then logs; k8s metrics last | Open |
| D6 | Node image / Strimzi compatibility | k8s 1.37 now. Confirm Strimzi's supported range at implementation | Likely resolved |
| D7 | Honeycomb environments | Two (dev, prod) | Open |
| D8 | Platform exception for mgmt | Central tier deployed by mgmt into mgmt; documented in `PLATFORM-APPS.md` | Open |
| D9 | Branch structure | Stack: layered-argocd → observability → otel-instrumentation | **Agreed** |

## 9. Phased plan

| Phase | Branch | Scope | Exit criteria |
|---|---|---|---|
| 1 | observability | All-in-one collector in `kind-localdev`, fed by `telemetrygen` | Synthetic traces in Honeycomb |
| 2 | observability | Istio gateway tracing | Real gateway spans in Honeycomb; `X-Version` visible |
| 3 | observability | Agents + central ingest/processor via Argo CD; Terraform secrets + ExternalName; env wiring in charts | dev and prod land in separate Honeycomb envs; kill a processor pod and traces stay whole; tail-sampling policies verified with `telemetrygen` |
| 4 | observability | Kafka variant (if D1) | Stop processors for 5 minutes, restart, and no spans are lost |
| 5 | observability | Resilience | Stop mgmt for 5 minutes; agent queues flush after |
| 6 | otel-instrumentation | Flask + Next.js SDKs; branch-deploy in dev | One trace gateway → frontend → backend; branch traffic kept at 100%; tests green |
| 7 | later | Logs (filelog + trace correlation), then k8s metrics | Click from a trace to its logs |

Run `measure-footprint.sh` at the end of phases 3, 4 and 6.

## 10. Risks

- **mgmt becomes critical for telemetry**, an accepted exception to the layered principle (§4c). Bounded by the agent queue size.
- **Provider-specific hostnames.** Handled by Terraform-created ExternalName Services; must work for both k3d and Kind.
- **Memory pressure** on a single WSL VM. `memory_limiter` is mandatory in every tier.
- **The Next 14 instrumentation hook is experimental.** Fall back to `@opentelemetry/sdk-node` if `@vercel/otel` misbehaves under standalone output.
- **Stack churn**: changes to `layered-argocd` during review mean rebasing both branches. Low risk while they don't overlap (we add files under `k8s/platform/observability/` and touch app Deployment templates).
