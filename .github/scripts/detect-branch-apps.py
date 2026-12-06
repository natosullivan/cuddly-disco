#!/usr/bin/env python3
"""Work out which registered apps a PR changes, from each app's config.yaml.

Reads k8s/team-apps/*/config.yaml, matches branchDeployments.paths against the
files changed in the PR, and prints a JSON list of apps to deploy:
  [{"name": "frontend", "context": "apps/frontend"}, ...]

Usage: detect-branch-apps.py <file-with-changed-paths>
"""
import fnmatch
import glob
import json
import sys

import yaml

changed = [line.strip() for line in open(sys.argv[1]) if line.strip()]
apps = []
for config_path in sorted(glob.glob("k8s/team-apps/*/config.yaml")):
    with open(config_path) as f:
        config = yaml.safe_load(f) or {}
    branch = config.get("branchDeployments") or {}
    if not branch.get("enabled") or "dev" not in (config.get("environments") or []):
        continue
    patterns = branch.get("paths") or []
    # fnmatch's "*" also matches "/", so "apps/frontend/**" matches any depth
    if any(fnmatch.fnmatch(path, pattern) for path in changed for pattern in patterns):
        apps.append({"name": config["name"], "context": branch["buildContext"]})

print(json.dumps(apps))
