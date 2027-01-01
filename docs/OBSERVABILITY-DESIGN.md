# Observability Design: Honeycomb + OpenTelemetry

**Status:** v6. Phases 2–4 built, installed from scratch and sending traces to Honeycomb. Phase 5 traces the frontend and backend, switched on in each app's `config.yaml`. The failure tests use a stand-in for Honeycomb
**Date:** 2027-01-01

**Changelog**
- v1: per-cluster pipelines.
- v2: one central pipeline in mgmt.
- v3: layered ArgoCD and k3d; measured capacity; two-branch stack.
- v4: updated for the merged platform layout (`apps/<app>/`, `platform/`, k3d only). Kafka, OpenTelemetry `tail_sampling`, traces only, and a central pipeline in mgmt are decided. Capacity re-measured. Failure behaviour (§5) and sampled counts (§6) tested in a throwaway pipeline.
- v5: separate dev and prod pipelines that share only the Kafka broker. Ingest tier removed. Kept traces go through a second Kafka topic, which allows a replay of any period without repeats. Crash and outage tests re-run on this layout.
- v6: pipeline built. Results from the real clusters (§5.1), measured memory (§7).
- v7: app auto-instrumentation (§8.1).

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
| D10 | Recovering lost traces | A replay job that skips spans already kept (§5.3) | **Decided** |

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

### 5.1 Test results

From `infrastructure/smoke-tests/resilience/telemetry-pipeline.sh`, run against dev, prod and mgmt with `decision_wait` at 5s and a stand-in for Honeycomb that takes 200ms to answer, like the real one from Sydney. Unless noted, every trace was an error, so all should be kept.

| Test | Sent | Arrived | Repeats |
|---|---:|---:|---:|
| Dev's processor killed (`kill -9`) | 1,500 | 1,233 | 17 |
| ...then replayed | | **1,500** | **no more** |
| ...then replayed again | | **1,500** | **no more** |
| Prod during that crash | 600 | **600** | 0 |
| Processor killed, normal traffic, 10% kept | 6,000 | 499 | 0 |
| ...then replayed | | **606** | **0** |
| Honeycomb down, processor killed meanwhile | 600 | **600** | 0 |
| mgmt stopped, then started again | 600 | **600** | 0 |

The 17 repeats came from the crash itself, before any replay (§5.3). With no Honeycomb key, or a wrong one, kept traces wait in Kafka. The processor needs a restart to pick up a new key.

### 5.2 Why a crash loses traces

The sampler holds every trace in memory for `decision_wait` before deciding. It accepts spans straight away, so Kafka is told they are done while they are still waiting. A crash loses the whole waiting room.

**It is a window of time, not a percentage.** In the first trial, 83 of 500 was about 5 seconds of traffic at 17 traces a second. With a 10s wait at 50 traces a second, a crash lost about 500. With 5s it lost 233. The same crash during an hour of that traffic would lose the same 233 out of 180,000.

| Option | Result |
|---|---|
| Shorter wait | Halving it to 5s halved the loss (166 traces down to 83). Every trace has to finish within the wait, and the frontend can take over 2s, so 5s is about as low as is sensible |
| `message_marking.after: true` on the sampler's input | No help. The sampler accepts spans before deciding |
| Sampler's disk storage (`tail_storage`) | No help. It wipes its data on startup |
| Rewind Kafka 10s automatically at startup | Worked in one run: 2,000 of 2,000, no repeats. Needs a custom collector image and only covers the last few seconds |
| **Replay job** | **Chosen.** Covers any period and works with the stock collector |

The wait is 5s, and the replay covers the rest.

### 5.3 Replay without repeats

A Kubernetes Job takes an environment and a time window:

1. Read `<env>.sampled_spans` from the start of the window until now, and note every span in it.
2. Read `<env>.otlp_spans` for the window and drop every span already noted.
3. If the rest of a trace was kept, send its missing spans straight to `sampled_spans` with the same `SampleRate`.
4. Send everything else back through `otlp_spans`, marked as replayed, so the sampler judges it.

- **The window can be generous.** The tests replay 5 minutes to recover 5 seconds.
- **It is safe to run twice.** A second run found nothing new to send for error traffic. For normal traffic it sends the unkept 90% round again, and they are dropped again, because the 10% choice depends only on the trace ID.
- **It fixes half-finished traces.** In the Docker trial, the one trace each crash cut in two was completed.
- **Limits:** the window can't go back further than Kafka's 24h retention. The job waits for the sampler to catch up before it starts and again before it finishes, and only one can run per environment, because spans still being decided would look lost.

**Where a repeat is still possible.** The export step tells Kafka a trace is done just after Honeycomb accepts it. A crash in between sends it again. It can't be ruled out completely, and I found nothing saying Honeycomb removes duplicates, so the aim is to keep it small:

