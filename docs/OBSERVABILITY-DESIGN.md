# Observability Design: Honeycomb + OpenTelemetry

**Status:** Draft v4, design only (nothing built yet)
**Date:** 2026-12-26

**Changelog**
- v1: per-cluster pipelines.
- v2: one central pipeline in mgmt.
- v3: layered ArgoCD and k3d; measured capacity; two-branch stack.
- v4: updated for the merged platform layout (`apps/<app>/`, `platform/`, k3d only). Kafka, OpenTelemetry `tail_sampling`, traces only, and a central pipeline in mgmt are decided. Capacity re-measured. Failure behaviour (§5) and sampled counts (§6) tested in a throwaway pipeline.

## 1. Goals

1. One trace per request, from the Istio gateway through Next.js to Flask, including branch deployments (`X-Version: <branch>`).
2. A pipeline that keeps every error, slow request and branch deployment trace, plus 10% of the rest.
3. Known behaviour when part of it breaks: what survives, what is lost, and how much.
4. Counts in Honeycomb that are still right after sampling.
5. Delivered through layered ArgoCD and Terraform, with no secrets in Git.
6. Only the last exporter knows about Honeycomb.

**Not in this piece of work:** logs, metrics, browser telemetry, alerting/SLOs, and a self-hosted backend.

## 2. Decisions

| # | Decision | Outcome | Status |
|---|---|---|---|
| D1 | Kafka | Yes. One single-broker cluster in mgmt (§7 compares one and two) | **Decided**; count is a recommendation |
| D2 | Separate ingest tier | Yes. It is the way in from dev and prod, and the only Kafka producer | Recommended |
| D3 | Tail sampler | OpenTelemetry `tail_sampling`, not Refinery | **Decided** |
| D4 | Where the pipeline runs | Central, in mgmt | **Decided**, unless two Kafka clusters fit comfortably. They don't (§7) |
| D5 | Signals | Traces only | **Decided** |
| D6 | Strimzi and Kubernetes 1.37 | Strimzi 1.4.0 is tested on Kubernetes 1.32–1.37 and supports Kafka 4.3.0–4.4.0 | **Resolved** |
| D7 | Honeycomb environments | Two: `dev` and `prod` | **Open** (recommended) |
| D8 | mgmt runs a workload itself | Yes, as a documented platform exception (§4.2) | **Decided** |
| D9 | Branches | `feature/observability`, then `feature/otel-instrumentation` on top | **Decided** |

## 3. What this builds on

State of `main` at v1.4.0:

| Area | State |
|---|---|
| Clusters | `dev`, `prod`, `mgmt`, plus a standalone `localdev`. Single-node k3d, k3s v1.37.3. Kubeconfigs are `~/.kube/cuddly-disco-<cluster>` |
| Networking | All on the Docker network `cuddly-lab`. Nodes are reachable by container name; a pod in dev resolves `k3d-mgmt-server-0` (checked) |
| Apps | `apps/<app>/` holds the code, `config.yaml` (registration) and `chart/` |
| Platform | `platform/appsets/app-config.yaml` runs on mgmt and renders `platform/app-config` into the `argocd` namespace on dev and prod. Each cluster's own ArgoCD deploys the apps |
| Deletes | Don't cascade from mgmt (`preserveResourcesOnDeletion`, `prune: false`) |
| Branch deployments | Dev only, `<app>-<branch>`, one per labelled PR. Branch frontends call the main `backend` |
| Secrets | `TF_VAR_github_token` becomes a Secret in dev. Honeycomb keys follow the same pattern |
| Ingress | Istio 1.32 gateway only, no sidecars |
| Telemetry | None |

## 4. Architecture

