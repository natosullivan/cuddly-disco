# Observability Design: Honeycomb + OpenTelemetry

**Status:** Draft v5, design only (nothing deployed yet; prototype configs in `docs/observability-trial/`)
**Date:** 2027-01-01

**Changelog**
- v1: per-cluster pipelines.
- v2: one central pipeline in mgmt.
- v3: layered ArgoCD and k3d; measured capacity; two-branch stack.
- v4: updated for the merged platform layout (`apps/<app>/`, `platform/`, k3d only). Kafka, OpenTelemetry `tail_sampling`, traces only, and a central pipeline in mgmt are decided. Capacity re-measured. Failure behaviour (§5) and sampled counts (§6) tested in a throwaway pipeline.
- v5: separate dev and prod pipelines that share only the Kafka broker. Ingest tier removed. Kept traces go through a second Kafka topic, which allows a replay of any period without repeats. Crash and outage tests re-run on this layout.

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
| D1 | Kafka | One single-broker cluster in mgmt, shared only to save memory. Everything else is per environment, as if each had its own (§4) | **Decided** |
| D2 | Separate ingest tier | No. Agents write straight to Kafka | **Decided** |
| D3 | Tail sampler | OpenTelemetry `tail_sampling`, not Refinery | **Decided** |
| D4 | Where the pipelines run | mgmt, one per environment | **Decided**. Moving Kafka into dev and prod is the preferred layout if memory ever allows (§7) |
| D5 | Signals | Traces only | **Decided** |
| D6 | Strimzi and Kubernetes 1.37 | Strimzi 1.4.0 is tested on Kubernetes 1.32–1.37 and supports Kafka 4.3.0–4.4.0 | **Resolved** |
| D7 | Honeycomb environments | Two: `dev` and `prod` | **Decided** |
| D8 | mgmt runs a workload itself | Yes, as a documented platform exception (§4.2) | **Decided** |
| D9 | Branches | `feature/observability`, then `feature/otel-instrumentation` on top | **Decided** |
| D10 | Recovering lost traces | A replay job that skips spans already kept (§5.3) | Recommended |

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

Dev and prod each get a complete pipeline: agent, topics, processor and Honeycomb key. **The only thing they share is the Kafka broker**, and only because of memory.

```mermaid
flowchart LR
  subgraph dev["dev"]
    APd["gateway, frontend, backend"] -. OTLP .-> AGd["Agent<br/>disk queue"]
  end
  subgraph prod["prod"]
    APp["gateway, frontend, backend"] -. OTLP .-> AGp["Agent<br/>disk queue"]
  end
  subgraph mgmt["mgmt"]
    subgraph K["Kafka, 1 shared broker"]
      Rd[("dev.otlp_spans")]
      Sd[("dev.sampled_spans")]
      Rp[("prod.otlp_spans")]
      Sp[("prod.sampled_spans")]
    end
    PRd["dev processor<br/>1. sample<br/>2. export"]
    PRp["prod processor<br/>1. sample<br/>2. export"]
  end
  AGd --> Rd --> PRd --> Sd --> PRd
  AGp --> Rp --> PRp --> Sp --> PRp
  PRd --> HCd[("Honeycomb dev")]
  PRp --> HCp[("Honeycomb prod")]
```

### 4.1 Parts

All collectors use the upstream `opentelemetry-collector` Helm chart with the contrib image, pinned. The trial used 0.167.0.

| Part | Where | Kind | Key config |
|---|---|---|---|
| Agent | dev, prod | DaemonSet | `otlp` receiver, `k8sattributes`, and a `resource` processor that sets `deployment.environment` and `k8s.cluster.name`, so an app can't claim the wrong environment. `kafka` exporter to its own `<env>.otlp_spans`, keyed by trace ID, `required_acks: -1`, queue on disk |
| Kafka | mgmt | Strimzi, one combined broker/controller, PVC | Two topics per environment, 6 partitions each, 24h retention with a size cap. `sampled_spans` is kept at least as long as `otlp_spans`, because the replay relies on it |
| Processor | mgmt | One Deployment per environment, 1 replica | Two pipelines in one pod. **Sample:** `<env>.otlp_spans` → `tail_sampling` → set `SampleRate` → `<env>.sampled_spans`. **Export:** `<env>.sampled_spans` → Honeycomb. No volume needed |

