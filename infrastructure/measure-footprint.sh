#!/bin/bash

# Cluster Footprint Measurement Tool
# Captures CPU/memory usage and resource requests for every local Kind or k3d
# cluster, broken down per namespace, so optimizations can be compared
# against a baseline.
#
# Usage:
#   ./measure-footprint.sh                 # label defaults to "baseline"
#   ./measure-footprint.sh k3d-swap        # custom label for the run
#   INTERVAL=30 ./measure-footprint.sh     # CPU sampling window (default 15s)
#
# Output (in infrastructure/benchmarks/):
#   <timestamp>-<label>.md   human-readable report
#   <timestamp>-<label>.csv  one row per cluster/namespace, for diffing runs
#
# Notes:
#   - Let clusters settle (~5 min after deploy) before measuring; startup
#     CPU spikes otherwise dominate the numbers.
#   - Memory is container working set (what the kernel can't reclaim).
#   - "node overhead" = node container total minus all pod containers
#     (kubelet, containerd, systemd, and for k3s the embedded control plane).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="${1:-baseline}"
INTERVAL="${INTERVAL:-15}"
OUT_DIR="$SCRIPT_DIR/benchmarks"
STAMP="$(date +%Y%m%d-%H%M%S)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

for tool in docker kubectl python3; do
    command -v "$tool" &>/dev/null || { echo "ERROR: $tool not found" >&2; exit 1; }
done

# Discover clusters by the labels Kind and k3d put on node containers.
# Each line: <cluster>\t<provider>\t<container>
# '|' separator: read collapses runs of whitespace IFS (tabs), which would
# shift fields when a label is empty
docker ps --format '{{.Names}}|{{.Label "io.x-k8s.kind.cluster"}}|{{.Label "k3d.cluster"}}|{{.Label "k3d.role"}}' |
while IFS='|' read -r name kind_cluster k3d_cluster k3d_role; do
    if [ -n "$kind_cluster" ]; then
        printf '%s\tkind\t%s\n' "$kind_cluster" "$name"
    elif [ -n "$k3d_cluster" ] && [[ "$k3d_role" == "server" || "$k3d_role" == "agent" ]]; then
        printf '%s\tk3d\t%s\n' "$k3d_cluster" "$name"
    fi
done | sort > "$WORK/nodes.tsv"

if [ ! -s "$WORK/nodes.tsv" ]; then
    echo "ERROR: no running Kind or k3d clusters found" >&2
    exit 1
fi

echo "Clusters found:"
cut -f1,2 "$WORK/nodes.tsv" | sort -u | sed 's/^/  /'
echo ""

# Per-node container stats, sampled twice so CPU can be computed from the
# cumulative usage counter (usageNanoCores isn't populated everywhere).
snapshot() {
    local suffix=$1
    while IFS=$'\t' read -r cluster provider node; do
        docker exec "$node" crictl stats -o json > "$WORK/$node.$suffix.json" 2>/dev/null || echo '{"stats":[]}' > "$WORK/$node.$suffix.json"
        # Whole-node CPU counter (node container's cgroup root), in microseconds
        docker exec "$node" sh -c "awk '/^usage_usec/ {print \$2}' /sys/fs/cgroup/cpu.stat" > "$WORK/$node.$suffix.cpu" 2>/dev/null || echo 0 > "$WORK/$node.$suffix.cpu"
    done < "$WORK/nodes.tsv"
}

echo "Sampling container stats over ${INTERVAL}s..."
snapshot 1
sleep "$INTERVAL"
snapshot 2

# Node container memory as Docker sees it (CPU comes from the cgroup counter
# above: docker stats' CPU is a ~1s snapshot and misreads bursty load)
cut -f3 "$WORK/nodes.tsv" | xargs docker stats --no-stream \
    --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' > "$WORK/docker-stats.tsv"

