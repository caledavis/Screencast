#!/bin/bash
# Builds Screencast.app on GitHub's machines and downloads it to build/cloud/.
# Usage: Scripts/cloud-build.sh [--release]
#   --release  also publish it as a GitHub Release (version from Resources/Info.plist),
#              which is what the README's download link points to.
set -euo pipefail
cd "$(dirname "$0")/.."

RELEASE=false
[ "${1:-}" = "--release" ] && RELEASE=true

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
git fetch -q origin "$BRANCH"
if [ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/$BRANCH")" ]; then
  echo "Note: your local $BRANCH differs from GitHub's. GitHub builds what's pushed (git push first to include your changes)."
fi

OUT="$(gh workflow run build.yml --ref "$BRANCH" -f release="$RELEASE" 2>&1)"
echo "$OUT"
RUN_ID="$(grep -oE 'actions/runs/[0-9]+' <<<"$OUT" | grep -oE '[0-9]+$' || true)"
if [ -z "$RUN_ID" ]; then
  # Older gh doesn't print the run URL: take the newest dispatch run on this branch.
  sleep 5
  RUN_ID="$(gh run list --workflow build.yml --branch "$BRANCH" --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId')"
fi
[ -n "$RUN_ID" ] || { echo "Couldn't find the run; check: gh run list --workflow build.yml"; exit 1; }

gh run watch "$RUN_ID" --exit-status

rm -rf build/cloud && mkdir -p build/cloud
gh run download "$RUN_ID" --name Screencast --dir build/cloud
ditto -x -k build/cloud/Screencast.zip build/cloud
echo "Downloaded build/cloud/Screencast.app"
$RELEASE && echo "Released: $(gh release view --json url --jq .url)"
true
