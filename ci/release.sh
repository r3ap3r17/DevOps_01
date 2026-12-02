#!/usr/bin/env bash
# Give the images of one commit a readable release tag.
# Called by the release job in ci.yml after release-please has created the git tag.
#
#   usage: release.sh <vX.Y.Z> <full-commit-sha>
#   needs: IMAGE_PREFIX (e.g. ghcr.io/owner/repo), docker logged in to the registry
#
# For each service:  <svc>:sha-<commit>   -> <svc>:<vX.Y.Z>
# Images are copied inside the registry (no pull, no rebuild), so the release has
# exactly the digest CI built, scanned and tested.
# A release tag is never moved: if it already points at other images, this fails.
set -euo pipefail

release="${1:?usage: release.sh <vX.Y.Z> <commit>}"
commit="${2:?usage: release.sh <vX.Y.Z> <commit>}"
prefix="${IMAGE_PREFIX:?IMAGE_PREFIX is not set}"
services="${SERVICES:-vote result worker}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

if ! [[ "$release" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::'${release}' is not a release tag. Use vX.Y.Z, e.g. v1.4.0." >&2
  exit 1
fi

# Digest of a tag, or nothing if the tag does not exist.
digest() {
  { docker buildx imagetools inspect "$1" 2>/dev/null || true; } | awk '/^Digest:/ { print $2; exit }'
}

# 1. Check every service first, so a release is all or nothing.
for svc in $services; do
  src="${prefix}/${svc}:sha-${commit}"
  dst="${prefix}/${svc}:${release}"
  new="$(digest "$src")"
  if [ -z "$new" ]; then
    echo "::error::${src} does not exist. The commit's publish job has not pushed it; re-run the release job once it has." >&2
    exit 1
  fi
  current="$(digest "$dst")"
  if [ -n "$current" ] && [ "$current" != "$new" ]; then
    echo "::error::${dst} already points at other images (${current}). Release tags are never moved; cut a new version." >&2
    exit 1
  fi
done

{
  echo "### Release ${release} = ${commit:0:12}"
  echo ""
  echo "| service | image | digest |"
  echo "|---|---|---|"
} >> "$summary"

# 2. Copy the tags inside the registry (no pull, same digest).
for svc in $services; do
  src="${prefix}/${svc}:sha-${commit}"
  dst="${prefix}/${svc}:${release}"
  new="$(digest "$src")"
  if [ "$(digest "$dst")" = "$new" ]; then
    echo "${svc}: ${release} already exists, nothing to do."
  else
    docker buildx imagetools create --tag "$dst" "$src"
    echo "${svc}: ${release} -> ${commit:0:12} (${new})"
  fi
  echo "| ${svc} | \`${dst}\` | \`${new:7:12}\` |" >> "$summary"
done
