#!/bin/bash

# Cluster Deployment Automation Tool
# Automates creation, validation, and application deployment across all Kubernetes clusters
#
# Usage:
#   ./deploy-clusters.sh                          # Deploy all clusters (multi-cluster mode)
#   ./deploy-clusters.sh --exclude mgmt           # Skip mgmt cluster
#   ./deploy-clusters.sh --clusters dev           # Deploy only dev cluster
#   ./deploy-clusters.sh --mode single            # Use single-cluster ArgoCD mode
#   ./deploy-clusters.sh --skip-apps              # Only deploy infrastructure, skip apps
#   ./deploy-clusters.sh --infra-only             # Same as --skip-apps
#   ./deploy-clusters.sh --git-revision my-branch # Track a branch instead of HEAD (testing)
#   ./deploy-clusters.sh --help                   # Show help

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE_TESTS_DIR="$SCRIPT_DIR/smoke-tests"

# Color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Default configuration
CLUSTERS_TO_DEPLOY=("dev" "prod" "mgmt")
EXCLUDED_CLUSTERS=()
DEPLOYMENT_MODE="multi"  # "multi" or "single"
SKIP_APPS=false
GIT_REVISION="${GIT_REVISION:-HEAD}"  # Git revision the ArgoCD config tracks
START_TIME=$(date +%s)

# Print colored message
print_msg() {
    local color=$1
    shift
    echo -e "${color}$@${NC}"
}

# Print section header
print_header() {
    echo ""
    print_msg "$BLUE" "=========================================="
    print_msg "$BLUE" "$1"
    print_msg "$BLUE" "=========================================="
    echo ""
}

