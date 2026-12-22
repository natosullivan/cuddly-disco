#!/usr/bin/env python3
"""Work out which registered apps a PR changes, from each app's config.yaml.

Reads apps/*/config.yaml. An app with branch deployments enabled is changed
when the PR touches anything in its folder (apps/<app>/: code, chart/ or
config.yaml). The folder is also the docker build context.

Prints a JSON list of apps to deploy:
  [{"name": "frontend", "context": "apps/frontend"}, ...]

Usage: detect-branch-apps.py <file-with-changed-paths>
"""
import glob
import json
import os
import sys

import yaml

changed = [line.strip() for line in open(sys.argv[1]) if line.strip()]
apps = []
errors = []
for config_path in sorted(glob.glob("apps/*/config.yaml")):
    with open(config_path) as f:
        config = yaml.safe_load(f) or {}
    folder = os.path.dirname(config_path)
    if config.get("name") != os.path.basename(folder):
        errors.append(f"{config_path}: name must match the folder name ({os.path.basename(folder)})")
        continue
    branch = config.get("branchDeployments") or {}
    if not branch.get("enabled") or "dev" not in (config.get("environments") or []):
        continue
    if any(path.startswith(folder + "/") for path in changed):
        apps.append({"name": config["name"], "context": folder})

if errors:
    print("\n".join(errors), file=sys.stderr)
    sys.exit(1)

print(json.dumps(apps))
