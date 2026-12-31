#!/bin/bash

# Resilience test: what does the telemetry pipeline lose when parts of it break?
#
# Sends made-up traces through the real agents, Kafka and processors on dev,
# prod and mgmt, breaks things, and counts what arrives. Honeycomb is replaced by
# a stand-in for the length of the test, so it doesn't use your event quota. Real
# traffic during the test goes to the stand-in too.
#
#   ./infrastructure/smoke-tests/resilience/telemetry-pipeline.sh [options]
#
# Options:
#   --skip-mgmt-down   Don't stop the mgmt cluster (test 5).
#   -h, --help         Show this help.
#
# What it checks:
#   1. Sampling: all errors kept, about 10% of the rest, and counts are right
#      once SampleRate is applied. Dev and prod are labelled correctly.
#   2. dev's processor is killed mid-trace: some traces are lost, a replay brings
#      them all back without repeating any, and a second replay changes nothing. prod
#      loses nothing meanwhile.
#   3. The same with ordinary, sampled traffic.
#   4. Honeycomb is unreachable, and the processor is killed: nothing is lost.
#   5. mgmt is stopped: agents hold spans on disk and send them when it's back.
#
# Requires: kubectl, docker, k3d.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

REPLAY="$SCRIPT_DIR/../../../platform/observability/replay/replay.sh"
NS=observability
RUN=$(date +%H%M%S)
MGMT_DOWN=true

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-mgmt-down) MGMT_DOWN=false ;;
        *) sed -n '3,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    esac
    shift
done

FAILED=0
ok()   { echo -e "  \033[0;32m✓\033[0m $1"; }
bad()  { echo -e "  \033[0;31m✗\033[0m $1"; FAILED=$((FAILED + 1)); }
check() { if [ "$2" "$3" "$4" ]; then ok "$1"; else bad "$1 (wanted $3 $4, got $2)"; fi; }
section() { echo; echo "== $1 =="; }
k() { local c=$1; shift; kubectl --kubeconfig "$HOME/.kube/cuddly-disco-$c" "$@"; }

# send <env> <service> <traces> <spans per second> [telemetrygen options]
send() {
    local env=$1 service=$2 traces=$3 rate=$4; shift 4
    k "$env" run "$service" -n default --rm -i --quiet --restart=Never \
        --image=ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:latest -- \
        traces --otlp-insecure --otlp-endpoint otel-agent.$NS:4317 --service "$service" \
        --traces "$traces" --rate "$rate" --child-spans 2 "$@" >/dev/null 2>&1
}

# count <service>: sets COMPLETE PARTIAL REPEATS WEIGHTED ENVS
count() {
    read -r COMPLETE PARTIAL REPEATS WEIGHTED ENVS < <(k mgmt exec -i -n $NS deploy/fake-honeycomb-count -- \
        python - "$1" 3 < "$SCRIPT_DIR/telemetry/count.py")
    echo "    $1: $COMPLETE complete, $PARTIAL incomplete, $REPEATS repeated"
}

# Kill the collector process outright: no chance to finish what it's holding
crash() {
    local id pid
    id=$(docker exec k3d-mgmt-server-0 crictl ps -q --label "io.kubernetes.pod.name=$(k mgmt get pod -n $NS \
        -l "app.kubernetes.io/instance=otel-processor-$1" -o jsonpath='{.items[0].metadata.name}')")
    pid=$(docker exec k3d-mgmt-server-0 crictl inspect -o go-template --template '{{.info.pid}}' "$id")
    docker exec k3d-mgmt-server-0 kill -9 "$pid" && echo "    killed $1's processor"
}

use_stand_in() {
    k mgmt apply -f "$SCRIPT_DIR/telemetry/fake-honeycomb.yaml" >/dev/null
    for d in fake-honeycomb fake-honeycomb-count; do k mgmt rollout status deploy/$d -n $NS --timeout=120s >/dev/null || exit 1; done
    for e in dev prod; do
        k mgmt get secret honeycomb-$e -n $NS >/dev/null 2>&1 || {
            k mgmt create secret generic honeycomb-$e -n $NS >/dev/null; CREATED="${CREATED:-} $e"; }
        k mgmt patch secret honeycomb-$e -n $NS --type=merge \
            -p '{"stringData":{"HONEYCOMB_ENDPOINT":"fake-honeycomb:4317","HONEYCOMB_INSECURE":"true"}}' >/dev/null
    done
    restart_processors || { bad "the processors didn't start"; exit 1; }
}
restart_processors() {
    for e in dev prod; do k mgmt rollout restart deploy/otel-processor-$e -n $NS >/dev/null; done
    for e in dev prod; do k mgmt rollout status deploy/otel-processor-$e -n $NS --timeout=120s >/dev/null || return 1; done
}
cleanup() {
    section "Putting Honeycomb back"
    k3d cluster start mgmt >/dev/null 2>&1
    for e in dev prod; do
        if [[ " ${CREATED:-} " == *" $e "* ]]; then k mgmt delete secret honeycomb-$e -n $NS >/dev/null
        else k mgmt patch secret honeycomb-$e -n $NS --type=json -p '[{"op":"remove","path":"/data/HONEYCOMB_ENDPOINT"},{"op":"remove","path":"/data/HONEYCOMB_INSECURE"}]' >/dev/null; fi
    done
    restart_processors
    k mgmt delete -f "$SCRIPT_DIR/telemetry/fake-honeycomb.yaml" --wait=false >/dev/null
    docker exec k3d-mgmt-server-0 rm -rf /var/lib/fake-honeycomb
    echo; [ $FAILED -eq 0 ] && echo "All checks passed" || echo "$FAILED checks failed"
    [ $FAILED -eq 0 ]; exit $?
}

