#!/bin/bash
# Builds Screencast.app on GitHub's machines and downloads it to build/.
# Usage: Scripts/cloud-build.sh   (builds the current branch as pushed to GitHub)
set -euo pipefail
cd "$(dirname "$0")/.."

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
git fetch -q origin "$BRANCH"
if [ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/$BRANCH")" ]; then
  echo "Note: your local $BRANCH differs from GitHub's. GitHub builds what's pushed (git push first to include your changes)."
fi

START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
gh workflow run build.yml --ref "$BRANCH"
echo "Waiting for the run to start…"
RUN_ID=""
for _ in $(seq 1 30); do
  RUN_ID="$(gh run list --workflow build.yml --branch "$BRANCH" --event workflow_dispatch --limit 1 \
    --json databaseId,createdAt --jq ".[] | select(.createdAt >= \"$START\") | .databaseId")"
  [ -n "$RUN_ID" ] && break
  sleep 2
done
[ -n "$RUN_ID" ] || { echo "Couldn't find the run; check: gh run list --workflow build.yml"; exit 1; }

gh run watch "$RUN_ID" --exit-status

rm -rf build/cloud && mkdir -p build/cloud
gh run download "$RUN_ID" --name Screencast --dir build/cloud
rm -rf build/cloud/Screencast.app
ditto -x -k build/cloud/Screencast.zip build/cloud
echo "Downloaded build/cloud/Screencast.app"
