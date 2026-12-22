#!/bin/bash
# Prints which areas of the repo changed, as GitHub Actions outputs (key=true|false).
#
# Usage: detect-changes.sh <event_name> [changed-files-file]
#   On pull_request, compares the PR merge commit with main (HEAD^1..HEAD).
#   On any other event (push to main, manual run), every area is true, because the
#   release pipeline needs all of the app jobs to run.
#   Pass a file of paths (one per line) instead of using git, for testing.
set -euo pipefail

EVENT_NAME="${1:-}"
AREAS=(frontend backend apps terraform helm branch_naming)

all() {
  for a in "${AREAS[@]}"; do echo "$a=$1"; done
}

if [ "$EVENT_NAME" != "pull_request" ]; then
  all true
  exit 0
fi

if [ -n "${2:-}" ]; then
  CHANGED=$(cat "$2")
else
  CHANGED=$(git diff --name-only HEAD^1 HEAD)
fi

echo "Changed files:" >&2
echo "$CHANGED" | sed 's/^/  /' >&2

# A change to the CI workflow itself runs everything
if echo "$CHANGED" | grep -qE '^\.github/workflows/ci\.yml$'; then
  all true
  exit 0
fi

matches() {
  if echo "$CHANGED" | grep -qE "$1"; then echo true; else echo false; fi
}

# App code: anything in apps/<app>/ except its Helm chart and config.yaml, so a
# chart-only change skips the app's code tests (the helm checks still run)
CODE=$(echo "$CHANGED" | grep -vE '^apps/[^/]+/(chart/|config\.yaml$)' || true)
code_matches() {
  if echo "$CODE" | grep -qE "$1"; then echo true; else echo false; fi
}

frontend=$(code_matches '^(apps/frontend/|\.github/scripts/test-frontend-container\.sh$)')
backend=$(code_matches '^(apps/backend/|\.github/scripts/test-backend-container\.sh$)')
apps=false
if [ "$frontend" = true ] || [ "$backend" = true ]; then apps=true; fi

echo "frontend=$frontend"
echo "backend=$backend"
echo "apps=$apps"
echo "terraform=$(matches '^infrastructure/')"
echo "helm=$(matches '^(platform/|apps/[^/]+/(chart/|config\.yaml$))')"
echo "branch_naming=$(matches '^(infrastructure/(test-)?sanitize-branch-name\.sh|platform/app-config/templates/_helpers\.tpl)$')"
