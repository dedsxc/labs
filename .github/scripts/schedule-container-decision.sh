#!/usr/bin/env bash
# Build/publish decision for one container of the scheduled release workflow.
#
# Usage:
#   schedule-container-decision.sh decide    writes build/publish/... to $GITHUB_OUTPUT
#   schedule-container-decision.sh persist   writes the release metadata JSON to $META_PATH
#
# decide inputs (environment variables):
#   CONTAINER            image name, the folder name under containers/
#   GITHUB_OUTPUT        step output file
#   GITHUB_RUN_ID        current workflow run id
#   TARGET_SHA           source commit of this run (github.sha)
#   GHCR_REGISTRY        default: ghcr.io
#   GHCR_REGISTRY_REPO   default: dedsxc
#   RESTORED_META_PATH   optional: metadata restored from an earlier attempt
#                        of this same run (absent on first attempts)
#   CI_BOT_TOKEN         token for the GitHub Packages API (only needed when no
#                        metadata is restored)
#
# decide outputs:
#   build=true|false     build and push the image
#   publish=true|false   publish the GitHub Release
#   version, platforms, image, and digest (restored metadata only)
#
# Semantics:
#   - Restored metadata (re-run of a run whose push succeeded but whose release
#     failed): build=false, publish=true with the persisted version/digest. The
#     image is never rebuilt or pushed again. The file must match this run id,
#     commit and container exactly, otherwise the script fails.
#   - Otherwise the highest non-pr tag in GHCR is compared to containers/<name>/VERSION:
#     equal -> build=false, publish=false (images pushed by earlier runs are
#     never backfilled); different -> build=true, publish=true.
#   - GHCR lookup: HTTP 404 or no non-pr tag means "nothing published yet". Any
#     curl error, other HTTP status or non-array JSON fails the step: an
#     unreadable registry is never treated as an empty one.
#
# persist inputs: CONTAINER IMAGE_VERSION IMAGE_DIGEST IMAGE_PLATFORMS
#   IMAGE_REGISTRY IMAGE_NAMESPACE TARGET_SHA GITHUB_RUN_ID META_PATH
set -euo pipefail

notice() { printf '::notice::%s\n' "$*" >&2; }
die() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

CONTAINER_RE='^[a-z0-9]+([._-][a-z0-9]+)*$'
VERSION_RE='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
DIGEST_RE='^sha256:[0-9a-f]{64}$'
PLATFORMS_RE='^linux/[a-z0-9]+(/[a-z0-9]+)?(,linux/[a-z0-9]+(/[a-z0-9]+)?)*$'
SHA_RE='^[0-9a-f]{40}$'
RUN_ID_RE='^[0-9]+$'
REGISTRY_RE='^[a-z0-9.-]+(:[0-9]+)?$'

valid_version() { [[ "$1" =~ $VERSION_RE && "${1,,}" != null ]]; }

WORKDIR=$(mktemp -d)
trap 'rm -rf "$WORKDIR"' EXIT

# --- persist -----------------------------------------------------------------
persist() {
  local container=${CONTAINER-} version=${IMAGE_VERSION-} digest=${IMAGE_DIGEST-}
  local platforms=${IMAGE_PLATFORMS-} registry=${IMAGE_REGISTRY-} namespace=${IMAGE_NAMESPACE-}
  local sha=${TARGET_SHA-} run_id=${GITHUB_RUN_ID-} path=${META_PATH-}

  [[ "$container" =~ $CONTAINER_RE ]] || die "Invalid container name: '$container'"
  valid_version "$version" || die "Invalid image version: '$version'"
  [[ "$digest" =~ $DIGEST_RE ]] || die "Invalid or missing image digest '$digest': nothing to persist"
  [[ "$platforms" =~ $PLATFORMS_RE ]] || die "Invalid platforms: '$platforms'"
  [[ "$registry" =~ $REGISTRY_RE ]] || die "Invalid registry: '$registry'"
  [[ "$namespace" =~ $CONTAINER_RE ]] || die "Invalid namespace: '$namespace'"
  [[ "$sha" =~ $SHA_RE ]] || die "Invalid target commit SHA: '$sha'"
  [[ "$run_id" =~ $RUN_ID_RE ]] || die "Invalid run id: '$run_id'"
  [[ -n "$path" ]] || die "META_PATH is required"
  [[ ! -e "$path" ]] || die "$path already exists, refusing to overwrite it"

  jq -n --arg container "$container" --arg version "$version" --arg digest "$digest" \
    --arg platforms "$platforms" --arg registry "$registry" --arg namespace "$namespace" \
    --arg target_sha "$sha" --arg run_id "$run_id" \
    '{container: $container, version: $version, digest: $digest, platforms: $platforms,
      image: ($registry + "/" + $namespace + "/" + $container),
      registry: $registry, namespace: $namespace, target_sha: $target_sha, run_id: $run_id}' \
    >"$path"
  notice "Persisted release metadata for $registry/$namespace/$container:$version@$digest"
}

# --- decide ------------------------------------------------------------------

