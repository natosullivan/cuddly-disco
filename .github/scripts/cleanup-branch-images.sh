#!/bin/bash
# Deletes branch deployment images (tags "<branch>-<sha8>") from GHCR.
#
# Usage:
#   cleanup-branch-images.sh branch <branch-identifier>
#       Delete every image version of every app tagged only <branch>-<sha8>.
#       Run when a PR is closed or merged.
#   cleanup-branch-images.sh stale <days>
#       Delete branch image versions not updated for <days> days, except those
#       belonging to an open PR. A backstop for PRs whose cleanup didn't run.
#
# A version is only deleted if EVERY tag on it is a branch tag, so release
# images (v1.2.3, latest) are never touched, and untagged versions are left alone.
#
# Env:
#   GITHUB_REPOSITORY  owner/repo (set by GitHub Actions)
#   GH_TOKEN           token with packages: write (and pull-requests: read for stale)
#   DRY_RUN=true       print what would be deleted, delete nothing
#   VERSIONS_DIR       for testing: read <app>.json from here instead of the API
#   OPEN_BRANCHES      for testing (stale): space-separated branch identifiers of open PRs
set -euo pipefail

MODE="${1:-}"
ARG="${2:-}"
DRY_RUN="${DRY_RUN:-false}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$SCRIPT_DIR/../.."
OWNER="${GITHUB_REPOSITORY%%/*}"
REPO="${GITHUB_REPOSITORY#*/}"

usage() { sed -n '4,12p' "$0" >&2; exit 1; }

case "$MODE" in
  branch)
    [[ "$ARG" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || { echo "Invalid branch identifier: '$ARG'" >&2; exit 1; }
    ;;
  stale)
    [[ "$ARG" =~ ^[0-9]+$ ]] || usage
    ;;
  *) usage ;;
esac

# Apps that can have branch deployments: every registered app
APPS=$(sed -n 's/^name:[[:space:]]*//p' "$REPO_ROOT"/k8s/team-apps/*/config.yaml | tr -d '"'"'")

if [ -z "${VERSIONS_DIR:-}" ]; then
  if [ "$(gh api "users/$OWNER" --jq .type)" = "Organization" ]; then
    API_BASE="orgs/$OWNER/packages/container"
  else
    API_BASE="users/$OWNER/packages/container"
  fi
fi

if [ "$MODE" = "stale" ]; then
  if [ -z "${OPEN_BRANCHES+x}" ]; then
    OPEN_BRANCHES=""
    for ref in $(gh pr list --repo "$GITHUB_REPOSITORY" --state open --limit 500 --json headRefName --jq '.[].headRefName'); do
      OPEN_BRANCHES+="$(bash "$REPO_ROOT/infrastructure/sanitize-branch-name.sh" "$ref") "
    done
  fi
  CUTOFF=$(date -u -d "-$ARG days" +%Y-%m-%dT%H:%M:%SZ)
  echo "Deleting branch images not updated since $CUTOFF; keeping open PRs: ${OPEN_BRANCHES:-none}"
fi

list_versions() {
  local app=$1
  if [ -n "${VERSIONS_DIR:-}" ]; then
    cat "$VERSIONS_DIR/$app.json" 2>/dev/null || echo '[]'
  else
    # 404 means the app has no package yet
    gh api --paginate "$API_BASE/$REPO%2F$app/versions" 2>/dev/null | jq -s 'add // []' || echo '[]'
  fi
}

# Prints "<id> <tags>" for each version to delete
select_versions() {
  if [ "$MODE" = "branch" ]; then
    jq -r --arg b "$ARG" '
      .[] | (.metadata.container.tags // []) as $t
      | select(($t | length) > 0 and all($t[]; test("^" + $b + "-[0-9a-f]{8}$")))
      | "\(.id) \($t | join(","))"'
  else
    jq -r --arg cutoff "$CUTOFF" --arg open "$OPEN_BRANCHES" '
      ($open | split(" ") | map(select(. != ""))) as $keep
      | .[] | (.metadata.container.tags // []) as $t
      | select(($t | length) > 0 and all($t[]; test("^[a-z0-9-]+-[0-9a-f]{8}$")))
      | select(.updated_at < $cutoff)
      | select(all($t[]; .[:-9] as $b | ($keep | index($b)) == null))
      | "\(.id) \($t | join(","))"'
  fi
}

deleted=0
for app in $APPS; do
  while read -r id tags; do
    [ -n "$id" ] || continue
    if [ "$DRY_RUN" = "true" ] || [ -n "${VERSIONS_DIR:-}" ]; then
      echo "would delete $app:$tags (version $id)"
    else
      gh api --method DELETE "$API_BASE/$REPO%2F$app/versions/$id" >/dev/null
      echo "deleted $app:$tags (version $id)"
    fi
    deleted=$((deleted + 1))
  done < <(list_versions "$app" | select_versions)
done
echo "$deleted image version(s) $( [ "$DRY_RUN" = "true" ] || [ -n "${VERSIONS_DIR:-}" ] && echo "to delete" || echo "deleted")"