```mermaid
flowchart LR
  subgraph dev["dev"]
    GWd["Istio gateway"] --> FEd["frontend /<br/>frontend-&lt;branch&gt;"] --> BEd["backend"]
    GWd & FEd & BEd -. OTLP .-> AGd["Agent<br/>stamps env=dev<br/>disk queue"]
  end
  subgraph prod["prod"]
    GWp["Istio gateway"] --> FEp["frontend"] --> BEp["backend"]
    GWp & FEp & BEp -. OTLP .-> AGp["Agent<br/>stamps env=prod<br/>disk queue"]
  end
  subgraph mgmt["mgmt / ns observability"]
    IN["Ingest ×2<br/>NodePort 30417"] --> K[("Kafka, 1 broker<br/>otlp_spans<br/>keyed by trace ID")]
    K --> TS["Processor ×2<br/>tail_sampling<br/>set SampleRate<br/>disk queue"]
  end
  AGd -- "OTLP/gRPC<br/>k3d-mgmt-server-0:30417" --> IN
  AGp -- "OTLP/gRPC" --> IN
  TS --> HCd[("Honeycomb dev")]
  TS --> HCp[("Honeycomb prod")]
```

### 4.1 Tiers

All tiers use the upstream `opentelemetry-collector` Helm chart with the contrib image, pinned. The trial used 0.167.0.

| Tier | Where | Kind | Key config |
|---|---|---|---|
| Agent | dev, prod | DaemonSet | `otlp` receiver. `k8sattributes`. `resource` processor sets `deployment.environment` and `k8s.cluster.name`, so an app can't label itself as the wrong environment. `otlp` exporter to `k3d-mgmt-server-0:30417`, queue on disk (`file_storage`) |
| Ingest | mgmt | Deployment ×2, NodePort 30417 | `kafka` exporter, `partition_traces_by_id: true`, **`sending_queue` off**, so an agent only gets an OK once Kafka has the spans |
| Kafka | mgmt | Strimzi, one combined broker/controller | Topic `otlp_spans`, 6 partitions, 24h retention with a size cap, PVC. Reachable only inside mgmt |
| Processor | mgmt | StatefulSet ×2, PVC each | `kafka` receiver with `group_instance_id` set to the pod name, `tail_sampling`, `transform` (sets `SampleRate`), `routing` by environment, one `otlp` exporter per Honeycomb environment with its queue on disk and retries that never give up |

`memory_limiter` goes first in every tier.

**Why trace ID as the Kafka key:** the sampler needs every span of a trace in the same collector. Keying by trace ID puts them on one partition, and one processor owns each partition.

**Why `group_instance_id`:** a processor pod that restarts within the session timeout gets its own partitions back. Without it every restart triggers a rebalance, which can split traces that are in flight.

### 4.2 Fit with layered ArgoCD

The rule is that mgmt hands out config, never runs an app, and isn't a single point of failure.

- **Agents follow the rule.** mgmt puts an agent Application on dev and prod, and each cluster's own ArgoCD deploys it, with the same delete safety as apps.
- **The central tiers are an exception.** mgmt's ArgoCD deploys them into mgmt itself. The exception covers platform infrastructure only and gets written up in `PLATFORM-APPS.md`.
- **mgmt becomes a single point of failure for telemetry, not for apps.** Apps keep running and deploying without it, and agents queue spans on disk until it returns.
- In `--mode single` there is no mgmt, so agents queue and then drop.

## 5. What survives a failure

Two failures matter most: a collector dying while it holds half a trace, and Honeycomb being unreachable.

### 5.1 Trial results

A throwaway pipeline (ingest, one Kafka broker, one processor, and a stand-in for Honeycomb) ran in plain Docker containers. Every trace was an error, so all should be kept. `decision_wait` was 10s. Each result is one run, so read the loss figures as examples, not rates.

| Test | Sent | Arrived | What it shows |
|---|---:|---:|---|
| Processor stopped cleanly | 500 | **500** | On a clean stop the sampler decides early on what it holds. Rollouts are safe |
| Processor killed mid-trace (`kill -9`) | 500 | **417** | 83 traces lost and one arrived missing a span |
| Same, with `message_marking.after: true` | 500 | **383** | The obvious setting doesn't help |
| Kafka rewound after that second kill | 500 | **500** | Everything came back, but the 383 that had already arrived were sent twice |
| Backend down, then processor killed too | 500 | **500** | The processor's disk queue held them |

### 5.2 A collector dies mid-trace

**The catch:** Kafka does not save these traces by default. The sampler accepts spans into memory immediately, so the receiver tells Kafka they are done while they are still waiting for a decision. A crash loses whatever is waiting.

