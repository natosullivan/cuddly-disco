"""Replay lost spans from a time window, without repeating any already kept.

Reads <env>.sampled_spans to list every span the sampler kept, then reads
<env>.otlp_spans for the window and sends back only what isn't on that list:
  - spans of a trace that was partly kept go straight to sampled_spans
  - everything else goes back to otlp_spans, for the sampler to judge
Run it with replay.sh. Safe to run again for the same window.
"""
import argparse, os, time
from confluent_kafka import Consumer, Producer, TopicPartition
from opentelemetry.proto.trace.v1.trace_pb2 import TracesData

SETTLE = 15  # seconds: longer than the sampler's decision_wait, plus export time


def consumer(group):
    return Consumer({"bootstrap.servers": os.environ["BROKERS"], "group.id": group, "enable.auto.commit": False})


def wait_for_sampler(env, limit=300):
    """Until the sampler has read everything and decided. Undecided spans would look lost."""
    c, topic, end = consumer(f"sample-{env}"), f"{env}.otlp_spans", time.time() + limit
    parts = [TopicPartition(topic, p) for p in c.list_topics(topic, 10).topics[topic].partitions]
    while True:
        lag = 0
        for t in c.committed(parts, 10):
            low, high = c.get_watermark_offsets(TopicPartition(topic, t.partition), 10)
            lag += high - max(t.offset, low)
        # Live traffic keeps this just above zero, so allow a little: it is newer than the window
        if lag <= 50:
            break
        if time.time() > end:
            raise SystemExit(f"sampler is still {lag} records behind: is otel-processor-{env} running?")
        time.sleep(2)
    c.close()
    time.sleep(SETTLE)


def read(env, topic, start, end):
    c = consumer(f"replay-{env}")
    parts = c.list_topics(topic, 10).topics[topic].partitions
    begin = c.offsets_for_times([TopicPartition(topic, p, int(start * 1000)) for p in parts], 10)
    stop = {}
    for t in begin:
        high = c.get_watermark_offsets(TopicPartition(topic, t.partition), 10)[1]
        if 0 <= t.offset < high:
            stop[t.partition] = high
    c.assign([t for t in begin if t.partition in stop])
    while stop:
        m = c.poll(10)
        if m is None or m.error():
            raise SystemExit(f"reading {topic} stalled: {m and m.error()}")
        if m.partition() not in stop:
            continue
        if m.timestamp()[1] <= end * 1000:
            yield m
        if m.offset() + 1 >= stop[m.partition()]:
            del stop[m.partition()]
    c.close()


def parse(m):
    try:
        return TracesData.FromString(m.value())
    except Exception:
        return None  # not a span: the sampler skips these too


def scopes(d):
    return [s for r in d.resource_spans for s in r.scope_spans]


def main():
    a = argparse.ArgumentParser()
    a.add_argument("env", choices=["dev", "prod"])
    a.add_argument("start", type=float)
    a.add_argument("end", type=float)
    a.add_argument("--dry-run", action="store_true")
    a = a.parse_args()
    raw, kept = f"{a.env}.otlp_spans", f"{a.env}.sampled_spans"
    end = min(a.end, time.time())
    wait_for_sampler(a.env)

    seen, rate = set(), {}
    for m in read(a.env, kept, a.start, time.time()):
        for s in scopes(parse(m) or TracesData()):
            for x in s.spans:
                seen.add((x.trace_id, x.span_id))
                rate[x.trace_id] = next((t.value.int_value for t in x.attributes if t.key == "SampleRate"), 1)
    already = len(seen)

    # Read the whole window before writing: we write to the topic we're reading
    out, again, rest = [], 0, 0
    for m in read(a.env, raw, a.start, end):
        if any(k == "replayed" for k, _ in m.headers() or []):
            continue
        d = parse(m)
        if d is None:
            continue
        for s in scopes(d):
            new = [x for x in s.spans if (x.trace_id, x.span_id) not in seen]
            seen.update((x.trace_id, x.span_id) for x in new)
            del s.spans[:]
            s.spans.extend(new)
        left = [x for s in scopes(d) for x in s.spans]
        if not left:
            continue
        r = rate.get(left[0].trace_id)      # one trace per record: the key is the trace ID
        if r is None:
            again += len(left)
        else:
            rest += len(left)
            for x in left if r > 1 else []:
                t = x.attributes.add()
                t.key, t.value.int_value = "SampleRate", r
        out.append((raw if r is None else kept, d.SerializeToString(), m.key()))

    if not a.dry_run:
        p = Producer({"bootstrap.servers": os.environ["BROKERS"], "acks": "all"})
        for topic, value, key in out:
            while True:
                try:
                    p.produce(topic, value, key=key, headers={"replayed": b"1"})
                    break
                except BufferError:
                    p.poll(1)
            p.poll(0)
        if p.flush(60):
            raise SystemExit("some spans weren't written: run the same replay again")
        wait_for_sampler(a.env)             # so the next replay can't overlap this one
    print(f"{'would replay' if a.dry_run else 'replayed'}: {again} spans to the sampler, "
          f"{rest} to finish half-kept traces; {already} spans were already kept")


main()
