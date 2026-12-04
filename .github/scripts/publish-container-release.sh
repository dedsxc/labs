#!/usr/bin/env bash
# Publish a GitHub Release for a container image that was just pushed to GHCR.
#
# The release body records the pinned, copy-pasteable reference:
#   ghcr.io/dedsxc/<container>:<version>@sha256:<digest>
#
# Inputs (environment variables, all required unless a default is shown):
#   CONTAINER          image name, the folder name under containers/
#   IMAGE_VERSION      exact pushed tag, the output of containers/<name>/VERSION
#   IMAGE_DIGEST       final pushed manifest/index digest (sha256:<64 hex>),
#                      the `digest` output of docker/build-push-action
#   IMAGE_PLATFORMS    comma separated platforms, e.g. linux/amd64,linux/arm64
#   TARGET_SHA         source commit the image was built from (github.sha)
#   GITHUB_REPOSITORY  owner/repo hosting the release
#   IMAGE_REGISTRY     default: ghcr.io
#   IMAGE_NAMESPACE    default: dedsxc
#   GH_TOKEN           token used by the gh CLI (the workflow GITHUB_TOKEN)
#
# Semantics:
#   - Tags are namespaced as container/<container>/<version> so they never
#     collide with release-please Helm tags (<chart>-<version>) or across images.
#   - Moving aliases (latest, main, master, dev, edge, nightly, canary) and empty
#     versions are not releases: the script logs a notice and exits 0.
#   - Releases are created with --latest=false so container images never take
#     the repository "Latest" badge from the Helm chart releases.
#   - A release is identified by its exact image reference. If a release that
#     already records the same image:version@digest exists, this is a no-op
#     (workflow re-run).
#   - Existing releases and tags are never edited, deleted or moved. When
#     container/<container>/<version> is already taken by another digest or its
#     tag points to another commit (e.g. a base image digest bump that keeps the
#     same version), the rebuild is published under the immutable
#     container/<container>/<version>-<first 12 hex of digest> tag instead.
#     If that tag is taken too, the script fails without touching anything.
#   - The tag is created through the git refs API before the release, which is
#     atomic: a concurrent run creating the same tag gets a 422 and re-checks
#     the state instead of attaching its release to someone else's tag.
set -euo pipefail

log() { printf '%s\n' "$*" >&2; }
notice() { printf '::notice::%s\n' "$*" >&2; }
die() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

CONTAINER=${CONTAINER-}
IMAGE_VERSION=${IMAGE_VERSION-}
IMAGE_DIGEST=${IMAGE_DIGEST-}
IMAGE_PLATFORMS=${IMAGE_PLATFORMS-}
TARGET_SHA=${TARGET_SHA-}
REPO=${GITHUB_REPOSITORY-}
IMAGE_REGISTRY=${IMAGE_REGISTRY:-ghcr.io}
IMAGE_NAMESPACE=${IMAGE_NAMESPACE:-dedsxc}

# --- Input validation -------------------------------------------------------
# Patterns are anchored and newline-free values are required: bash [[ =~ ]]
# matches against the whole string, so a trailing newline fails the pattern.

