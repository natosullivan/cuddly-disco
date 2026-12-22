# CI/CD Pipeline

This document describes the GitHub Actions continuous integration and deployment pipeline for cuddly-disco.

## Overview

The project uses GitHub Actions for continuous integration and deployment:
- **Workflow File:** `.github/workflows/ci.yml`
- **Triggers:** Push and pull requests to `main` branch
- **Jobs (in dependency order):**
  1. `frontend-tests`: Runs Vitest unit tests with Node.js 20 (parallel)
  2. `backend-tests`: Runs pytest unit tests with Python 3.11 (parallel)
  3. `build-containers`: Builds Docker images and saves as artifacts (parallel)
  4. `container-tests`: Loads images and runs integration tests (depends on all tests + build)
  5. `semantic-release`: Creates version tags and releases (main branch only, depends on all tests)
  6. `publish-images`: Publishes to GitHub Container Registry (depends on semantic-release)
  7. `update-helm-charts`: Updates Helm chart versions in Git (depends on semantic-release + publish-images)
  - Also on PRs, only when their area changed: `terraform-checks`, `helm-checks`, `branch-naming-test` (see below)

## Only Running What Changed

On pull requests, the `changes` job (`.github/scripts/detect-changes.sh`) compares the PR with `main` and turns each check on only if its area changed. Skipped jobs show as "skipped", not failed.

| Area changed | Jobs that run |
|---|---|
| `apps/frontend/**` (except `chart/` and `config.yaml`) | `frontend-tests`, `build-containers`, `container-tests` |
| `apps/backend/**` (except `chart/` and `config.yaml`) | `backend-tests`, `build-containers`, `container-tests` |
| `infrastructure/**` | `terraform-checks`: `terraform fmt -check`, `terraform validate` for dev/prod/mgmt/localdev, `bash -n` on scripts |
| `platform/**`, `apps/*/chart/**`, `apps/*/config.yaml` | `helm-checks`: ApplicationSet YAML parse, `helm lint` of each app chart with dev and prod values, `helm lint` + render of `app-config` for every `config.yaml` |
| `sanitize-branch-name.sh`, its test, or `app-config/templates/_helpers.tpl` | `branch-naming-test`: the CI script and the ArgoCD expression must give the same branch name |
| `.github/workflows/ci.yml` | everything |

Pushes to `main` and manual runs (prod promotion) run every job, because the release jobs need the app jobs to have run. Changes to docs alone run nothing.

To test the detection locally, pass a file of paths: `bash .github/scripts/detect-changes.sh pull_request changed.txt`.

## Job Dependencies

The pipeline ensures quality gates:
- `container-tests` depends on `frontend-tests`, `backend-tests`, and `build-containers`
- **If any test fails, the pipeline stops and no images are published**
- `semantic-release` runs only on main branch after all tests pass
- `publish-images` runs only if a new release was created
- `update-helm-charts` runs only if images were successfully published

## Container Build Job

The `build-containers` job creates reusable Docker images:
1. Builds both backend and frontend Docker images
2. Saves images as tar files using `docker save`
3. Uploads images as GitHub Actions artifacts (retained for 1 day)
4. These artifacts can be reused by multiple downstream jobs (testing, publishing, etc.)

## Container Integration Tests

The `container-tests` job validates the full Docker deployment:
1. Downloads backend and frontend image artifacts
2. Loads images using `docker load`
3. Starts backend container and waits for health check
4. Runs backend integration tests (`.github/scripts/test-backend-container.sh`)
   - Validates `/health` endpoint returns healthy status
   - Validates `/api/message` endpoint returns 200 with valid JSON
   - Verifies message content matches expected values
5. Starts frontend container with environment variables on **port 3001** (avoids conflicts with local k8s)
6. Runs frontend integration tests (`.github/scripts/test-frontend-container.sh`)
   - Uses configurable PORT (defaults to 3001)
   - Validates frontend is accessible and returns 200
   - Verifies HTML contains app title
   - Verifies Next.js bundle is loaded (`_next/static`)
   - Validates server-side rendering (pre-rendered content)
   - **Tests backend unavailability handling** (graceful degradation with timeout)
   - Tests health endpoint at `/api/health`
7. Shows container logs on failure for debugging
8. Always cleans up containers after tests

## Semantic Release

The `semantic-release` job automates versioning (main branch only):
- **Configuration:** `.releaserc.json` and `package.json` at repository root
- **Commit Convention:** Uses conventional commits (Angular style)
  - `fix:` commits → patch version bump (1.0.x)
  - `feat:` commits → minor version bump (1.x.0)
  - `BREAKING CHANGE:` in body → major version bump (x.0.0)
- **Outputs:**
  - `version`: The new semantic version (e.g., "1.2.3")
  - `released`: Boolean indicating if a release was created
- **Actions Performed:**
  - Analyzes commits since last release
  - Determines version bump type
  - Creates Git tag with new version
  - Generates release notes
  - Creates GitHub release