# Prints the highest non-pr tag published in GHCR, or nothing when the package
# has no published version yet. Fails on any other outcome.
current_ghcr_version() {
  local body="$WORKDIR/body" headers="$WORKDIR/headers" status rc=0
  [[ -n "${CI_BOT_TOKEN-}" ]] || die "CI_BOT_TOKEN is empty: unable to query GHCR versions of $CONTAINER"

  # The token goes through a header file so it never shows up in argv or logs.
  (
    umask 077
    printf 'Authorization: Bearer %s\n' "$CI_BOT_TOKEN" >"$headers"
  )
  status=$(curl -sS -L --retry 3 --max-time 60 -o "$body" -w '%{http_code}' \
    -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "@$headers" \
    "https://api.github.com/user/packages/container/$CONTAINER/versions") || rc=$?
  rm -f "$headers"
  [[ $rc -eq 0 ]] || die "GHCR version lookup for $CONTAINER failed (curl exit code $rc)"

  case "$status" in
    404)
      printf '::notice::%s\n' "Package $CONTAINER does not exist in GHCR yet" >&2
      return 0
      ;;
    200) ;;
    *)
      die "GHCR version lookup for $CONTAINER failed with HTTP ${status:-<none>}: $(jq -r '.message? // empty' "$body" 2>/dev/null | head -c 200)"
      ;;
  esac

  jq -e 'type == "array"' "$body" >/dev/null 2>&1 ||
    die "GHCR version lookup for $CONTAINER returned HTTP 200 with a body that is not a JSON array"
  jq -r '.[] | (.metadata.container.tags // [])[] | select(startswith("pr") | not)' "$body" >"$WORKDIR/tags" ||
    die "GHCR version lookup for $CONTAINER returned unexpected JSON"
  sort -V "$WORKDIR/tags" | tail -n1
}

decide() {
  local registry=${GHCR_REGISTRY:-ghcr.io} namespace=${GHCR_REGISTRY_REPO:-dedsxc}
  local run_id=${GITHUB_RUN_ID-} sha=${TARGET_SHA-} meta=${RESTORED_META_PATH-}
  local image upstream_version current_version platforms

  [[ "${CONTAINER-}" =~ $CONTAINER_RE ]] || die "Invalid container name: '${CONTAINER-}'"
  [[ -n "${GITHUB_OUTPUT-}" ]] || die "GITHUB_OUTPUT is required"
  [[ "$run_id" =~ $RUN_ID_RE ]] || die "Invalid run id: '$run_id'"
  [[ "$sha" =~ $SHA_RE ]] || die "Invalid target commit SHA: '$sha'"
  image="$registry/$namespace/$CONTAINER"

  if [[ -n "$meta" && -e "$meta" ]]; then
    local m_version m_digest m_platforms
    jq -e --arg run_id "$run_id" --arg sha "$sha" --arg container "$CONTAINER" \
      --arg registry "$registry" --arg namespace "$namespace" --arg image "$image" \
      'type == "object" and .run_id == $run_id and .target_sha == $sha
        and .container == $container and .registry == $registry
        and .namespace == $namespace and .image == $image
        and (.version | type == "string") and (.digest | type == "string")
        and (.platforms | type == "string")' "$meta" >/dev/null 2>&1 ||
      die "Restored release metadata $meta is corrupt or does not belong to run $run_id, commit $sha and image $image"
    m_version=$(jq -r .version "$meta")
    m_digest=$(jq -r .digest "$meta")
    m_platforms=$(jq -r .platforms "$meta")
    valid_version "$m_version" || die "Restored release metadata has an invalid version: '$m_version'"
    [[ "$m_digest" =~ $DIGEST_RE ]] || die "Restored release metadata has an invalid digest: '$m_digest'"
    [[ "$m_platforms" =~ $PLATFORMS_RE ]] || die "Restored release metadata has invalid platforms: '$m_platforms'"

    notice "Resuming GitHub Release of $image:$m_version@$m_digest from the metadata persisted by an earlier attempt of run $run_id; the image is not pushed again."
    {
      echo "build=false"
      echo "publish=true"
      echo "version=$m_version"
      echo "digest=$m_digest"
      echo "platforms=$m_platforms"
      echo "image=$image"
    } >>"$GITHUB_OUTPUT"
    return 0
  fi

  upstream_version=$("./containers/$CONTAINER/VERSION") || die "containers/$CONTAINER/VERSION failed"
  current_version=$(current_ghcr_version) || exit 1

  if [[ "$upstream_version" == "$current_version" ]]; then
    echo "$CONTAINER is up to date version: $current_version"
    if [[ "${GITHUB_RUN_ATTEMPT:-1}" != 1 ]]; then
      printf '::warning::%s\n' "Re-run attempt ${GITHUB_RUN_ATTEMPT}: no release metadata restored for $CONTAINER, so no GitHub Release is published for $image:$current_version (it was not pushed by this run, or its metadata upload failed)." >&2
    fi
    {
      echo "build=false"
      echo "publish=false"
    } >>"$GITHUB_OUTPUT"
    return 0
  fi

  valid_version "$upstream_version" ||
    die "Invalid tag '$upstream_version' printed by containers/$CONTAINER/VERSION"
  platforms=$(tr -d '[:space:]' <"containers/$CONTAINER/PLATFORM")
  [[ "$platforms" =~ $PLATFORMS_RE ]] ||
    die "Expected comma-separated Linux platforms in containers/$CONTAINER/PLATFORM"

  echo -e "\e[32m[+] New version for $CONTAINER found: $upstream_version (GHCR: ${current_version:-none})\e[0m"
  {
    echo "build=true"
    echo "publish=true"
    echo "version=$upstream_version"
    echo "platforms=$platforms"
    echo "image=$image"
  } >>"$GITHUB_OUTPUT"
}

case "${1-}" in
  decide) decide ;;
  persist) persist ;;
  *) die "Usage: $0 decide|persist" ;;
esac