| | Survives | Can be lost |
|---|---|---|
| Processor killed | Everything still in Kafka; traces already decided and in the disk queue | Traces waiting in that processor: up to `decision_wait` worth of its partitions. A trace that straddles the crash can arrive incomplete |
| Processor stopped cleanly | Everything | Nothing in the trial. A trace cut in two by the stop could be judged on half its spans |
| Ingest killed | Anything the agent hasn't had an OK for is resent | Nothing expected; possible duplicates. *Not yet tested* |
| Agent killed | Spans in its disk queue | Spans received but not yet queued, and anything apps send while it is down |

**Design choices:**
- `decision_wait: 10s` rather than the default 30s, to shrink the window. The frontend gives up on the backend after 2s, so 10s is plenty.
- **Recovery is a replay, not automatic.** The spans are still in Kafka, so a one-off consumer with its own consumer group re-reads the crash window and sends it to a separate Honeycomb environment or dataset. Rewinding the main group also works, but sends traces twice and inflates the counts.
- If the main group is ever rewound, it must be idle first. With `group_instance_id` that means waiting out the session timeout after stopping the processor; the trial's first attempt was refused for this reason.
- The sampler has an experimental option to keep waiting traces on disk (`tail_storage`). Not used in v1.

### 5.3 Honeycomb is unreachable

**The catch:** this isn't Kafka's job either. In the trial, consumer lag stayed at 0 for the whole outage: the processor kept reading, sampling and queueing. What saved the traces was the exporter's **disk queue**. With the default in-memory queue, killing the processor would lose them, and the default retry gives up after 5 minutes.

| Outage | Survives | Can be lost |
|---|---|---|
| Honeycomb down, processors healthy | Sampled traces, until the disk queue fills | Traces sampled after it fills |
| Honeycomb down and a processor restarts | Same; the queue is on a PVC | As above, plus the mid-trace window if it crashed |
| Queue fills | Raw spans, for as long as Kafka retains them (replay) | Nothing within retention, if someone replays |

Queue size and Kafka retention set how long an outage we can ride out. Size both from real traffic in phase 3.

### 5.4 What Kafka is actually for

- **All processors down for a while.** Spans wait in Kafka and are read when they return. Only the traces they held in memory are at risk.
- **Replay** after a crash, a full queue or a bad sampling policy.
- **Whole traces per processor**, through the trace ID key.

If Kafka or all of mgmt is down, ingest refuses spans and the agents' disk queues take over. *Not yet tested.*

## 6. Sampling and correct counts

| Policy, in order | Keep | `SampleRate` |
|---|---:|---:|
| `errors`: any span with error status | 100% | 1 |
| `slow`: longer than 500ms | 100% | 1 |
| `branch`: `cuddly_disco.default_version` is `"false"` on any span | 100% | 1 |
| `baseline`: everything else | 10% | 10 |

`cuddly_disco.default_version` arrives through `OTEL_RESOURCE_ATTRIBUTES`, which makes it text. Use a `string_attribute` policy, not a boolean one.

**The problem:** Honeycomb multiplies counts by a `SampleRate` attribute on each span. OpenTelemetry's sampler doesn't set one, so ordinary traffic would look 10 times smaller than it is while errors looked right, and the error rate would be about 10 times too high.

**The fix:** turn on the collector's `processor.tailsamplingprocessor.recordpolicy` feature gate, which records the policy that kept each trace (in the span's scope attributes). A `transform` step then sets the rate for `baseline` only:

```yaml
transform:
  trace_statements:
    - context: span
      statements:
        - set(attributes["SampleRate"], 10) where instrumentation_scope.attributes["tailsampling.policy"] == "baseline"
```

**Trial results:**

| Sent | Kept | Count after weighting |
|---|---|---|
| 2,000 normal | 202 | 2,020 (1% high) |
| 50 errors | 50 | 50 (exact) |
| 40,000 normal | 4,205 | 42,050 (5% high) |

Weighted counts are estimates, so a small error is normal. 5% on the larger run is more than chance alone should give, so phase 3 checks it again.

