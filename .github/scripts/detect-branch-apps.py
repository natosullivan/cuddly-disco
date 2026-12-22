#!/usr/bin/env python3
"""Work out which registered apps a PR changes, from each app's config.yaml.

Reads k8s/team-apps/*/config.yaml. An app with branch deployments enabled is
changed when the PR touches either of its two folders:
  - branchDeployments.source: the app's code (also the docker build context)
  - the folder config.yaml sits in: the app's Helm chart

Prints a JSON list of apps to deploy:
  [{"name": "frontend", "context": "apps/frontend"}, ...]

Usage: detect-branch-apps.py <file-with-changed-paths>
"""
import glob
import json
import os
import sys

import yaml


def under(path, folder):
    folder = folder.strip().rstrip("/")
    return bool(folder) and path.startswith(folder + "/")


changed = [line.strip() for line in open(sys.argv[1]) if line.strip()]
apps = []
errors = []
for config_path in sorted(glob.glob("k8s/team-apps/*/config.yaml")):
    with open(config_path) as f:
        config = yaml.safe_load(f) or {}
    branch = config.get("branchDeployments") or {}
    if not branch.get("enabled") or "dev" not in (config.get("environments") or []):
        continue
    source = (branch.get("source") or "").strip().rstrip("/")
    if not source:
        errors.append(f"{config_path}: branchDeployments.source is required when enabled")
        continue
    chart = os.path.dirname(config_path)
    if any(under(path, source) or under(path, chart) for path in changed):
        apps.append({"name": config["name"], "context": source})

if errors:
    print("\n".join(errors), file=sys.stderr)
    sys.exit(1)

print(json.dumps(apps))
