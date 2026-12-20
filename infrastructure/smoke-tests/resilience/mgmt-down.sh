#!/bin/bash

# Resilience test: can dev and prod keep deploying while mgmt is down?
#
# The layered ArgoCD design (docs/PLATFORM-APPS.md) says mgmt only decides what
# runs where, and each cluster's own ArgoCD keeps syncing from git without it.
# This test stops the mgmt cluster and checks that claim, for main apps and for
# branch deployments, then starts mgmt again and checks it didn't "fix" anything.
#
# It's disruptive (mgmt is stopped for a few minutes), so it isn't part of
# run-smoke-tests.sh. Run it by hand against a full multi-cluster setup:
#
#   ./infrastructure/smoke-tests/resilience/mgmt-down.sh [options]
#
# Options:
#   --wait-for-push       While mgmt is down, also wait for you to push a commit
#                         and check dev's frontend rolls it out (the manual test
#                         from the blog). Without it, the test checks dev is at
#                         the latest git commit after a hard refresh instead.
#   --no-recreate         Don't delete and recreate a branch deployment while mgmt
#                         is down (skips the "PR generator still works" check).
#   --timeout <seconds>   Per-step wait (default 300).
#   -h, --help            Show this help.
#
# What it checks:
#   1. Baseline with mgmt up: main apps Synced and Healthy on dev and prod.
#   2. Stops mgmt, and checks its API really is unreachable.
#   3. Main apps, on dev and prod: a hard refresh lands on the latest commit of
#      the tracked git revision. On dev, ArgoCD self-heals a scaled-down
#      frontend Deployment.
#   4. Branch deployments, on dev: the <app>-branches ApplicationSets are still
#      there; every open PR labelled branch-<app> has a branch Application at
#      the PR's head SHA, Synced and Healthy; a deleted branch Application is
#      recreated by the PR generator (dev's ArgoCD talking to GitHub by itself).
#   5. Starts mgmt, waits for its Applications to sync, and checks nothing on
#      dev or prod was deleted or recreated.
#
# Requires: kubectl, jq, curl, git, docker (and k3d for k3d clusters).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/assertions.sh"

BLUE='\033[0;34m'

WAIT_FOR_PUSH=false
RECREATE_BRANCH=true
TIMEOUT=300
APPS=(frontend backend)

usage() { sed -n '3,38p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --wait-for-push) WAIT_FOR_PUSH=true ;;
        --no-recreate) RECREATE_BRANCH=false ;;
        --timeout) TIMEOUT="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
done

for tool in kubectl jq curl git docker; do
    if ! command -v "$tool" &>/dev/null; then
        echo "ERROR: $tool not found"
        exit 1
    fi
done

section() {
    echo ""
    echo -e "${BLUE}== $1 ==${NC}"
}

# kubectl against one cluster: k <env> <args...>
# Uses the Terraform kubeconfig file if there is one, otherwise the short context.
k() {
    local env=$1
    shift
    local file="$HOME/.kube/kind-kind-${env}"
    if [ -f "$file" ]; then
        KUBECONFIG="$file" kubectl --request-timeout=10s "$@"
    else
        kubectl --context "$env" --request-timeout=10s "$@"
    fi
}

reachable() { k "$1" get --raw /readyz &>/dev/null; }

# Poll a command until it succeeds or the timeout passes: wait_until <seconds> <cmd...>
wait_until() {
    local timeout=$1
    shift
    local elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        if "$@"; then
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    return 1
}

app_field() { k "$1" get application "$2" -n argocd -o jsonpath="$3" 2>/dev/null; }

app_synced_healthy() {
    [ "$(app_field "$1" "$2" '{.status.sync.status}/{.status.health.status}')" = "Synced/Healthy" ]
}

# --- mgmt cluster start/stop (k3d or kind) -------------------------------------

MGMT_PROVIDER=""
CONTAINERS=$(docker ps -a --format '{{.Names}}')
if grep -qx 'k3d-kind-mgmt-server-0' <<< "$CONTAINERS"; then
    MGMT_PROVIDER=k3d
elif grep -qx 'kind-mgmt-control-plane' <<< "$CONTAINERS"; then
    MGMT_PROVIDER=kind
fi

stop_mgmt() {
    if [ "$MGMT_PROVIDER" = k3d ]; then
        k3d cluster stop kind-mgmt >/dev/null
    else
        docker stop kind-mgmt-control-plane >/dev/null
    fi
}

start_mgmt() {
    if [ "$MGMT_PROVIDER" = k3d ]; then
        k3d cluster start kind-mgmt >/dev/null
    else
        docker start kind-mgmt-control-plane >/dev/null
    fi
}