**Also needed:**
- Apps don't sample (`parentbased_always_on`), or the rate would be wrong twice over.
- Set `decision_cache` sizes so late spans follow the decision already made for their trace, and check that late `baseline` spans still get a `SampleRate`.
- The feature gate could change between releases, so pin the collector version and keep the count check as a test.

## 7. Capacity: one Kafka cluster or two

### 7.1 Measured now

From `infrastructure/benchmarks/20261226-081557-k3d-k8s1.37-layered-argocd.md`, all three clusters running, no branch deployments:

| | Memory used |
|---|---:|
| dev | 1,703 MiB |
| prod | 1,681 MiB |
| mgmt | 1,089 MiB |
| Docker and WSL itself (approx.) | 580 MiB |
| **Total** | **5,053 MiB of 11,872 MiB** |

CPU isn't a constraint: under 1 of 8 cores.

Trial memory at about 1,000 traces a second (3 spans each): Kafka 436–461 MiB with a 512 MiB heap, processor 92 MiB, ingest 62 MiB.

### 7.2 Memory limits

| Component | Limit | One Kafka, in mgmt | Two Kafkas, dev and prod |
|---|---:|---:|---:|
| Agent | 256 MiB | ×2 | ×2 |
| Ingest | 256 MiB | ×2 | none, agents write straight to Kafka |
| Processor | 512 MiB | ×2 | ×2 (one per cluster) |
| Strimzi operator | 384 MiB | ×1 | ×2 |
| Kafka broker | 1,536 MiB | ×1 | ×2 |
| **Total** | | **3,968 MiB** | **5,376 MiB** |

### 7.3 What's left for other experiments

| | One Kafka | Two Kafkas |
|---|---:|---:|
| Expected use (trial figures, Strimzi estimated at 300 MiB) | ~1.2 GiB | ~1.8 GiB |
| Left over on a normal day | **~5.5 GiB** | **~4.9 GiB** |
| Left over if everything hits its limit | **~2.8 GiB** | **~1.4 GiB** |
| Another k3d cluster (1.1–1.7 GiB) still fits in the worst case | Yes, one | At best a bare one |
| Processors per environment | 2, shared | 1, so no spare |
| Honeycomb keys live in | mgmt only | dev and prod |

Giving the two-Kafka layout the same redundancy as the central one (2 ingest and 2 processors per cluster) needs about 7.3 GiB at its limits. That's roughly 0.6 GiB more than the laptop has free.

**Recommendation: one Kafka cluster, in mgmt.** Two would run, but only by dropping redundancy, and the worst case leaves no real room for service mesh, Kratix or multi-region work.

**Raising WSL's memory cap isn't free room.** The laptop has 24 GB, and Windows had only 2.7 GB free with the clusters and trial running. Going from the current ~12 GB cap to 16 GB would mean closing things on the Windows side.

Not measured yet: Strimzi's own use, and everything running as pods. Re-run `measure-footprint.sh` after phases 3 and 5.

## 8. Changes by area

```
platform/
  app-config/                    # existing
  appsets/
    app-config.yaml              # existing
    platform-config.yaml         # NEW: agent Applications for dev and prod
    observability-central.yaml   # NEW: central tiers, deployed to mgmt itself
  observability/                 # NEW
    agent/values{,-dev,-prod}.yaml
    ingest/values.yaml
    processor/values.yaml
    kafka/                       # Strimzi values, Kafka + KafkaNodePool, topic
apps/{frontend,backend}/chart/templates/deployment.yaml   # OTEL_* env
```

- **ArgoCD:** collectors use the upstream chart plus values files from this repo (multi-source Applications). `app-config` assumes a chart in the repo and branch deployments, so agents get their own ApplicationSet.
- **Sync order in mgmt:** Strimzi, then Kafka and the topic, then processor, then ingest.
- **`deploy-clusters.sh`** only applies `app-config.yaml` today. It needs to apply the two new files too, with the same `--git-revision` handling.
- **Terraform:** `infrastructure/mgmt` creates the Honeycomb Secrets from `TF_VAR_honeycomb_api_key_dev` and `_prod`. `infrastructure/modules/istio` adds the tracing provider. The `otel-gateway` Service from v3 is dropped: with Kind gone there is only one hostname, so it goes in the agent's values.
- **Istio gateway:** an `opentelemetry` provider in istiod's `meshConfig` pointing at the local agent, plus a `Telemetry` resource that also records the `X-Version` header. The gateway starts each trace.

