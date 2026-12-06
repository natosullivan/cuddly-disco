#!/bin/bash
# Turn a git branch name into the branch identifier used for branch deployments.
# The same value is used for the instance name (<app>-<branch>), the X-Version
# header, version.name and the image tag prefix (<branch>-<sha>).
#
# MUST match the ArgoCD expression in k8s/platform/app-config/templates/_helpers.tpl
# (app-config.branchSlug). test-sanitize-branch-name.sh checks both agree.
#
# Rule:
#   1. lowercase
#   2. strip one type prefix: feature/ bugfix/ hotfix/ release/ feat/ fix/ chore/ docs/ test/ refactor/
#   3. replace every run of characters that aren't [a-z0-9] with "-"
#   4. trim leading/trailing "-"
#   5. truncate to 40 characters, then trim "-" again
#
# Usage: sanitize-branch-name.sh feature/Add_User-Auth   ->  add-user-auth

sanitize_branch_name() {
    local s
    s=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    s=$(printf '%s' "$s" | sed -E 's#^(feature|bugfix|hotfix|release|feat|fix|chore|docs|test|refactor)/##')
    s=$(printf '%s' "$s" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
    s=$(printf '%s' "$s" | cut -c1-40 | sed -E 's/^-+//; s/-+$//')
    printf '%s\n' "$s"
}

if [ "${BASH_SOURCE[0]}" == "${0}" ]; then
    if [ -z "$1" ]; then
        echo "Usage: $0 <branch-name>" >&2
        exit 1
    fi
    sanitize_branch_name "$1"
fi