MGMT_STOPPED=false
restore_mgmt() {
    if [ "$MGMT_STOPPED" = true ]; then
        echo ""
        echo "Starting mgmt again (exit before the end of the test)..."
        start_mgmt || echo -e "${RED}Couldn't start mgmt. Start it by hand.${NC}"
    fi
}
trap restore_mgmt EXIT

# --- snapshots of what's on a cluster -------------------------------------------

# Prints "<kind>/<name> <uid>" for every Application and ApplicationSet in argocd
snapshot() {
    k "$1" get applications,applicationsets -n argocd -o json 2>/dev/null |
        jq -r '.items[] | "\(.kind)/\(.metadata.name) \(.metadata.uid)"' | sort
}

# Resolves an Application's tracked revision to a commit SHA, via git ls-remote
latest_commit() {
    local repo=$1 rev=$2
    if [[ "$rev" =~ ^[0-9a-f]{40}$ ]]; then
        echo "$rev"
        return
    fi
    git ls-remote "$repo" "$rev" "refs/heads/$rev" 2>/dev/null | head -1 | cut -f1
}

# ==============================================================================

echo "=========================================="
echo "Resilience test: mgmt down"
echo "=========================================="

if [ -z "$MGMT_PROVIDER" ]; then
    echo "ERROR: no mgmt cluster container found (k3d-kind-mgmt-server-0 or kind-mgmt-control-plane)"
    exit 1
fi
if [ "$MGMT_PROVIDER" = k3d ] && ! command -v k3d &>/dev/null; then
    echo "ERROR: k3d not found"
    exit 1
fi

ENVS=()
for env in dev prod; do
    if reachable "$env"; then
        ENVS+=("$env")
    else
        echo -e "${YELLOW}Skipping $env: not reachable${NC}"
    fi
done
if [[ ! " ${ENVS[*]} " =~ " dev " ]]; then
    echo "ERROR: dev must be running (branch deployments only exist there)"
    exit 1
fi

# --- 1. Baseline -----------------------------------------------------------------
section "1. Baseline (mgmt up)"

if reachable mgmt; then
    print_test_result "PASS" "mgmt is reachable"
else
    print_test_result "FAIL" "mgmt is reachable"
    exit 1
fi

declare -A BASELINE
for env in "${ENVS[@]}"; do
    for app in "${APPS[@]}"; do
        if wait_until "$TIMEOUT" app_synced_healthy "$env" "$app"; then
            print_test_result "PASS" "$env: $app is Synced and Healthy"
        else
            print_test_result "FAIL" "$env: $app is Synced and Healthy ($(app_field "$env" "$app" '{.status.sync.status}/{.status.health.status}'))"
        fi
    done
    BASELINE[$env]=$(snapshot "$env")
done

# --- 2. Stop mgmt ------------------------------------------------------------------
section "2. Stop mgmt ($MGMT_PROVIDER)"

MGMT_STOPPED=true
stop_mgmt
STOPPED_AT=$(date +%s)
mgmt_unreachable() { ! reachable mgmt; }
if wait_until 60 mgmt_unreachable; then
    print_test_result "PASS" "mgmt API is unreachable"
else
    print_test_result "FAIL" "mgmt API is unreachable (still answering)"
    exit 1
fi

# --- 3. Main apps sync from git without mgmt ------------------------------------
section "3. Main apps keep syncing from git"

refreshed_to() {
    local env=$1 app=$2 sha=$3
    [ "$(app_field "$env" "$app" '{.status.sync.revision}')" = "$sha" ] &&
        app_synced_healthy "$env" "$app" &&
        [ -z "$(app_field "$env" "$app" '{.metadata.annotations.argocd\.argoproj\.io/refresh}')" ]
}

