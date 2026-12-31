# count.py <service> <spans per trace>  ->  "<complete traces> <incomplete> <repeated> <count after SampleRate> <env>"
import collections, json, sys

service, size = sys.argv[1], int(sys.argv[2])
val = lambda a: next(iter(a["value"].values()))
traces, rate, envs = collections.defaultdict(collections.Counter), {}, set()
for line in open("/out/spans.json"):
    try:
        batch = json.loads(line)
    except ValueError:      # last line still being written
        continue
    for r in batch["resourceSpans"]:
        res = {a["key"]: val(a) for a in r["resource"].get("attributes", [])}
        if res.get("service.name") != service:
            continue
        envs.add(res.get("deployment.environment"))
        for s in r["scopeSpans"]:
            for x in s["spans"]:
                traces[x["traceId"]][x["spanId"]] += 1
                rate[x["traceId"]] = int({a["key"]: val(a) for a in x.get("attributes", [])}.get("SampleRate", 1))
complete = sum(len(t) == size for t in traces.values())
print(complete, len(traces) - complete, sum(max(t.values()) > 1 for t in traces.values()), sum(rate.values()), "+".join(sorted(map(str, envs))) or "-")