`memory_limiter` goes first in the agent and the sample pipeline.

**No ingest tier.** It only kept Kafka private to mgmt. Instead, Strimzi exposes a NodePort listener that advertises `k3d-mgmt-server-0`, and agents connect to that. With one Kafka per environment there would be no ingest tier either, so this matches the layout we'd want.

**Trace ID as the key** puts all of a trace's spans on one partition, so one processor sees the whole trace. That still holds if we add processors later.

**Why a second topic:** `sampled_spans` records what was kept. It lets Kafka hold traces while Honeycomb is down, and it tells the replay what to skip.

**Moving to one Kafka per environment** means deploying the same Kafka and processor files to dev and prod, and changing the broker address. Topics, agents and sampling stay as they are.

### 4.2 Fit with layered ArgoCD

The rule is that mgmt hands out config, never runs an app, and isn't a single point of failure.

- **Agents follow the rule.** mgmt puts an agent Application on dev and prod, and each cluster's own ArgoCD deploys it, with the same delete safety as apps.
- **Kafka and the processors are an exception.** mgmt's ArgoCD deploys them into mgmt itself. The exception covers platform infrastructure only and gets written up in `PLATFORM-APPS.md`.
- **mgmt becomes a single point of failure for telemetry, not for apps.** Apps keep running and deploying without it, and agents queue spans on disk until it returns.
- In `--mode single` there is no mgmt, so agents queue and then drop.

## 5. What survives a failure

### 5.1 Trial results

Each environment had its own agent, topics and processor on one shared broker, running in plain Docker containers with a stand-in for Honeycomb. `decision_wait` was 10s. Unless noted, every trace was an error, so all should be kept.

| Test | Sent | Arrived | Repeats |
|---|---:|---:|---:|
| Processor killed (`kill -9`), run 1 | 1,500 | 1,001 | 0 |
| ...then replayed | | **1,500** | **0** |
| Processor killed, run 2 | 1,500 | 1,001 | 0 |
| ...then replayed | | **1,500** | **0** |
| Same with normal traffic, 10% kept | 6,000 | 392 | 0 |
| ...then replayed | | **597** (about 600 expected) | **0** |
| Honeycomb down, processor killed meanwhile | 600 | **600** | 0 |
| Kafka down, agent killed meanwhile | 600 | **600** | 0 |
| Prod traffic while dev's processor is down | 300 | **300** | 0 |

Before the second topic existed, a clean stop also lost nothing (2,000 of 2,000).

### 5.2 Why a crash loses traces

The sampler holds every trace in memory for `decision_wait` before deciding. It accepts spans straight away, so Kafka is told they are done while they are still waiting. A crash loses the whole waiting room.

**It is a window of time, not a percentage.** In the first trial, 83 of 500 was about 5 seconds of traffic at 17 traces a second. The runs above lost 10 seconds at 50 a second, which is about 500 traces. The same crash during an hour of traffic at that rate would lose the same 500 out of 180,000.

| Option | Result |
|---|---|
| Shorter wait | Halving it to 5s halved the loss (166 traces down to 83). Every trace has to finish within the wait, and the frontend can take over 2s, so 5s is about as low as is sensible |
| `message_marking.after: true` on the sampler's input | No help. The sampler accepts spans before deciding |
| Sampler's disk storage (`tail_storage`) | No help. It wipes its data on startup |
| Rewind Kafka 10s automatically at startup | Worked in one run: 2,000 of 2,000, no repeats. Needs a custom collector image and only covers the last few seconds |
| **Replay job** | **Chosen.** Covers any period and works with the stock collector |

Start with a 5s wait and use the replay for the rest.

### 5.3 Replay without repeats

A Kubernetes Job takes an environment and a time window:

