#!/bin/bash
# Tests for sanitize-branch-name.sh, and a check that it gives the same result
# as the ArgoCD expression in k8s/platform/app-config (rendered with helm, which
# uses the same Go template + Sprig functions as ArgoCD ApplicationSets).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/sanitize-branch-name.sh"
HELPERS="$SCRIPT_DIR/../k8s/platform/app-config/templates/_helpers.tpl"

# input|expected
CASES=(
  "feature/add-user-auth|add-user-auth"
  "Feature/Add_User.Auth|add-user-auth"
  "fix/bug-123|bug-123"
  "bugfix/login//page|login-page"
  "my-branch|my-branch"
  "PROJ-123/implement-feature|proj-123-implement-feature"
  "feature/nested/path/name|nested-path-name"
  "user/nat/experiment|user-nat-experiment"
  "feature/--weird--|weird"
  "features/not-a-prefix|features-not-a-prefix"
  "feature/this-is-a-very-long-branch-name-that-goes-past-forty-chars|this-is-a-very-long-branch-name-that-goe"
  "feature/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-b|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
)

# Build a throwaway chart that evaluates the ArgoCD expression with helm
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
EXPR=$(sed -n '/define "app-config.branchSlug"/,/end -/p' "$HELPERS" | grep -o '{{ regexReplaceAll.*}}' | sed 's/`}}$//; s/\.branch/.Values.branch/')
mkdir -p "$TMP/c/templates"
printf 'apiVersion: v2\nname: c\nversion: 0.1.0\n' > "$TMP/c/Chart.yaml"
printf 'slug: %s\n' "$EXPR" > "$TMP/c/templates/out.yaml"

pass=0; fail=0
for c in "${CASES[@]}"; do
  in="${c%%|*}"; want="${c#*|}"
  got=$(sanitize_branch_name "$in")
  if command -v helm >/dev/null; then
    argo=$(helm template "$TMP/c" --set-string branch="$in" | sed -n 's/^slug: //p')
  elif [ "${CI:-}" = "true" ]; then
    echo "helm is required in CI to check the ArgoCD expression"; exit 1
  else
    argo="$want"
  fi
  if [ "$got" = "$want" ] && [ "$argo" = "$want" ]; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL: '$in' want='$want' script='$got' argocd='$argo'"
  fi
done
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
