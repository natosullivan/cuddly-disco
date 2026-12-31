"""Replay raw spans from a time window, skipping every span already on the sampled topic.
usage: replay.py <env> <from-epoch-s> <to-epoch-s> [--dry-run]"""
import os, sys, time
from confluent_kafka import Consumer, Producer, TopicPartition
from opentelemetry.proto.trace.v1.trace_pb2 import TracesData
env, t0, t1, dry = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), "--dry-run" in sys.argv
RAW, KEPT, B = f"{env}.otlp_spans", f"{env}.sampled_spans", os.environ["BROKERS"]
def read(topic, a, b):
    c = Consumer({"bootstrap.servers": B, "group.id": f"replay-{env}", "enable.auto.commit": False})
    parts = c.list_topics(topic, 10).topics[topic].partitions
    st = c.offsets_for_times([TopicPartition(topic, p, int(a*1000)) for p in parts], 10)
    left = {}
    for t in st:
        hi = c.get_watermark_offsets(TopicPartition(topic, t.partition), 10)[1]
        if 0 <= t.offset < hi: left[t.partition] = hi
    c.assign([t for t in st if t.partition in left])
    while left:
        m = c.poll(5)
        if m is None or m.error(): raise SystemExit(f"read of {topic} stalled: {m and m.error()}")
        if m.partition() in left:
            if m.timestamp()[1] <= b*1000: yield m
            if m.offset() + 1 >= left[m.partition()]: del left[m.partition()]
    c.close()
def spans(d):
    for r in d.resource_spans:
        for s in r.scope_spans:
            for x in s.spans: yield x
seen, rate = set(), {}
for m in read(KEPT, t0, time.time()):          # anything kept since the window opened
    for x in spans(TracesData.FromString(m.value())):
        seen.add((x.trace_id, x.span_id))
        rate[x.trace_id] = next((a.value.int_value for a in x.attributes if a.key == "SampleRate"), 1)
p, n, frag, done = Producer({"bootstrap.servers": B, "acks": "all"}), 0, 0, set()
for m in read(RAW, t0, t1):
    if any(k == "replayed" for k, _ in m.headers() or []): continue
    d = TracesData.FromString(m.value())
    for r in d.resource_spans:
        for s in r.scope_spans:
            keep = [x for x in s.spans if (x.trace_id, x.span_id) not in seen and (x.trace_id, x.span_id) not in done]
            done.update((x.trace_id, x.span_id) for x in keep)
            del s.spans[:]; s.spans.extend(keep)
    left = list(spans(d))
    if not left: continue
    if left[0].trace_id in rate:                # rest of this trace was kept: send straight on
        k = rate[left[0].trace_id]; frag += len(left); topic = KEPT
        if k > 1:
            for x in left: a = x.attributes.add(); a.key = "SampleRate"; a.value.int_value = k
    else: topic = RAW; n += len(left)           # never decided: let the sampler judge it
    if not dry: p.produce(topic, d.SerializeToString(), key=m.key(), headers={"replayed": b"1"}); p.poll(0)
p.flush()
print(f"replay: {n} spans back to the sampler, {frag} straight to sampled, {len(seen)} already sent")