section "Swapping Honeycomb for a stand-in"
trap cleanup EXIT
use_stand_in; sleep 10

section "1. Sampling and counts"
send dev "ok-$RUN" 5000 900 & send dev "err-$RUN" 200 90 --status-code Error & send prod "prod-$RUN" 200 90 --status-code Error &
wait; sleep 20
count "err-$RUN";  check "every error kept" "$COMPLETE" -eq 200; [ "$ENVS" = dev ] && ok "labelled dev" || bad "labelled $ENVS, not dev"
count "prod-$RUN"; check "every prod error kept" "$COMPLETE" -eq 200; [ "$ENVS" = prod ] && ok "labelled prod" || bad "labelled $ENVS, not prod"
count "ok-$RUN";   echo "    5,000 sent, counted as $WEIGHTED"
check "count is no more than 15% low" "$WEIGHTED" -ge 4250; check "count is no more than 15% high" "$WEIGHTED" -le 5750

section "2. Processor killed mid-trace"
send dev "crash-$RUN" 1500 150 --status-code Error & send prod "other-$RUN" 600 60 --status-code Error &
sleep 18; crash dev; wait; sleep 30
count "crash-$RUN"; R0=$REPEATS; echo "    sent twice by the crash itself: $R0"; check "the crash lost something (or this test proves nothing)" "$COMPLETE" -lt 1500
count "other-$RUN"; check "prod lost nothing" "$COMPLETE" -eq 600
"$REPLAY" dev 5m | sed 's/^/    /'; sleep 10
count "crash-$RUN"; check "replay brought everything back" "$COMPLETE" -eq 1500; check "the replay repeated nothing" "$REPEATS" -eq "$R0"
"$REPLAY" dev 5m | sed 's/^/    /'; sleep 10
count "crash-$RUN"; check "second replay changed nothing" "$COMPLETE/$REPEATS" = "1500/$R0"

section "3. Same, with ordinary traffic (10% kept)"
send dev "normal-$RUN" 6000 600 & sleep 18; crash dev; wait; sleep 30
count "normal-$RUN"; BEFORE=$COMPLETE; R0=$REPEATS; echo "    sent twice by the crash itself: $R0"
"$REPLAY" dev 3m | sed 's/^/    /'; sleep 10
count "normal-$RUN"; check "replay found more" "$COMPLETE" -gt "$BEFORE"; check "the replay repeated nothing" "$REPEATS" -eq "$R0"
echo "    6,000 sent, counted as $WEIGHTED"
check "count is no more than 15% low" "$WEIGHTED" -ge 5100; check "count is no more than 15% high" "$WEIGHTED" -le 6900

section "4. Honeycomb unreachable, and the processor killed"
k mgmt scale deploy/fake-honeycomb -n $NS --replicas=0 >/dev/null
k mgmt wait pod -l app=fake-honeycomb -n $NS --for=delete --timeout=60s >/dev/null
send dev "outage-$RUN" 600 150 --status-code Error; sleep 15
count "outage-$RUN"; HELD=$COMPLETE; crash dev; sleep 10
k mgmt scale deploy/fake-honeycomb -n $NS --replicas=1 >/dev/null; sleep 60
count "outage-$RUN"; check "traces were held back during the outage" "$HELD" -lt 600
check "nothing lost" "$COMPLETE" -eq 600; echo "    repeats: $REPEATS"

if $MGMT_DOWN; then
    section "5. mgmt stopped"
    k3d cluster stop mgmt >/dev/null 2>&1
    send dev "mgmt-$RUN" 600 150 --status-code Error
    curl -sf -o /dev/null http://dev.cuddly-disco.ai.localhost:3000/ && ok "the app still works" || bad "the app is down"
    k3d cluster start mgmt >/dev/null 2>&1
    for _ in $(seq 1 30); do sleep 10; count "mgmt-$RUN" 2>/dev/null; [ "${COMPLETE:-0}" = 600 ] && break; done
    check "every trace arrived once mgmt was back" "${COMPLETE:-0}" -eq 600
fi