## Container Publishing

The `publish-images` job publishes to GitHub Container Registry:
- **Registry:** `ghcr.io` (GitHub Container Registry)
- **Runs Only If:** `semantic-release` created a new release
- **Process:**
  1. Downloads built container artifacts
  2. Loads Docker images
  3. Tags images with semantic version and `latest`
  4. Pushes to `ghcr.io/natosullivan/cuddly-disco/backend:VERSION`
  5. Pushes to `ghcr.io/natosullivan/cuddly-disco/frontend:VERSION`
- **Permissions:** Requires `packages: write` permission
- **Version Sync:** Image versions exactly match Git tags created by semantic-release

## Helm Chart Version Updates

The `update-helm-charts` job automatically updates Helm chart version tags in Git:
- **Runs Only If:** Images were successfully published to registry
- **Process:**
  1. Uses `sed` to update `apps/frontend/chart/values-dev.yaml` → `image.tag` with new version
  2. Uses `sed` to update `apps/backend/chart/values-dev.yaml` → `image.tag` with new version
  3. Commits changes with message: `chore: Update Helm chart versions to VERSION [skip ci]`
  4. Pushes commit to main branch
- **Bot Token:** Uses `BOT_GITHUB_TOKEN` secret (PAT) instead of `GITHUB_TOKEN`
  - This allows the commit to trigger ArgoCD webhooks
  - `GITHUB_TOKEN` won't trigger webhooks (GitHub prevents recursive workflows)
- **Skip CI:** Commit message includes `[skip ci]` to prevent infinite loops
- **GitOps Integration:** ArgoCD detects the Git change and automatically syncs new versions to Kubernetes

### Setting up the Bot Token

1. Create a GitHub Personal Access Token (PAT) with `repo` scope
2. Add it as a repository secret named `BOT_GITHUB_TOKEN`
3. The token enables the version bump commit to trigger ArgoCD's Git polling/webhooks

## Pipeline Architecture Benefits

This architecture ensures:
- Docker containers are tested before deployment
- Version numbers are consistent across Git tags, Docker images, and Helm charts
- Images are only published after all tests pass
- Helm charts are automatically updated when new versions are released
- ArgoCD can automatically deploy new versions via GitOps
- No manual version management required

## See Also

- [Development Guide](../CLAUDE.md) - Local development and testing
- [Kubernetes Deployment](./KUBERNETES-DEPLOYMENT.md) - How deployed containers run in K8s

## Branch Deployments Workflow

`.github/workflows/branch-deployments.yml` runs on PRs against `main` (not forks):

1. **Detect:** works out the branch identifier (`infrastructure/sanitize-branch-name.sh`)
   and which apps the PR changes: an app is changed if the PR touches anything in
   its folder, `apps/<app>/` (code, `chart/` or `config.yaml`). See
   `.github/scripts/detect-branch-apps.py`.
2. **Build:** builds and pushes `ghcr.io/<repo>/<app>:<branch>-<first 8 of SHA>` for each changed app.
3. **Label:** adds `branch-<app>` to the PR, after the images exist.

dev's ArgoCD picks up labelled PRs and deploys `<app>-<branch>` (reach it with
`X-Version: <branch>`). Nothing is committed back to the repo, and no release is
created. See [PLATFORM-APPS.md](./PLATFORM-APPS.md).

## Cleanup Branch Images Workflow

`.github/workflows/cleanup-branch-images.yml` deletes branch deployment images from GHCR
(`.github/scripts/cleanup-branch-images.sh`):

- **PR closed or merged:** deletes every `<app>:<branch>-<sha8>` image for that PR's branch.
  It shares the branch deployments concurrency group, so closing a PR also cancels a
  build still running for it.
- **Weekly (Sundays 03:00 UTC):** deletes branch images not updated for 14 days, except
  those of open PRs. Catches PRs closed before this workflow existed or whose cleanup failed.
- **Manual run:** choose the age, with a dry run on by default.

A version is deleted only if every tag on it matches `<branch>-<sha8>`, so release images
(`v1.2.3`, `latest`) and untagged versions are never touched. Branch images are built with
`provenance: false` so each is a single manifest with nothing left behind.

The workflow's `GITHUB_TOKEN` can delete only from packages this repo's workflows can
manage (package settings → Manage Actions access → this repo with Admin). Packages first
pushed by this repo's workflows get that access automatically.

Test the selection logic locally against sample data:

```bash
mkdir /tmp/v && echo '[{"id":1,"updated_at":"2026-01-01T00:00:00Z","metadata":{"container":{"tags":["my-branch-1234abcd"]}}}]' > /tmp/v/frontend.json
GITHUB_REPOSITORY=natosullivan/cuddly-disco VERSIONS_DIR=/tmp/v bash .github/scripts/cleanup-branch-images.sh branch my-branch
```