**Env added to both app charts** (does nothing until the apps are instrumented):

```yaml
OTEL_SERVICE_NAME: {{ .Values.nameOverride }}
OTEL_EXPORTER_OTLP_ENDPOINT: http://otel-agent.observability.svc:4318
OTEL_RESOURCE_ATTRIBUTES: >-
  service.version={{ .Values.image.tag }},cuddly_disco.version={{ .Values.version.name }},cuddly_disco.default_version={{ .Values.version.isDefault }}
OTEL_TRACES_SAMPLER: parentbased_always_on
```

**App instrumentation** (second branch):
- **Backend:** `opentelemetry-distro`, the OTLP exporter and Flask instrumentation, started with `opentelemetry-instrument`. `app.py` runs with `debug=True`, and its reloader breaks auto-instrumentation, so that moves behind an env var.
- **Frontend:** `instrumentation.ts` with `@vercel/otel`, and `experimental.instrumentationHook` in `next.config.mjs`. The backend call then carries the trace, and the 2s timeout shows as an error.
- **Testing on a branch:** branch frontends call the main `backend`, so point the branch frontend at `backend-<branch>` to see both.

**Honeycomb:** one dataset per service. Branch deployments share their app's dataset and are filtered by `cuddly_disco.version`. The free plan allows 20M events a month.

## 9. Plan

| Phase | Branch | Scope | Done when |
|---|---|---|---|
| 1 | observability | One collector in `localdev`, fed by `telemetrygen` | Test traces show in Honeycomb |
| 2 | observability | Gateway tracing | Real gateway spans show, with `X-Version` |
| 3 | observability | Agents, ingest, Kafka and processors through ArgoCD; secrets; env in charts | dev and prod land in the right place; each sampling policy checked; Honeycomb's count is within a few percent of what was sent |
| 4 | observability | Failure tests on the real clusters | The five tests below pass |
| 5 | otel-instrumentation | Flask and Next.js | One trace from gateway to backend; branch traffic all kept; tests green |
| Later | | Logs, then metrics | |

**Phase 4 failure tests** (scripted next to `smoke-tests/resilience/mgmt-down.sh`):

| Test | Expected |
|---|---|
| Kill a processor mid-trace | Loss no bigger than that processor's `decision_wait` window; replay finds the missing traces |
| Block Honeycomb for 10 minutes and restart a processor cleanly | Nothing lost; counts match |
| Stop all processors cleanly for 5 minutes | Kafka lag grows, then drains; nothing lost |
| Kill an ingest pod | Nothing lost |
| Stop mgmt for 5 minutes | Agents queue on disk, then flush; apps unaffected. Traces in the processors are at risk if mgmt stops hard |

**Merging:** pipeline branch first. After it is squash-merged, rebase the second with `git rebase --onto main <old-parent-tip>`.

## 10. Risks

- **Shared pipeline:** a flood from dev can slow prod's telemetry. `memory_limiter` limits the damage.
- **Single Kafka broker:** losing its volume loses whatever hasn't been read, and the replay window. Accepted for a laptop.
- **OTLP between clusters is unencrypted.** Fine on a local Docker network; a real setup needs TLS and authentication.
- **Sampler features move quickly.** The count fix relies on a feature gate, so pin versions and test.
- **Next.js 14's instrumentation hook is experimental.** Fall back to `@opentelemetry/sdk-node` if needed.

## Sources

[Tail sampling processor](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md) ·
[Kafka receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/receiver/kafkareceiver/README.md) ·
[Kafka exporter](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/kafkaexporter/README.md) ·
[Strimzi versions](https://strimzi.io/downloads/) ·
[Honeycomb sampled data](https://docs.honeycomb.io/manage-data-volume/sample/sampled-data-in-honeycomb/) ·
[Honeycomb pricing](https://www.honeycomb.io/pricing)