# Pod specs (for requests) per cluster
for cluster in $(cut -f1 "$WORK/nodes.tsv" | sort -u); do
    provider=$(awk -F'\t' -v c="$cluster" '$1==c {print $2; exit}' "$WORK/nodes.tsv")
    kubeconfig="$WORK/$cluster.kubeconfig"
    if [ "$provider" = "kind" ]; then
        kind get kubeconfig --name "$cluster" > "$kubeconfig"
    else
        k3d kubeconfig get "$cluster" > "$kubeconfig"
    fi
    kubectl --kubeconfig "$kubeconfig" get pods -A -o json > "$WORK/$cluster.pods.json"
done

docker info --format '{{.NCPU}} {{.MemTotal}}' > "$WORK/docker-info.tsv"

mkdir -p "$OUT_DIR"
python3 - "$WORK" "$INTERVAL" "$LABEL" "$OUT_DIR/$STAMP-$LABEL" <<'PY'
import csv, json, re, sys
from collections import defaultdict
from pathlib import Path

work, interval, label, out_base = Path(sys.argv[1]), float(sys.argv[2]), sys.argv[3], sys.argv[4]
MI = 1024 * 1024

def dig(d, *keys):
    """Nested lookup that tolerates missing keys and explicit nulls."""
    for k in keys:
        if not isinstance(d, dict): return 0.0
        d = d.get(k)
    return float(d or 0)

def parse_cpu(v):
    if not v: return 0.0
    return float(v[:-1]) if v.endswith("m") else float(v) * 1000