- Progress is saved every 100ms, the lowest the collector allows, and each fetch is kept to a message or two.
- **Each message holds up to 50 spans.** At 200, one crash repeated 67 three-span traces, which is exactly one message. At 50, one repeated 17, again one message. Smaller messages would repeat less but send slower.

Run it with `platform/observability/replay/replay.sh dev 15m`. Add `--dry-run` to only count what's missing.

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

A crash needs someone to notice it. That check isn't built yet: for now, look for processor restarts.

## 6. Sampling and correct counts

| Policy, in order | Keep | `SampleRate` |
|---|---:|---:|
| `health-probes`: requests to `/api/health` | 0% | |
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

On the clusters, runs of 5,000 to 6,000 came out 3% high to 8% low, and a run of 60,000 kept 9.95%. The sampler's own hash predicts those exact numbers, so the gap is chance: weighted counts are estimates, and small samples are noisy. Still to check against Honeycomb itself.

**Also needed:**
- Apps don't sample (`parentbased_always_on`), or the rate would be wrong twice over.
- Set `decision_cache` sizes so late spans follow the decision already made for their trace, and check that late `baseline` spans still get a `SampleRate`.
- The feature gate could change between releases, so pin the collector version and keep the count check as a test.

## 7. Capacity: one Kafka cluster or two

### 7.1 Measured

From `infrastructure/benchmarks/`, all three clusters running, no branch deployments:

| | Before (26 Dec) | With the pipeline (1 Jan) |
|---|---:|---:|
| dev | 1,703 MiB | 2,241 MiB |
| prod | 1,681 MiB | 2,043 MiB |
| mgmt | 1,089 MiB | 2,682 MiB |
| Docker and WSL itself (approx.) | 580 MiB | 580 MiB |
| **Total of 11,872 MiB** | **5,053 MiB** | **7,546 MiB** |
| **Free** | **~6.7 GiB** | **~4.2 GiB** |

The pipeline's own pods use about 1.6 GiB. The rest of the increase is ArgoCD and the k3s nodes doing more, measured soon after the failure tests. CPU isn't a constraint: about 1 of 8 cores.

### 7.2 Memory limits

| Component | Limit | Shared Kafka in mgmt | One Kafka per environment |
|---|---:|---:|---:|
| Agent | 256 MiB | ×2 | ×2 |
| Processor | 512 MiB | ×2 | ×2 |
| Strimzi operator | 384 MiB | ×1 | ×2 |
| Kafka broker | 1,536 MiB | ×1 | ×2 |
| **Total** | | **3,456 MiB** | **5,376 MiB** |

### 7.3 What's left for other experiments

| | Shared Kafka (built) | One per environment (estimate) |
|---|---:|---:|
| Free on a normal day | **~4.2 GiB** | **~3.3 GiB** |
| Free if every part of the pipeline hits its limit | **~2.4 GiB** | **~0.6 GiB** |
| Another k3d cluster (1.1–1.7 GiB) in the worst case | Yes | No |

The earlier estimate for a normal day was 5.6 GiB, so the pipeline costs more than expected. **Sharing one Kafka is still the right call for now.**

**Raising WSL's memory cap isn't free room.** The laptop has 24 GB, and Windows had only 2.7 GB free with the clusters and trial running. Going from the current ~12 GB cap to 16 GB would mean closing things on the Windows side.

## 8. Changes by area

```
platform/
  app-config/                    # existing: team apps
  platform-config/               # agent and operator Applications for dev and prod
  appsets/
    app-config.yaml              # existing
    platform-config.yaml         # puts platform-config on dev and prod
    observability-central.yaml   # Strimzi, Kafka and both processors, in mgmt itself
  observability/
    agent/values{,-dev,-prod}.yaml
    operator/values.yaml         # OpenTelemetry Operator, and the settings every app gets
    processor/values{,-dev,-prod}.yaml
    kafka/                       # broker, topics, Strimzi values
    replay/                      # replay.sh and the script it runs as a Job
infrastructure/smoke-tests/resilience/telemetry-pipeline.sh   # failure tests
```

- **ArgoCD:** collectors use the upstream chart plus values files from this repo (multi-source Applications). `app-config` assumes a chart in the repo and branch deployments, so agents get their own ApplicationSet.
- **Sync order in mgmt:** any order works. Kafka retries until Strimzi is ready, and the processors wait for the topics.
- **`deploy-clusters.sh`** applies the two new files too, with the same `--git-revision` handling.
- **Terraform:** `infrastructure/mgmt` creates the Honeycomb Secrets from `TF_VAR_honeycomb_api_key_dev` and `_prod`. `infrastructure/modules/istio` adds the tracing provider. The `otel-gateway` Service from v3 is dropped: with Kind gone there is only one hostname, so it goes in the agent's values as the Kafka address.
- **Istio gateway:** an `opentelemetry` provider in istiod's `meshConfig` pointing at the local agent, plus a `Telemetry` resource that also records the `X-Version` header. The gateway starts each trace.

