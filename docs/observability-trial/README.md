# Observability trial configs

What the failure tests in [OBSERVABILITY-DESIGN.md](../OBSERVABILITY-DESIGN.md) §5 ran with: plain Docker containers, one Kafka broker, and a second collector standing in for Honeycomb. Prototypes, not deployed by anything.

- `agent.yaml`: receives spans and writes them to `$TOPIC`, with a disk queue
- `processor.yaml`: dev's processor. Samples, then exports. Needs `--feature-gates=processor.tailsamplingprocessor.recordpolicy`
- `replay.py`: `replay.py <env> <from-epoch-s> <to-epoch-s> [--dry-run]`, with `BROKERS` set. Needs `confluent-kafka` and `opentelemetry-proto`. End the window at least `decision_wait` ago; the script doesn't check this yet