1. Read `<env>.sampled_spans` from the start of the window until now, and note every span in it.
2. Read `<env>.otlp_spans` for the window and drop every span already noted.
3. If the rest of a trace was kept, send its missing spans straight to `sampled_spans` with the same `SampleRate`.
4. Send everything else back through `otlp_spans`, marked as replayed, so the sampler judges it.

- **The window can be generous.** The trial replayed from before the test started, not just the crash.
- **It is safe to run twice.** A second run found nothing new to send for error traffic. For normal traffic it sends the unkept 90% round again, and they are dropped again, because the 10% choice depends only on the trace ID.
- **It fixes half-finished traces.** The one trace cut in two by each crash was completed.
- **Limits:** the window can't go back further than Kafka's retention, and must end at least `decision_wait` ago, or spans still waiting would be sent twice. For the same reason, let one replay finish being sampled before starting another. The finished job should check both.

**Where a repeat is still possible.** The export step tells Kafka a trace is done just after Honeycomb accepts it. A crash in between sends it again. With the default 1s commit interval that repeated 60 traces in one run. At 100ms there were none in four crashes. It can't be ruled out completely, and I found nothing saying Honeycomb removes duplicates.

Prototype: `docs/observability-trial/replay.py`.

### 5.4 Who covers what

| Failure | Covered by | Can still be lost |
|---|---|---|
| Processor crashes | Kafka plus the replay job | Nothing within retention, once someone replays |
| Processor stops cleanly | The sampler decides early | Nothing seen. A trace cut in two could be judged on half its spans |
| Honeycomb unreachable | `sampled_spans`; the export pipeline waits | Nothing until retention runs out |
| Kafka or mgmt down | Each agent's disk queue | Whatever arrives after the queue fills |
| Agent crashes | Its disk queue | Spans received but not yet queued, and anything sent while it is down |
| One environment's processor breaks | Separate processors | The other environment is unaffected |
| Kafka's volume is lost | Nothing | Everything unread, for **both** environments. This is the cost of sharing |

A crash needs someone to notice it. Phase 4 adds a check that compares processor restarts with replays.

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
| 40,000 normal, first layout | 4,205 | 42,050 (5% high) |
| 40,000 normal, current layout | 4,000 | 40,000 (exact) |

Weighted counts are estimates, so a small error is normal. The 5% didn't come back on the current layout. Phase 3 checks counts against Honeycomb itself.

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

Trial memory at about 3,000 spans a second: Kafka 453 MiB with a 512 MiB heap, processor 94 MiB, agent 65 MiB.

### 7.2 Memory limits

| Component | Limit | Shared Kafka in mgmt | One Kafka per environment |
|---|---:|---:|---:|
| Agent | 256 MiB | ×2 | ×2 |
| Processor | 512 MiB | ×2 | ×2 |
| Strimzi operator | 384 MiB | ×1 | ×2 |
| Kafka broker | 1,536 MiB | ×1 | ×2 |
| **Total** | | **3,456 MiB** | **5,376 MiB** |

### 7.3 What's left for other experiments

| | Shared Kafka | One per environment |
|---|---:|---:|
| Expected use (trial figures, Strimzi estimated at 300 MiB) | ~1.1 GiB | ~1.8 GiB |
| Left over on a normal day | **~5.6 GiB** | **~4.9 GiB** |
| Left over if everything hits its limit | **~3.3 GiB** | **~1.4 GiB** |
| Another k3d cluster (1.1–1.7 GiB) in the worst case | Yes | At best a bare one |

**Recommendation: share one Kafka for now.** A second broker and operator would take about 1.9 GiB of the worst-case room. It does fit on a normal day, so it could be switched on for a demo with the other experiments stopped.

**Raising WSL's memory cap isn't free room.** The laptop has 24 GB, and Windows had only 2.7 GB free with the clusters and trial running. Going from the current ~12 GB cap to 16 GB would mean closing things on the Windows side.

Not measured yet: Strimzi's own use, and everything running as pods. Re-run `measure-footprint.sh` after phases 3 and 5.

## 8. Changes by area