UNITS = {"Ki": 1024, "Mi": 1024**2, "Gi": 1024**3, "Ti": 1024**4,
         "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "k": 1e3}
def parse_mem(v):
    if not v: return 0.0
    m = re.fullmatch(r"([0-9.]+)([A-Za-z]*)", v)
    num, unit = float(m.group(1)), m.group(2)
    return num * UNITS.get(unit, 1)

def parse_docker_mem(s):
    used = s.split("/")[0].strip()
    m = re.fullmatch(r"([0-9.]+)([A-Za-z]+)", used)
    num, unit = float(m.group(1)), m.group(2)
    return num * {"B": 1, "KiB": 1024, "MiB": MI, "GiB": 1024 * MI, "kB": 1e3, "MB": 1e6, "GB": 1e9}[unit]

nodes = defaultdict(list)
providers = {}
for line in (work / "nodes.tsv").read_text().splitlines():
    cluster, provider, node = line.split("\t")
    nodes[cluster].append(node)
    providers[cluster] = provider

docker_stats = {}
for line in (work / "docker-stats.tsv").read_text().splitlines():
    name, cpu, mem = line.split("\t")
    docker_stats[name] = (float(cpu.rstrip("%")), parse_docker_mem(mem))

ncpu, memtotal = (work / "docker-info.tsv").read_text().split()

rows = []          # per cluster/namespace
cluster_rows = []  # per cluster totals
for cluster in sorted(nodes):
    usage = defaultdict(lambda: {"mem": 0.0, "cpu": 0.0, "pods": set()})
    node_mem = node_cpu = pod_mem_total = 0.0
    for node in nodes[cluster]:
        s1 = {s["attributes"]["id"]: s for s in json.loads((work / f"{node}.1.json").read_text())["stats"]}
        s2 = json.loads((work / f"{node}.2.json").read_text())["stats"]
        for s in s2:
            labels = s["attributes"].get("labels", {})
            ns = labels.get("io.kubernetes.pod.namespace", "?")
            mem = dig(s, "memory", "workingSetBytes", "value")
            c2 = dig(s, "cpu", "usageCoreNanoSeconds", "value")
            prev = s1.get(s["attributes"]["id"])
            c1 = dig(prev, "cpu", "usageCoreNanoSeconds", "value") if prev else c2
            usage[ns]["mem"] += mem
            usage[ns]["cpu"] += max(c2 - c1, 0) / (interval * 1e9) * 1000
            usage[ns]["pods"].add(labels.get("io.kubernetes.pod.name"))
            pod_mem_total += mem
        _, mem_b = docker_stats.get(node, (0.0, 0.0))
        u1 = float((work / f"{node}.1.cpu").read_text().strip() or 0)
        u2 = float((work / f"{node}.2.cpu").read_text().strip() or 0)
        node_cpu += max(u2 - u1, 0) / (interval * 1e6) * 1000
        node_mem += mem_b

    requests = defaultdict(lambda: {"cpu": 0.0, "mem": 0.0})
    for pod in json.loads((work / f"{cluster}.pods.json").read_text())["items"]:
        if pod["status"].get("phase") not in ("Running", "Pending"): continue
        ns = pod["metadata"]["namespace"]
        for c in pod["spec"]["containers"]:
            r = (c.get("resources") or {}).get("requests") or {}
            requests[ns]["cpu"] += parse_cpu(r.get("cpu"))
            requests[ns]["mem"] += parse_mem(r.get("memory"))

    for ns in sorted(set(usage) | set(requests), key=lambda n: -usage[n]["mem"]):
        rows.append({
            "label": label, "cluster": cluster, "provider": providers[cluster], "namespace": ns,
            "pods": len(usage[ns]["pods"]),
            "mem_mib": round(usage[ns]["mem"] / MI, 1), "cpu_m": round(usage[ns]["cpu"], 1),
            "req_cpu_m": round(requests[ns]["cpu"], 1), "req_mem_mib": round(requests[ns]["mem"] / MI, 1),
        })
    overhead = max(node_mem - pod_mem_total, 0)
    rows.append({"label": label, "cluster": cluster, "provider": providers[cluster],
                 "namespace": "(node overhead)", "pods": 0, "mem_mib": round(overhead / MI, 1),
                 "cpu_m": "", "req_cpu_m": "", "req_mem_mib": ""})
    cluster_rows.append({
        "cluster": cluster, "provider": providers[cluster], "nodes": len(nodes[cluster]),
        "mem_mib": node_mem / MI, "cpu_m": node_cpu,
        "req_cpu_m": sum(r["cpu"] for r in requests.values()),
        "req_mem_mib": sum(r["mem"] for r in requests.values()) / MI,
    })

with open(out_base + ".csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
    w.writeheader(); w.writerows(rows)

tot_mem = sum(c["mem_mib"] for c in cluster_rows)
tot_cpu = sum(c["cpu_m"] for c in cluster_rows)
lines = [f"# Cluster footprint: {label}", "",
         f"- Docker host: {ncpu} CPUs, {int(memtotal) / 1024**3:.1f} GiB memory",
         f"- CPU sample window: {interval:.0f}s", "",
         "## Totals", "",
         "| Cluster | Provider | Nodes | Memory (MiB) | CPU (m) | Requested CPU (m) | Requested memory (MiB) |",
         "|---|---|---:|---:|---:|---:|---:|"]
for c in cluster_rows:
    lines.append(f"| {c['cluster']} | {c['provider']} | {c['nodes']} | {c['mem_mib']:.0f} | {c['cpu_m']:.0f} | {c['req_cpu_m']:.0f} | {c['req_mem_mib']:.0f} |")
lines.append(f"| **All** | | | **{tot_mem:.0f}** | **{tot_cpu:.0f}** | **{sum(c['req_cpu_m'] for c in cluster_rows):.0f}** | **{sum(c['req_mem_mib'] for c in cluster_rows):.0f}** |")
for cluster in sorted(nodes):
    lines += ["", f"## {cluster}", "",
              "| Namespace | Pods | Memory (MiB) | CPU (m) | Requested CPU (m) | Requested memory (MiB) |",
              "|---|---:|---:|---:|---:|---:|"]
    for r in rows:
        if r["cluster"] == cluster:
            lines.append(f"| {r['namespace']} | {r['pods'] or ''} | {r['mem_mib']} | {r['cpu_m']} | {r['req_cpu_m']} | {r['req_mem_mib']} |")
Path(out_base + ".md").write_text("\n".join(lines) + "\n")
print("\n".join(lines))
PY

echo ""
echo "Saved: $OUT_DIR/$STAMP-$LABEL.md"
echo "       $OUT_DIR/$STAMP-$LABEL.csv"