[[ "$CONTAINER" =~ ^[a-z0-9]+([._-][a-z0-9]+)*$ && ${#CONTAINER} -le 128 ]] ||
  die "Invalid container name: '$CONTAINER'"

shopt -s nocasematch
case "$IMAGE_VERSION" in
  '' | latest | main | master | dev | edge | nightly | canary)
    shopt -u nocasematch
    notice "Skipping GitHub Release for $CONTAINER: '${IMAGE_VERSION:-<empty>}' is a moving alias, not a versioned release."
    exit 0
    ;;
esac
shopt -u nocasematch

# Docker tag grammar, restricted further to stay a valid git ref component.
[[ "$IMAGE_VERSION" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] ||
  die "Invalid image version: '$IMAGE_VERSION'"
[[ "$IMAGE_VERSION" != *..* && "$IMAGE_VERSION" != *. && "$IMAGE_VERSION" != *.lock ]] ||
  die "Image version is not usable in a git tag: '$IMAGE_VERSION'"
[[ "${IMAGE_VERSION,,}" != null ]] ||
  die "Image version is 'null': the VERSION script probably failed"

[[ "$IMAGE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] ||
  die "Invalid or missing image digest '$IMAGE_DIGEST': refusing to publish a release without a successful push"

[[ "$IMAGE_PLATFORMS" =~ ^linux/[a-z0-9]+(/[a-z0-9]+)?(,linux/[a-z0-9]+(/[a-z0-9]+)?)*$ ]] ||
  die "Invalid platforms: '$IMAGE_PLATFORMS'"

[[ "$TARGET_SHA" =~ ^[0-9a-f]{40}$ ]] || die "Invalid target commit SHA: '$TARGET_SHA'"
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "Invalid repository: '$REPO'"
[[ "$IMAGE_REGISTRY" =~ ^[a-z0-9.-]+(:[0-9]+)?$ ]] || die "Invalid registry: '$IMAGE_REGISTRY'"
[[ "$IMAGE_NAMESPACE" =~ ^[a-z0-9]+([._-][a-z0-9]+)*$ ]] || die "Invalid namespace: '$IMAGE_NAMESPACE'"

IMAGE="$IMAGE_REGISTRY/$IMAGE_NAMESPACE/$CONTAINER"
IMAGE_REF="$IMAGE:$IMAGE_VERSION@$IMAGE_DIGEST"
SHORT_DIGEST=${IMAGE_DIGEST#sha256:}
SHORT_DIGEST=${SHORT_DIGEST:0:12}
PRIMARY_TAG="container/$CONTAINER/$IMAGE_VERSION"
REBUILD_TAG="$PRIMARY_TAG-$SHORT_DIGEST"

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# --- GitHub helpers ---------------------------------------------------------

# release_state TAG -> prints "absent", "match" or "mismatch" (exit 0),
# or fails on an unexpected gh error.
release_state() {
  local tag=$1 out err
  if out=$(gh release view "$tag" --repo "$REPO" --json tagName,targetCommitish,body,url 2>"$WORKDIR/err"); then
    if jq -r '.body // ""' <<<"$out" | tr -d '\r' | grep -qxF -- "$IMAGE_REF"; then
      log "Release $tag already records $IMAGE_REF ($(jq -r '.url // ""' <<<"$out"))"
      printf 'match\n'
    else
      log "Release $tag exists for a different image reference"
      printf 'mismatch\n'
    fi
    return 0
  fi
  err=$(<"$WORKDIR/err")
  if [[ "$err" == *"release not found"* ]]; then
    printf 'absent\n'
    return 0
  fi
  log "$err"
  die "Unable to query release $tag"
}

# tag_commit TAG -> prints the commit SHA the tag points to, or nothing when
# the tag does not exist. Annotated tags are dereferenced.
tag_commit() {
  local tag=$1 out err type sha depth
  if ! out=$(gh api "repos/$REPO/git/ref/tags/$tag" --jq '.object.type + " " + .object.sha' 2>"$WORKDIR/err"); then
    err=$(<"$WORKDIR/err")
    [[ "$err" == *"HTTP 404"* ]] && return 0
    log "$err"
    die "Unable to query tag $tag"
  fi
  read -r type sha <<<"$out"
  depth=0
  while [[ "$type" == tag && $depth -lt 5 ]]; do
    out=$(gh api "repos/$REPO/git/tags/$sha" --jq '.object.type + " " + .object.sha') ||
      die "Unable to dereference annotated tag $tag"
    read -r type sha <<<"$out"
    depth=$((depth + 1))
  done
  [[ "$type" == commit && "$sha" =~ ^[0-9a-f]{40}$ ]] || die "Tag $tag does not resolve to a commit"
  printf '%s\n' "$sha"
}

write_notes() {
  local file=$1 tag=$2
  {
    printf '## %s `%s`\n\n' "$CONTAINER" "$IMAGE_VERSION"
    if [[ "$tag" == "$REBUILD_TAG" ]]; then
      printf 'Rebuild of `%s` with a new digest. The previous build keeps its own release.\n\n' "$IMAGE_VERSION"
    fi
    printf 'Pinned image reference:\n\n'
    printf '```text\n%s\n```\n\n' "$IMAGE_REF"
    printf '| Field | Value |\n| --- | --- |\n'
    printf '| Image | `%s` |\n' "$IMAGE"
    printf '| Version tag | `%s` |\n' "$IMAGE_VERSION"
    printf '| Digest | `%s` |\n' "$IMAGE_DIGEST"
    printf '| Platforms | `%s` |\n' "${IMAGE_PLATFORMS//,/, }"
    printf '| Source commit | [`%s`](https://github.com/%s/commit/%s) |\n' "${TARGET_SHA:0:12}" "$REPO" "$TARGET_SHA"
  } >"$file"
}

# Note: publish runs in an `||` context where errexit is disabled, so every
# command substitution that may call die is followed by an explicit `|| exit 1`.
# publish TAG -> 0 when the release exists (created now or already there),
# 2 when the tag is taken by another digest/commit. Fails on any other error.
publish() {
  local tag=$1 title=$2 state commit notes="$WORKDIR/notes.md"

  state=$(release_state "$tag") || exit 1
  case "$state" in
    match) notice "Release $tag already published for $IMAGE_REF, nothing to do." && return 0 ;;
    mismatch) return 2 ;;
  esac

  commit=$(tag_commit "$tag") || exit 1
  if [[ -z "$commit" ]]; then
    # Atomic: fails with 422 if a concurrent run created the tag meanwhile.
    if gh api --method POST "repos/$REPO/git/refs" \
      -f "ref=refs/tags/$tag" -f "sha=$TARGET_SHA" --silent 2>"$WORKDIR/err"; then
      log "Created tag $tag at $TARGET_SHA"
      commit=$TARGET_SHA
    else
      log "$(<"$WORKDIR/err")"
      commit=$(tag_commit "$tag") || exit 1
      [[ -n "$commit" ]] || die "Unable to create tag $tag"
    fi
  fi
  if [[ "$commit" != "$TARGET_SHA" ]]; then
    log "Tag $tag already points to $commit, not $TARGET_SHA; it will not be moved"
    return 2
  fi

  write_notes "$notes" "$tag"
  if gh release create "$tag" --repo "$REPO" --verify-tag --latest=false \
    --title "$title" --notes-file "$notes" 2>"$WORKDIR/err"; then
    notice "Published release $tag for $IMAGE_REF"
    return 0
  fi
  log "$(<"$WORKDIR/err")"

  # Lost a race with a concurrent run: re-check what was published.
  state=$(release_state "$tag") || exit 1
  case "$state" in
    match) notice "Release $tag was published concurrently for $IMAGE_REF, nothing to do." && return 0 ;;
    mismatch) return 2 ;;
  esac
  die "Unable to create release $tag"
}

rc=0
publish "$PRIMARY_TAG" "$CONTAINER $IMAGE_VERSION" || rc=$?
[[ $rc -eq 0 ]] && exit 0
[[ $rc -eq 2 ]] || exit "$rc"

log "$PRIMARY_TAG is taken by another build, publishing this one as $REBUILD_TAG"
rc=0
publish "$REBUILD_TAG" "$CONTAINER $IMAGE_VERSION ($SHORT_DIGEST)" || rc=$?
[[ $rc -eq 0 ]] && exit 0
[[ $rc -eq 2 ]] && die "Both $PRIMARY_TAG and $REBUILD_TAG are taken by other builds; refusing to overwrite them"
exit "$rc"
