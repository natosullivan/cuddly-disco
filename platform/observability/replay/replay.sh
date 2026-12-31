#!/bin/bash
# Replay lost traces as a one-off Job in mgmt, without repeating any already sent.
#
#   ./replay.sh dev 15m           # the last 15 minutes
#   ./replay.sh prod 2h 90m       # from 2 hours ago until 90 minutes ago
#   ./replay.sh dev 15m --dry-run # only count what's missing
#
# Can go back as far as Kafka keeps spans (24 hours). The window can be generous.
set -euo pipefail
cd "$(dirname "$0")"

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ $# -ge 2 ] || usage
ENV=$1; shift
[[ $ENV = dev || $ENV = prod ]] || usage

NOW=$(date +%s)
ago() {
    [[ $1 =~ ^([0-9]+)([smh])$ ]] || usage
    local n=${BASH_REMATCH[1]}
    case ${BASH_REMATCH[2]} in m) n=$((n * 60)) ;; h) n=$((n * 3600)) ;; esac
    echo $((NOW - n))
}
START=$(ago "$1"); shift
END=$NOW
if [[ ${1:-} =~ ^[0-9] ]]; then END=$(ago "$1"); shift; fi
DRY=""
if [ "${1:-}" = --dry-run ]; then DRY=', "--dry-run"'; elif [ $# -gt 0 ]; then usage; fi

K="kubectl --kubeconfig ${MGMT_KUBECONFIG:-$HOME/.kube/cuddly-disco-mgmt} -n observability"
JOB=replay-$ENV   # one name per environment, so two replays can't overlap
if [ "$($K get job "$JOB" -o jsonpath='{.status.active}' 2>/dev/null)" = 1 ]; then
    echo "A $ENV replay is already running: $K logs -f job/$JOB" >&2; exit 1
fi
$K delete job "$JOB" --ignore-not-found >/dev/null
$K create configmap replay --from-file=replay.py --dry-run=client -o yaml | $K apply -f - >/dev/null
$K apply -f - >/dev/null <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB
spec:
  backoffLimit: 0        # look at why it failed before running it again
  template:
    spec:
      restartPolicy: Never
      containers:
      - name: replay
        image: python:3.11-slim
        command: [sh, -ec, 'pip install -q --root-user-action=ignore --disable-pip-version-check confluent-kafka==2.16.2 opentelemetry-proto==1.46.2 && exec python -u /app/replay.py "\$@"', --]
        args: ["$ENV", "$START", "$END"$DRY]
        env:
        - { name: BROKERS, value: "telemetry-kafka-bootstrap:9092" }
        volumeMounts:
        - { name: app, mountPath: /app }
        resources:
          requests: { cpu: 50m, memory: 128Mi }
          limits: { memory: 512Mi }
      volumes:
      - name: app
        configMap: { name: replay }
YAML
echo "Replaying $ENV from $(date -d "@$START" +%T) to $(date -d "@$END" +%T)..."
while true; do
    s=$($K get job "$JOB" -o jsonpath='{.status.succeeded}/{.status.failed}')
    [ "$s" = "/" ] || break
    sleep 3
done
$K logs "job/$JOB"
[ "$s" = "1/" ]
