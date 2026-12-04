#!/usr/bin/env bash
# Create a GitHub release recording an exact pushed container digest.
# Env: IMAGE, VERSION, IMAGE_REF, DIGEST, SOURCE_SHA, GITHUB_REPOSITORY, GH_TOKEN
set -euo pipefail
[[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::invalid digest: $DIGEST"; exit 1; }
[[ "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::invalid source sha: $SOURCE_SHA"; exit 1; }
tag="containers/${IMAGE}/${VERSION}/${DIGEST#sha256:}-${SOURCE_SHA}"
exists() { gh release view "$tag" --repo "$GITHUB_REPOSITORY" --json tagName >/dev/null 2>&1; }
if exists; then
  echo "Release $tag already exists; nothing to do."
  exit 0
fi
if ! gh release create "$tag" --repo "$GITHUB_REPOSITORY" --target "$SOURCE_SHA" --latest=false \
  --title "${IMAGE} ${VERSION} (${DIGEST:7:12})" \
  --notes "Image: \`${IMAGE_REF}@${DIGEST}\`
Source: ${SOURCE_SHA}"; then
  if exists; then
    echo "Release $tag was created concurrently; nothing to do."
    exit 0
  fi
  echo "::error::failed to create release $tag"
  exit 1
fi