**Honeycomb:** one dataset per service. Branch deployments share their app's dataset and are filtered by `cuddly_disco.version`. The free plan allows 20M events a month.

### 8.1 Auto-instrumentation

An app turns it on in its platform definition, `apps/<app>/config.yaml`:

```yaml
autoInstrumentation:
  enabled: true
  language: nodejs     # or python
```

`platform/app-config` turns that into pod annotations, and the OpenTelemetry Operator on dev and prod injects the SDK when the pod starts. App code and images don't change. How to use it is in [Platform Apps](./PLATFORM-APPS.md#auto-instrumentation).

- **What a page view looks like:** 14 spans. Two from the gateway, 11 from the frontend (Next.js adds its own detail) and one from the backend.
- **Branch traffic:** the platform sets `cuddly_disco.default_version` to `"false"` on branch pods, which the `branch` policy keeps.
- **Health probes are dropped.** Python's are excluded in the SDK (`OTEL_PYTHON_FLASK_EXCLUDED_URLS`). Node.js has no such setting, so the sampler has a `drop` policy for `/api/health`.
- **One set of SDK settings for all apps:** sampling off, traces only, HTTP to the local agent.
- **The webhook certificate** comes from the chart rather than cert-manager, to save memory. The chart makes a new one on every render, so ArgoCD is told to ignore changes to it.
- **A pod created while the operator is down isn't traced** until it restarts. The alternative, refusing to start it, would let a tracing problem take the apps down.

Tested on dev and prod on 1 January 2027, with one page view at a time:

| Traffic | Sent | Complete, gateway to backend | Kept |
|---|---:|---:|---|
| dev, main | 300 | 300 | 24 slow, and 28 of the other 276 (10%) |
| dev, branch | 40 | 40 | 40 |
| prod | 100 | 100 | 4 slow, and 7 of the other 96 (7%) |

**Memory:** about 190 MiB in total: the operators use about 90, and the four app pods grew by about 100. The laptop had 3.2 GiB free afterwards, down from 4.2, but most of that drop is the k3s nodes growing over an afternoon of load and failure tests, not tracing.

**CPU:** in dev, where the frontend is limited to a tenth of a CPU, tracing cut it from 3.7 to 3.0 page views a second with three users at once. With ten at once it fails its health checks and restarts, with or without tracing.

## 9. Plan

| Phase | Branch | Scope | Done when |
|---|---|---|---|
| 1 | observability | One collector in `localdev`, fed by `telemetrygen` | Skipped: went straight to the real clusters |
| 2 | observability | Gateway tracing | Real gateway spans show, with `X-Version` |
| 3 | observability | Agents, Kafka and per-environment processors through ArgoCD; secrets | dev and prod land in the right place; each sampling policy checked |
| 4 | observability | Replay job, and failure tests on the real clusters | The tests below pass |
| 5 | otel-instrumentation | Auto-instrumentation, switched on per app in `config.yaml` | One trace from gateway to backend; branch traffic all kept; tests green |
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
- **Export speed:** each Kafka partition sends one message per round trip to Honeycomb, about 200ms from Sydney. Messages used to hold about one span each, and a burst of real traffic queued up at around 6 spans a second. With up to 50 spans in each, six partitions allow about 1,500 a second in theory. The same delay is now part of the failure tests. Nothing is lost when it falls behind: spans wait in Kafka.
- **mgmt's ArgoCD needs more memory.** Its controller ran out at 512 MiB once it also managed the pipeline. The limit is now 1 GiB.
- **Sampler features move quickly.** The count fix relies on a feature gate, so pin versions and test.

## Sources

[Tail sampling processor](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/processor/tailsamplingprocessor/README.md) ·
[Kafka receiver](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/receiver/kafkareceiver/README.md) ·
[Kafka exporter](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/main/exporter/kafkaexporter/README.md) ·
[Tail storage extension](https://pkg.go.dev/github.com/open-telemetry/opentelemetry-collector-contrib/extension/tailstorage/pebbletailstorageextension) ·
[Strimzi versions](https://strimzi.io/downloads/) ·
[Honeycomb sampled data](https://docs.honeycomb.io/manage-data-volume/sample/sampled-data-in-honeycomb/) ·
[Honeycomb pricing](https://www.honeycomb.io/pricing)