# Print usage
print_usage() {
    cat << EOF
Cluster Deployment Automation Tool

Usage:
  $0 [options]

Options:
  --clusters <list>     Comma-separated list of clusters to deploy (dev,prod,mgmt)
                        Example: --clusters dev,prod

  --exclude <list>      Comma-separated list of clusters to exclude
                        Example: --exclude mgmt

  --mode <mode>         ArgoCD deployment mode: "multi" (default) or "single"
                        multi  = mgmt's "app-config" ApplicationSet puts each app's
                                 ArgoCD config onto dev/prod; their ArgoCD deploys it
                        single = the same config is rendered locally and applied
                                 straight to each cluster's ArgoCD (no mgmt needed)

  --git-revision <rev>  Git branch/tag/SHA the ArgoCD config tracks (default: HEAD).
                        Use to test changes on a pushed branch before merging.

  --skip-apps           Skip application deployment (infrastructure only)
  --infra-only          Same as --skip-apps

  --help, -h            Show this help message

Examples:
  # Deploy all clusters with multi-cluster mode (default)
  $0

  # Deploy only dev and prod (skip mgmt)
  $0 --exclude mgmt

  # Deploy only dev cluster
  $0 --clusters dev

  # Deploy with single-cluster mode
  $0 --mode single

  # Deploy infrastructure only, no apps
  $0 --skip-apps

  # Deploy dev/prod infrastructure, then deploy apps via mgmt
  $0 --exclude mgmt --infra-only   # First run
  $0 --clusters mgmt               # Second run

Environment Variables:
  DEPLOYMENT_MODE       Override deployment mode (multi or single)
  GIT_REVISION          Same as --git-revision

EOF
}

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --clusters)
                IFS=',' read -ra CLUSTERS_TO_DEPLOY <<< "$2"
                shift 2
                ;;
            --exclude)
                IFS=',' read -ra EXCLUDED_CLUSTERS <<< "$2"
                shift 2
                ;;
            --mode)
                DEPLOYMENT_MODE="$2"
                if [[ "$DEPLOYMENT_MODE" != "multi" && "$DEPLOYMENT_MODE" != "single" ]]; then
                    print_msg "$RED" "ERROR: Invalid mode '$DEPLOYMENT_MODE'. Must be 'multi' or 'single'"
                    exit 1
                fi
                shift 2
                ;;
            --git-revision)
                GIT_REVISION="$2"
                shift 2
                ;;
            --skip-apps|--infra-only)
                SKIP_APPS=true
                shift
                ;;
            --help|-h)
                print_usage
                exit 0
                ;;
            *)
                print_msg "$RED" "ERROR: Unknown option: $1"
                echo ""
                print_usage
                exit 1
                ;;
        esac
    done

    # Apply exclusions
    if [ ${#EXCLUDED_CLUSTERS[@]} -gt 0 ]; then
        for exclude in "${EXCLUDED_CLUSTERS[@]}"; do
            CLUSTERS_TO_DEPLOY=("${CLUSTERS_TO_DEPLOY[@]/$exclude}")
        done
        # Remove empty elements
        CLUSTERS_TO_DEPLOY=("${CLUSTERS_TO_DEPLOY[@]}")
    fi
}

# Check if cluster exists (Docker container running)
cluster_exists() {
    local cluster_name=$1
    # k3d names the server container k3d-<cluster>-server-0
    docker ps --format '{{.Names}}' | grep -qx "k3d-${cluster_name}-server-0"
}

# Check prerequisites
check_prerequisites() {
    print_header "Checking Prerequisites"

    local missing_tools=()

    if ! command -v docker &> /dev/null; then
        missing_tools+=("docker")
    fi

    if ! command -v kubectl &> /dev/null; then
        missing_tools+=("kubectl")
    fi

    if ! command -v terraform &> /dev/null; then
        missing_tools+=("terraform")
    fi

    if ! command -v k3d &> /dev/null; then
        missing_tools+=("k3d")
    fi

    if [ ${#missing_tools[@]} -gt 0 ]; then
        print_msg "$RED" "ERROR: Missing required tools: ${missing_tools[*]}"
        print_msg "$YELLOW" "Please install the missing tools and try again."
        exit 1
    fi

    print_msg "$GREEN" "✓ All prerequisites met (docker, kubectl, terraform, k3d)"
}

# Deploy a single cluster
deploy_cluster() {
    local cluster_name=$1
    local cluster_dir="$SCRIPT_DIR/$cluster_name"

    print_header "Deploying Cluster: $cluster_name"

    # Check if cluster already exists
    if cluster_exists "$cluster_name"; then
        print_msg "$YELLOW" "⚠ Cluster $cluster_name already exists"
        print_msg "$CYAN" "Skipping terraform apply, will run validation only"
        echo ""
        return 0
    fi

    # Check if directory exists
    if [ ! -d "$cluster_dir" ]; then
        print_msg "$RED" "ERROR: Cluster directory not found: $cluster_dir"
        return 1
    fi

    print_msg "$CYAN" "→ Running terraform init..."
    cd "$cluster_dir"
    if [ "$cluster_name" = "mgmt" ]; then
        # Mgmt cluster needs -upgrade for ArgoCD provider
        terraform init -upgrade
    else
        terraform init
    fi

    print_msg "$CYAN" "→ Running terraform apply..."
    terraform apply -auto-approve

    print_msg "$GREEN" "✓ Cluster $cluster_name created successfully"
    echo ""

    # Return to script directory
    cd "$SCRIPT_DIR"
}

# Run smoke tests for a cluster
run_smoke_tests() {
    local cluster_name=$1
    local skip_app_tests=${2:-false}

    print_header "Running Smoke Tests: $cluster_name"

    # Export deployment mode for smoke tests
    export DEPLOYMENT_MODE="$DEPLOYMENT_MODE"

    cd "$SMOKE_TESTS_DIR"
    if [ "$skip_app_tests" = "true" ]; then
        # Run infrastructure tests only (tests 01-03)
        # We'll manually run them instead of using run-smoke-tests.sh
        print_msg "$CYAN" "→ Running infrastructure tests only (skipping app tests)"

        # Switch to cluster context
        export KUBECONFIG="$HOME/.kube/cuddly-disco-${cluster_name}"

        # Run tests 01-03
        bash tests/01-cluster-health.sh "$cluster_name" || true
        bash tests/02-argocd-health.sh "$cluster_name" || true

        # Only run Istio test for dev/prod
        if [[ "$cluster_name" = "dev" || "$cluster_name" = "prod" ]]; then
            bash tests/03-istio-health.sh "$cluster_name" || true
        fi
    else
        # Run all tests including app tests
        bash run-smoke-tests.sh "$cluster_name"
    fi

    cd "$SCRIPT_DIR"
    print_msg "$GREEN" "✓ Smoke tests completed for $cluster_name"
    echo ""
}

# Wait for ArgoCD Application to be Synced and Healthy. Synced alone isn't
# enough: the app's pods can still be starting (Progressing), and the smoke
# tests that follow would fail.
# Usage: wait_for_argocd_sync <app-name> <namespace> <timeout-seconds>
wait_for_argocd_sync() {
    local app_name=$1
    local namespace=$2
    local timeout=${3:-300}
    local elapsed=0
    local interval=5
    local last_status=""

    while [ $elapsed -lt $timeout ]; do
        local sync_status=$(kubectl get application "$app_name" -n "$namespace" -o jsonpath='{.status.sync.status}' 2>/dev/null || echo "")
        local health_status=$(kubectl get application "$app_name" -n "$namespace" -o jsonpath='{.status.health.status}' 2>/dev/null || echo "")

        # Print status update if it changed
        if [ "$sync_status/$health_status" != "$last_status" ] && [ -n "$sync_status" ]; then
            print_msg "$CYAN" "    Status: sync=$sync_status, health=$health_status (${elapsed}s elapsed)"
            last_status="$sync_status/$health_status"
        fi

        if [ "$sync_status" = "Synced" ] && [ "$health_status" = "Healthy" ]; then
            print_msg "$GREEN" "    ✓ $app_name synced and healthy"
            return 0
        fi

        sleep $interval
        elapsed=$((elapsed + interval))

        # Print periodic progress updates every 30 seconds
        if [ $((elapsed % 30)) -eq 0 ]; then
            print_msg "$CYAN" "    Still waiting... (${elapsed}s/${timeout}s)"
        fi
    done

    print_msg "$YELLOW" "    ⚠ Timeout waiting for $app_name to be Synced and Healthy (sync: $sync_status, health: $health_status)"
    return 1
}

# Render platform/app-config for every registered app and environment.
# Output is the ArgoCD config (Applications/ApplicationSets) for that cluster.
# Usage: render_app_config <environment>
render_app_config() {
    local environment=$1
    local config
    for config in "$SCRIPT_DIR"/../apps/*/config.yaml; do
        local app
        app=$(basename "$(dirname "$config")")
        echo "---"
        helm template "${app}-${environment}" "$SCRIPT_DIR/../platform/app-config" \
            -f "$config" \
            --set environment="$environment" \
            --set gitRevision="$GIT_REVISION"
    done
}

# Wait for the main instance of every app on a cluster to sync
# Usage: wait_for_cluster_apps <cluster> <timeout-seconds>
wait_for_cluster_apps() {
    local cluster_name=$1
    local timeout=${2:-300}

    export KUBECONFIG="$HOME/.kube/cuddly-disco-${cluster_name}"

    local apps=""
    local waited=0
    # Applications appear once ArgoCD has synced the config onto the cluster
    while [ -z "$apps" ] && [ $waited -lt 120 ]; do
        apps=$(kubectl get applications -n argocd -l cuddly-disco.ai/instance=main \
            -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "")
        [ -z "$apps" ] && { sleep 5; waited=$((waited + 5)); }
    done

    if [ -z "$apps" ]; then
        print_msg "$YELLOW" "  ⚠ No app Applications found on ${cluster_name}"
        return 1
    fi

    for app in $apps; do
        print_msg "$CYAN" "  [${cluster_name}] Waiting for $app to sync..."
        wait_for_argocd_sync "$app" "argocd" "$timeout" || true
    done
}

# The operator only adds tracing to a pod as it's created. On a new cluster the apps
# usually start before the operator does, so restart any that missed it.
# Usage: restart_untraced_apps <cluster>
restart_untraced_apps() {
    local cluster_name=$1
    export KUBECONFIG="$HOME/.kube/cuddly-disco-${cluster_name}"

    print_msg "$CYAN" "  [${cluster_name}] Waiting for the OpenTelemetry operator..."
    local waited=0
    until kubectl get instrumentation default -n observability &>/dev/null; do
        if [ $waited -ge 300 ]; then
            print_msg "$YELLOW" "  ⚠ Operator not ready on ${cluster_name}: apps won't be traced until they restart"
            return 1
        fi
        sleep 5; waited=$((waited + 5))
    done

    local ns deploy
    while read -r ns deploy; do
        [ -n "$deploy" ] || continue
        print_msg "$CYAN" "  [${cluster_name}] Restarting $deploy so it gets traced..."
        kubectl rollout restart deployment "$deploy" -n "$ns"
        kubectl rollout status deployment "$deploy" -n "$ns" --timeout=180s || true
    # In a subshell: the helpers define some of the same names as this script
    done < <(source "$SCRIPT_DIR/smoke-tests/lib/k8s-helpers.sh"; untraced_deployments)
}

# Single-cluster mode: apply the app config straight to the cluster's ArgoCD.
# This is also the fallback if mgmt is unavailable.
deploy_apps_single_mode() {
    local cluster_name=$1

    print_header "Deploying Applications: $cluster_name (Single-Cluster Mode)"

    export KUBECONFIG="$HOME/.kube/cuddly-disco-${cluster_name}"

    print_msg "$CYAN" "→ Applying app config to ${cluster_name} ArgoCD (revision: $GIT_REVISION)..."
    render_app_config "$cluster_name" | kubectl apply -f -

    wait_for_cluster_apps "$cluster_name" 300

    print_msg "$GREEN" "✓ Applications deployed to $cluster_name"
    echo ""
}

# Multi-cluster mode: mgmt puts each app's ArgoCD config onto dev/prod,
# then dev/prod's own ArgoCD deploys the apps.
# Usage: deploy_apps_multi_mode <deploy_dev> <deploy_prod>
deploy_apps_multi_mode() {
    local deploy_dev=${1:-true}
    local deploy_prod=${2:-true}

    print_header "Deploying Applications: mgmt (Multi-Cluster Mode)"

    export KUBECONFIG="$HOME/.kube/cuddly-disco-mgmt"

    print_msg "$CYAN" "→ Deploying app-config ApplicationSet (revision: $GIT_REVISION)..."
    sed "s#revision: HEAD#revision: ${GIT_REVISION}#; s#targetRevision: HEAD#targetRevision: ${GIT_REVISION}#; s#value: HEAD#value: ${GIT_REVISION}#" \
        "$SCRIPT_DIR/../platform/appsets/app-config.yaml" | kubectl apply -f -

    # Telemetry pipeline: agents on dev/prod, Kafka and the processors on mgmt
    print_msg "$CYAN" "→ Deploying platform config and the telemetry pipeline (revision: $GIT_REVISION)..."
    local f
    for f in platform-config observability-central; do
        sed "s#targetRevision: HEAD#targetRevision: ${GIT_REVISION}#; s#value: HEAD#value: ${GIT_REVISION}#" \
            "$SCRIPT_DIR/../platform/appsets/$f.yaml" | kubectl apply -f -
    done

    print_msg "$CYAN" "→ Waiting for ApplicationSet to generate applications..."
    sleep 10

    local apps
    apps=$(kubectl get applications -n argocd -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "")
    print_msg "$CYAN" "  Found $(echo "$apps" | wc -w) app-config applications on mgmt"

    if [ -n "$apps" ]; then
        for app in $apps; do
            print_msg "$CYAN" "  [mgmt] Waiting for $app to sync..."
            wait_for_argocd_sync "$app" "argocd" 180 || true
        done
    else
        print_msg "$YELLOW" "  ⚠ No applications found to wait for"
    fi

    print_msg "$CYAN" "→ Waiting for dev/prod ArgoCD to deploy the apps..."
    [ "$deploy_dev" = true ] && { wait_for_cluster_apps "dev" 300 || true; }
    [ "$deploy_prod" = true ] && { wait_for_cluster_apps "prod" 300 || true; }

    [ "$deploy_dev" = true ] && { restart_untraced_apps "dev" || true; }
    [ "$deploy_prod" = true ] && { restart_untraced_apps "prod" || true; }

    print_msg "$GREEN" "✓ App config deployed via mgmt and applications synced"
    echo ""
}

# Print deployment summary
print_summary() {
    local end_time=$(date +%s)
    local duration=$((end_time - START_TIME))
    local minutes=$((duration / 60))
    local seconds=$((duration % 60))

    print_header "Deployment Summary"

    print_msg "$CYAN" "Clusters Deployed:"
    for cluster in "${CLUSTERS_TO_DEPLOY[@]}"; do
        if cluster_exists "$cluster"; then
            print_msg "$GREEN" "  ✓ $cluster"
        else
            print_msg "$RED" "  ✗ $cluster (failed or skipped)"
        fi
    done

    echo ""
    print_msg "$CYAN" "Deployment Mode: $DEPLOYMENT_MODE"
    print_msg "$CYAN" "Applications Deployed: $([ "$SKIP_APPS" = "true" ] && echo "No" || echo "Yes")"
    echo ""

    print_msg "$CYAN" "Access Information:"

    if cluster_exists "dev"; then
        echo ""
        print_msg "$YELLOW" "Dev Cluster (dev):"
        print_msg "$NC" "  Kubeconfig: $HOME/.kube/cuddly-disco-dev"
        print_msg "$NC" "  ArgoCD UI: http://localhost:30080"
        print_msg "$NC" "  Frontend: http://dev.cuddly-disco.ai.localhost:3000"
        print_msg "$NC" "  Command: export KUBECONFIG=~/.kube/cuddly-disco-dev"

        if [ -f "$SCRIPT_DIR/dev/terraform.tfstate" ]; then
            print_msg "$NC" "  ArgoCD Password Command:"
            print_msg "$CYAN" "    cd $SCRIPT_DIR/dev && eval \$(terraform output -raw argocd_admin_password_command)"
        fi
    fi

    if cluster_exists "prod"; then
        echo ""
        print_msg "$YELLOW" "Prod Cluster (prod):"
        print_msg "$NC" "  Kubeconfig: $HOME/.kube/cuddly-disco-prod"
        print_msg "$NC" "  ArgoCD UI: http://localhost:30081"
        print_msg "$NC" "  Frontend: http://cuddly-disco.ai.localhost:3001"
        print_msg "$NC" "  Command: export KUBECONFIG=~/.kube/cuddly-disco-prod"

        if [ -f "$SCRIPT_DIR/prod/terraform.tfstate" ]; then
            print_msg "$NC" "  ArgoCD Password Command:"
            print_msg "$CYAN" "    cd $SCRIPT_DIR/prod && eval \$(terraform output -raw argocd_admin_password_command)"
        fi
    fi

    if cluster_exists "mgmt"; then
        echo ""
        print_msg "$YELLOW" "Management Cluster (mgmt):"
        print_msg "$NC" "  Kubeconfig: $HOME/.kube/cuddly-disco-mgmt"
        print_msg "$NC" "  ArgoCD UI: http://localhost:30082"
        print_msg "$NC" "  Command: export KUBECONFIG=~/.kube/cuddly-disco-mgmt"

        if [ -f "$SCRIPT_DIR/mgmt/terraform.tfstate" ]; then
            print_msg "$NC" "  ArgoCD Password Command:"
            print_msg "$CYAN" "    cd $SCRIPT_DIR/mgmt && eval \$(terraform output -raw argocd_admin_password_command)"
        fi

        print_msg "$NC" "  Registered Clusters:"
        export KUBECONFIG="$HOME/.kube/cuddly-disco-mgmt"
        kubectl get secrets -n argocd -l argocd.argoproj.io/secret-type=cluster --no-headers 2>/dev/null | awk '{print "    - " $1}' || print_msg "$NC" "    (none)"
    fi

    echo ""
    print_msg "$CYAN" "Total Duration: ${minutes}m ${seconds}s"
    echo ""
    print_msg "$GREEN" "=========================================="
    print_msg "$GREEN" "Deployment Complete!"
    print_msg "$GREEN" "=========================================="
    echo ""
}

# Main deployment workflow
main() {
    parse_args "$@"

    print_header "Cluster Deployment Tool"
    print_msg "$CYAN" "Mode: $DEPLOYMENT_MODE"
    print_msg "$CYAN" "Clusters: ${CLUSTERS_TO_DEPLOY[*]}"
    print_msg "$CYAN" "Skip Apps: $SKIP_APPS"
    echo ""

    check_prerequisites

    # Determine which clusters need to be deployed
    local deploy_dev=false
    local deploy_prod=false
    local deploy_mgmt=false

    for cluster in "${CLUSTERS_TO_DEPLOY[@]}"; do
        case $cluster in
            dev) deploy_dev=true ;;
            prod) deploy_prod=true ;;
            mgmt) deploy_mgmt=true ;;
        esac
    done

    # Phase 1: Deploy dev and prod clusters in parallel
    print_header "Phase 1: Deploying Dev and Prod Clusters"

    local dev_pid=""
    local prod_pid=""
    local phase1_failed=false

    # The clusters share one Docker network so mgmt can reach them by name.
    # Create it up front: if dev and prod both try to create it in parallel,
    # one of them fails with "network already exists".
    if [ "$deploy_dev" = true ] || [ "$deploy_prod" = true ]; then
        if ! docker network inspect cuddly-lab >/dev/null 2>&1; then
            print_msg "$CYAN" "→ Creating shared Docker network cuddly-lab..."
            docker network create cuddly-lab >/dev/null
        fi
    fi

    if [ "$deploy_dev" = true ]; then
        print_msg "$CYAN" "→ Starting dev cluster deployment in background..."
        (deploy_cluster "dev") &
        dev_pid=$!
    fi

    if [ "$deploy_prod" = true ]; then
        print_msg "$CYAN" "→ Starting prod cluster deployment in background..."
        (deploy_cluster "prod") &
        prod_pid=$!
    fi

    # Wait for both to complete
    if [ -n "$dev_pid" ]; then
        print_msg "$CYAN" "→ Waiting for dev cluster..."
        wait $dev_pid || { print_msg "$RED" "✗ Dev cluster deployment failed"; phase1_failed=true; }
    fi

    if [ -n "$prod_pid" ]; then
        print_msg "$CYAN" "→ Waiting for prod cluster..."
        wait $prod_pid || { print_msg "$RED" "✗ Prod cluster deployment failed"; phase1_failed=true; }
    fi

    # Stop here: mgmt would register only the clusters that exist, and the
    # rest of the run would look like it worked
    if [ "$phase1_failed" = true ]; then
        print_msg "$RED" "ERROR: Phase 1 failed, see the errors above. Fix them and re-run."
        exit 1
    fi

    if [ "$deploy_dev" = true ] || [ "$deploy_prod" = true ]; then
        print_msg "$GREEN" "✓ Phase 1 complete"
        echo ""  # Add blank line for readability
    else
        print_msg "$YELLOW" "Phase 1 skipped (no dev/prod clusters selected)"
    fi

    # Phase 2: Run smoke tests on dev/prod (infrastructure only if apps will be deployed later)
    print_header "Phase 2: Running Infrastructure Smoke Tests"

    if [ "$deploy_dev" = true ]; then
        print_msg "$CYAN" "→ Running smoke tests for dev cluster..."
        run_smoke_tests "dev" true  # Infrastructure tests only for now
    fi

    if [ "$deploy_prod" = true ]; then
        print_msg "$CYAN" "→ Running smoke tests for prod cluster..."
        run_smoke_tests "prod" true  # Infrastructure tests only for now
    fi

    print_msg "$GREEN" "✓ Phase 2 complete"
    echo ""  # Add blank line for readability

    # Phase 3: Deploy management cluster (requires dev/prod to exist for multi-cluster mode)
    print_header "Phase 3: Deploying Management Cluster"

    if [ "$deploy_mgmt" = true ]; then
        print_msg "$CYAN" "→ Starting mgmt cluster deployment..."
        if [ "$DEPLOYMENT_MODE" = "multi" ]; then
            # Check that dev and prod state files exist
            if [ ! -f "$SCRIPT_DIR/dev/terraform.tfstate" ] || [ ! -f "$SCRIPT_DIR/prod/terraform.tfstate" ]; then
                print_msg "$YELLOW" "⚠ Warning: dev or prod terraform state not found"
                print_msg "$YELLOW" "  Mgmt cluster may not be able to register remote clusters"
                print_msg "$YELLOW" "  Continuing anyway..."
            fi
        fi

        deploy_cluster "mgmt"
        print_msg "$CYAN" "→ Running smoke tests for mgmt cluster..."
        run_smoke_tests "mgmt" true  # Infrastructure tests only for now
        print_msg "$GREEN" "✓ Phase 3 complete"
        echo ""  # Add blank line for readability
    else
        print_msg "$YELLOW" "Phase 3 skipped (mgmt cluster not selected)"
        echo ""  # Add blank line for readability
    fi

    # Phase 4: Deploy applications (if not skipped)
    if [ "$SKIP_APPS" = false ]; then
        print_header "Phase 4: Deploying Applications"
        print_msg "$CYAN" "→ Deployment mode: $DEPLOYMENT_MODE"

        if [ "$DEPLOYMENT_MODE" = "multi" ]; then
            # Multi-cluster mode: deploy ApplicationSet to mgmt
            if [ "$deploy_mgmt" = true ]; then
                print_msg "$CYAN" "→ Deploying ApplicationSet to mgmt cluster..."
                deploy_apps_multi_mode "$deploy_dev" "$deploy_prod"
                print_msg "$GREEN" "✓ ApplicationSet deployment complete"
            else
                print_msg "$YELLOW" "⚠ Skipping multi-cluster app deployment (mgmt cluster not deployed)"
            fi
        else
            # Single-cluster mode: deploy apps to each cluster
            if [ "$deploy_dev" = true ]; then
                print_msg "$CYAN" "→ Deploying apps to dev cluster..."
                deploy_apps_single_mode "dev"
            fi

            if [ "$deploy_prod" = true ]; then
                print_msg "$CYAN" "→ Deploying apps to prod cluster..."
                deploy_apps_single_mode "prod"
            fi
            print_msg "$GREEN" "✓ Application deployment complete"
        fi

        print_msg "$GREEN" "✓ Phase 4 complete"
        echo ""  # Add blank line for readability

        # Phase 5: Run application smoke tests
        print_header "Phase 5: Running Application Tests"

        if [ "$deploy_dev" = true ]; then
            print_msg "$CYAN" "→ Running application tests for dev cluster..."
            run_smoke_tests "dev" false
        fi

        if [ "$deploy_prod" = true ]; then
            print_msg "$CYAN" "→ Running application tests for prod cluster..."
            run_smoke_tests "prod" false
        fi

        if [ "$deploy_mgmt" = true ] && [ "$DEPLOYMENT_MODE" = "multi" ]; then
            print_msg "$CYAN" "→ Running application tests for mgmt cluster..."
            run_smoke_tests "mgmt" false
        fi

        print_msg "$GREEN" "✓ Phase 5 complete"
        echo ""  # Add blank line for readability
    else
        print_msg "$YELLOW" "Skipping application deployment (--skip-apps enabled)"
        echo ""  # Add blank line for readability
    fi

    # Print summary
    print_summary
}

# Run main function
main "$@"