```
platform/
  app-config/                    # existing
  appsets/
    app-config.yaml              # existing
    platform-config.yaml         # NEW: agent Applications for dev and prod
    observability-central.yaml   # NEW: Kafka and both processors, deployed to mgmt itself
  observability/                 # NEW
    agent/values{,-dev,-prod}.yaml
    processor/values{,-dev,-prod}.yaml
    kafka/                       # Strimzi values, Kafka + KafkaNodePool, topics per env
    replay/                      # replay job
apps/{frontend,backend}/chart/templates/deployment.yaml   # OTEL_* env
```

- **ArgoCD:** collectors use the upstream chart plus values files from this repo (multi-source Applications). `app-config` assumes a chart in the repo and branch deployments, so agents get their own ApplicationSet.
- **Sync order in mgmt:** Strimzi, then Kafka and the topics, then the processors.
- **`deploy-clusters.sh`** only applies `app-config.yaml` today. It needs to apply the two new files too, with the same `--git-revision` handling.
- **Terraform:** `infrastructure/mgmt` creates the Honeycomb Secrets from `TF_VAR_honeycomb_api_key_dev` and `_prod`. `infrastructure/modules/istio` adds the tracing provider. The `otel-gateway` Service from v3 is dropped: with Kind gone there is only one hostname, so it goes in the agent's values as the Kafka address.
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
| 3 | observability | Agents, Kafka and per-environment processors through ArgoCD; secrets; env in charts | dev and prod land in the right place; each sampling policy checked; Honeycomb's count is within a few percent of what was sent |
| 4 | observability | Replay job, and failure tests on the real clusters | The tests below pass |
| 5 | otel-instrumentation | Flask and Next.js | One trace from gateway to backend; branch traffic all kept; tests green |
| Later | | Logs, then metrics | |

**Phase 4 failure tests** (scripted next to `smoke-tests/resilience/mgmt-down.sh`):

| Test | Expected |
|---|---|
| Kill a processor mid-trace, then replay | Everything back, no repeats |
| Replay the same window twice | Nothing new in Honeycomb |
| Block Honeycomb for 10 minutes and kill a processor | Nothing lost after a replay; counts match |
| Stop mgmt for 5 minutes | Agents queue on disk, then flush; apps unaffected. Replay covers the processors if mgmt stops hard |
| Break dev's processor | Prod unaffected |

**Merging:** pipeline branch first. After it is squash-merged, rebase the second with `git rebase --onto main <old-parent-tip>`.

## 10. Risks

- **Shared broker:** a flood from dev can slow prod or fill the disk. A size cap per topic limits the damage, and Kafka quotas can be added.
- **Single broker:** losing its volume loses unread spans and the replay window for both environments. Accepted for a laptop.
- **Kafka is reachable from dev and prod, unencrypted and without a login.** Fine on a local Docker network; a real setup needs TLS and per-environment users.
- **Export speed:** traces go to Honeycomb without batching, so that Kafka only marks them done once accepted. The trial's stand-in was local; Honeycomb's round trip is longer, so phase 3 checks that export keeps up.
- **Cross-cluster Kafka isn't proven yet.** The trial ran on one Docker network, without Strimzi's NodePort listener. Phase 3 starts there.
- **Sampler features move quickly.** The count fix relies on a feature gate, so pin versions and test.
- **Next.js 14's instrumentation hook is experimental.** Fall back to `@opentelemetry/sdk-node` if needed.

## Sources

[Tail sampling processor](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md) ·
[Kafka receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/receiver/kafkareceiver/README.md) ·
[Kafka exporter](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/kafkaexporter/README.md) ·
[Tail storage extension](https://pkg.go.dev/github.com/open-telemetry/opentelemetry-collector-contrib/extension/tailstorage/pebbletailstorageextension) ·
[Strimzi versions](https://strimzi.io/downloads/) ·
[Honeycomb sampled data](https://docs.honeycomb.io/manage-data-volume/sample/sampled-data-in-honeycomb/) ·
[Honeycomb pricing](https://www.honeycomb.io/pricing)