for env in "${ENVS[@]}"; do
    for app in "${APPS[@]}"; do
        repo=$(app_field "$env" "$app" '{.spec.source.repoURL}')
        rev=$(app_field "$env" "$app" '{.spec.source.targetRevision}')
        sha=$(latest_commit "$repo" "$rev")
        if [ -z "$sha" ]; then
            print_test_result "FAIL" "$env: $app: couldn't resolve '$rev' in $repo"
            continue
        fi
        k "$env" annotate application "$app" -n argocd argocd.argoproj.io/refresh=hard --overwrite >/dev/null
        if wait_until "$TIMEOUT" refreshed_to "$env" "$app" "$sha"; then
            print_test_result "PASS" "$env: $app hard-refreshed from git to ${rev}@${sha:0:8}"
        else
            print_test_result "FAIL" "$env: $app hard-refreshed from git to ${rev}@${sha:0:8} (at $(app_field "$env" "$app" '{.status.sync.revision}'))"
        fi
    done

    # Self-heal: scale the frontend down and expect ArgoCD to put it back.
    # dev only, so the test never takes prod's frontend offline.
    [ "$env" = dev ] || continue
    ns=$(app_field "$env" frontend '{.spec.destination.namespace}')
    deploy=$(app_field "$env" frontend '{.status.resources[?(@.kind=="Deployment")].name}' | awk '{print $1}')
    want=$(k "$env" get deployment "$deploy" -n "$ns" -o jsonpath='{.spec.replicas}' 2>/dev/null)
    if [ -n "$deploy" ] && [ -n "$want" ] && [ "$want" -gt 0 ]; then
        k "$env" scale deployment "$deploy" -n "$ns" --replicas=0 >/dev/null
        healed() { [ "$(k "$1" get deployment "$2" -n "$3" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = "$4" ]; }
        if wait_until "$TIMEOUT" healed "$env" "$deploy" "$ns" "$want"; then
            print_test_result "PASS" "$env: ArgoCD self-healed $ns/$deploy back to $want replica(s)"
        else
            print_test_result "FAIL" "$env: ArgoCD self-healed $ns/$deploy back to $want replica(s)"
        fi
    else
        print_test_result "FAIL" "$env: found the frontend Deployment to test self-heal"
    fi
done

if [ "$WAIT_FOR_PUSH" = true ]; then
    before=$(app_field dev frontend '{.status.sync.revision}')
    rev=$(app_field dev frontend '{.spec.source.targetRevision}')
    echo ""
    echo -e "${YELLOW}mgmt is down. Push a commit to '$rev' now (e.g. change location in"
    echo -e "k8s/team-apps/frontend/values-dev.yaml). Waiting up to ${TIMEOUT}s...${NC}"
    moved() { local r; r=$(app_field dev frontend '{.status.sync.revision}'); [ -n "$r" ] && [ "$r" != "$1" ] && app_synced_healthy dev frontend; }
    start=$(date +%s)
    if wait_until "$TIMEOUT" moved "$before"; then
        print_test_result "PASS" "dev: frontend rolled out the pushed commit $(app_field dev frontend '{.status.sync.revision}' | cut -c1-8) in $(( $(date +%s) - start ))s"
    else
        print_test_result "FAIL" "dev: frontend rolled out a pushed commit (still at ${before:0:8})"
    fi
fi

# --- 4. Branch deployments without mgmt -----------------------------------------
section "4. Branch deployments keep working (dev)"

GH_TOKEN=$(k dev get secret github-token -n argocd -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null)
if [ -n "$GH_TOKEN" ]; then
    print_test_result "PASS" "dev: github-token secret is present"
else
    print_test_result "FAIL" "dev: github-token secret is present (branch deployments can't work without it)"
fi

# Applications created by an ApplicationSet carry an ownerReference to it
branch_apps_json() {
    k dev get applications -n argocd -o json 2>/dev/null |
        jq --arg set "$1" '[.items[] | select(any(.metadata.ownerReferences[]?; .kind=="ApplicationSet" and .name==$set))]'
}

branch_app_at() {
    # branch_app_at <appset> <sha>: prints the Application tracking that SHA, if Synced and Healthy
    branch_apps_json "$1" | jq -r --arg sha "$2" '.[] | select(.spec.source.targetRevision==$sha and .status.sync.status=="Synced" and .status.health.status=="Healthy") | .metadata.name' | head -1
}

TESTED_RECREATE=false
for app in "${APPS[@]}"; do
    appset="${app}-branches"
    if ! k dev get applicationset "$appset" -n argocd &>/dev/null; then
        print_test_result "FAIL" "dev: ApplicationSet $appset still exists"
        continue
    fi
    print_test_result "PASS" "dev: ApplicationSet $appset still exists"

    gh=$(k dev get applicationset "$appset" -n argocd -o json | jq -r '.spec.generators[0].pullRequest.github | "\(.owner)/\(.repo)"')
    [ -n "$GH_TOKEN" ] || continue
    # Note: "label" is a jq keyword, so the variable is $want_label
    if ! pulls=$(curl -fsS -H "Authorization: Bearer $GH_TOKEN" -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/$gh/pulls?state=open&per_page=100") ||
        ! prs=$(jq -r --arg want_label "branch-$app" '.[] | select(any(.labels[]; .name==$want_label)) | "\(.number) \(.head.sha)"' <<< "$pulls"); then
        print_test_result "FAIL" "dev: listed open PRs for $gh from GitHub"
        continue
    fi
    if [ -z "$prs" ]; then
        echo -e "${YELLOW}  No open PRs labelled branch-$app: skipping $app branch instance checks.${NC}"
        echo -e "${YELLOW}  Open a PR that changes $app (or add the label) to test them.${NC}"
        continue
    fi

    # Ask the PR generator to look at GitHub now instead of in up to 3 minutes
    k dev annotate applicationset "$appset" -n argocd argocd.argoproj.io/application-set-refresh=true --overwrite >/dev/null

    while read -r pr sha; do
        found() { [ -n "$(branch_app_at "$1" "$2")" ]; }
        if wait_until "$TIMEOUT" found "$appset" "$sha"; then
            print_test_result "PASS" "dev: PR #$pr has $(branch_app_at "$appset" "$sha") at ${sha:0:8}, Synced and Healthy"
        else
            print_test_result "FAIL" "dev: PR #$pr has a Synced, Healthy branch Application at ${sha:0:8}"
            continue
        fi

        # Delete one branch Application and expect the PR generator to recreate it.
        # That's what happens for a brand new PR, and it needs dev's ArgoCD to talk
        # to GitHub on its own.
        if [ "$RECREATE_BRANCH" = true ] && [ "$TESTED_RECREATE" = false ]; then
            TESTED_RECREATE=true
            name=$(branch_app_at "$appset" "$sha")
            old_uid=$(app_field dev "$name" '{.metadata.uid}')
            echo "  Deleting $name to check the PR generator recreates it..."
            k dev delete application "$name" -n argocd --wait=true --timeout="${TIMEOUT}s" >/dev/null
            k dev annotate applicationset "$appset" -n argocd argocd.argoproj.io/application-set-refresh=true --overwrite >/dev/null
            recreated() { local uid; uid=$(app_field dev "$1" '{.metadata.uid}'); [ -n "$uid" ] && [ "$uid" != "$2" ] && app_synced_healthy dev "$1"; }
            start=$(date +%s)
            if wait_until "$TIMEOUT" recreated "$name" "$old_uid"; then
                print_test_result "PASS" "dev: PR generator recreated $name without mgmt ($(( $(date +%s) - start ))s), Synced and Healthy"
            else
                print_test_result "FAIL" "dev: PR generator recreated $name without mgmt"
            fi
        fi
    done <<< "$prs"
done

if [ "$RECREATE_BRANCH" = true ] && [ "$TESTED_RECREATE" = false ]; then
    echo -e "${YELLOW}  No branch deployments to recreate: the PR generator check was skipped.${NC}"
fi

# Snapshot dev again: the recreated branch Application has a new UID by design
BASELINE[dev]=$(snapshot dev)

# --- 5. Start mgmt and check it doesn't change anything ---------------------------
section "5. Start mgmt again"

echo "mgmt was down for $(( $(date +%s) - STOPPED_AT ))s"
start_mgmt
MGMT_STOPPED=false
if wait_until "$TIMEOUT" reachable mgmt; then
    print_test_result "PASS" "mgmt is reachable again"
else
    print_test_result "FAIL" "mgmt is reachable again"
    print_test_summary "mgmt-down.sh"
    exit 1
fi

for env in "${ENVS[@]}"; do
    for app in "${APPS[@]}"; do
        if wait_until "$TIMEOUT" app_synced_healthy mgmt "$app-$env"; then
            print_test_result "PASS" "mgmt: $app-$env is Synced and Healthy"
        else
            print_test_result "FAIL" "mgmt: $app-$env is Synced and Healthy ($(app_field mgmt "$app-$env" '{.status.sync.status}/{.status.health.status}'))"
        fi
    done
done

# Give mgmt's ArgoCD a moment to act on anything it wanted to change
sleep 30

for env in "${ENVS[@]}"; do
    after=$(snapshot "$env")
    changed=$(comm -23 <(echo "${BASELINE[$env]}") <(echo "$after") | awk '{print $1}')
    if [ -z "$changed" ]; then
        print_test_result "PASS" "$env: no Applications or ApplicationSets deleted or recreated after mgmt came back"
    else
        print_test_result "FAIL" "$env: deleted or recreated after mgmt came back: $(echo "$changed" | tr '\n' ' ')"
    fi
    for app in "${APPS[@]}"; do
        if app_synced_healthy "$env" "$app"; then
            print_test_result "PASS" "$env: $app is still Synced and Healthy"
        else
            print_test_result "FAIL" "$env: $app is still Synced and Healthy"
        fi
    done
done

print_test_summary "mgmt-down.sh"
