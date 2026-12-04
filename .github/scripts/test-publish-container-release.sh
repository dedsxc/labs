#!/usr/bin/env bash
# Isolated tests for publish-container-release.sh.
# A fake `gh` on PATH records every call and keeps releases/tags in a temp
# directory: no network access and no call to the real GitHub API.
#
# Usage: .github/scripts/test-publish-container-release.sh
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/publish-container-release.sh"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

SHA_A=1111111111111111111111111111111111111111
SHA_B=2222222222222222222222222222222222222222
DIGEST_A=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
DIGEST_B=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
DIGEST_C=sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc

# --- Fake gh ----------------------------------------------------------------
mkdir -p "$ROOT/bin"
cat >"$ROOT/bin/gh" <<'FAKE'
#!/usr/bin/env bash
# State layout: $GH_STATE/tags/<enc tag> holds a commit SHA,
# $GH_STATE/releases/<enc tag> holds a release body.
set -euo pipefail
printf '%q ' "$@" >>"$GH_STATE/calls"
printf '\n' >>"$GH_STATE/calls"
enc() { printf '%s' "${1//\//__}"; }
repo=""
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) repo=$2; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"

case "$1 $2" in
  "release view")
    f="$GH_STATE/releases/$(enc "$3")"
    if [[ ! -f "$f" ]]; then echo "release not found" >&2; exit 1; fi
    jq -n --arg t "$3" --rawfile b "$f" '{tagName: $t, targetCommitish: "main", body: $b, url: ("https://example.invalid/" + $t)}'
    ;;
  "release create")
    tag=$3
    [[ " ${args[*]} " == *" --verify-tag "* ]] || { echo "missing --verify-tag" >&2; exit 1; }
    [[ -f "$GH_STATE/tags/$(enc "$tag")" ]] || { echo "tag $tag doesn't exist" >&2; exit 1; }
    if [[ -n "${GH_RACE_BODY:-}" && ! -f "$GH_STATE/race-body-done" ]]; then
      touch "$GH_STATE/race-body-done"
      # One-shot: another run created the release between our checks and this call.
      printf '%s\n' "$GH_RACE_BODY" >"$GH_STATE/releases/$(enc "$tag")"
      echo "HTTP 422: Validation Failed (already_exists)" >&2
      exit 1
    fi
    [[ ! -f "$GH_STATE/releases/$(enc "$tag")" ]] || { echo "HTTP 422: already_exists" >&2; exit 1; }
    notes=""
    while [[ $# -gt 0 ]]; do
      [[ "$1" == --notes-file ]] && notes=$2
      shift
    done
    cp "$notes" "$GH_STATE/releases/$(enc "$tag")"
    ;;
  *)
    [[ "$1" == api ]] || { echo "unexpected gh call: $*" >&2; exit 99; }
    shift
    if [[ "$1" == --method && "$2" == POST && "$3" == */git/refs ]]; then
      ref="" sha=""
      shift 3
      while [[ $# -gt 0 ]]; do
        case "$1" in
          -f) case "$2" in ref=*) ref=${2#ref=} ;; sha=*) sha=${2#sha=} ;; esac; shift 2 ;;
          *) shift ;;
        esac
      done
      tag=${ref#refs/tags/}
      if [[ -n "${GH_RACE_TAG_SHA:-}" && ! -f "$GH_STATE/race-tag-done" ]]; then
        touch "$GH_STATE/race-tag-done"
        printf '%s\n' "$GH_RACE_TAG_SHA" >"$GH_STATE/tags/$(enc "$tag")"
      fi
      if [[ -f "$GH_STATE/tags/$(enc "$tag")" ]]; then
        echo "HTTP 422: Reference already exists" >&2; exit 1
      fi
      printf '%s\n' "$sha" >"$GH_STATE/tags/$(enc "$tag")"
      exit 0
    fi
    path=$1
    case "$path" in
      repos/*/git/ref/tags/*)
        tag=${path#repos/*/git/ref/tags/}
        f="$GH_STATE/tags/$(enc "$tag")"
        [[ -f "$f" ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
        json=$(jq -n --arg s "$(<"$f")" '{object: {type: "commit", sha: $s}}')
        ;;
      *) echo "unexpected gh api path: $path" >&2; exit 99 ;;
    esac
    if [[ "${2:-}" == --jq ]]; then jq -r "$3" <<<"$json"; else printf '%s\n' "$json"; fi
    ;;
esac
FAKE
chmod +x "$ROOT/bin/gh"

# --- Harness ----------------------------------------------------------------
PASS=0 FAIL=0 CURRENT=""
enc() { printf '%s' "${1//\//__}"; }

new_state() {
  export GH_STATE="$ROOT/state-$((PASS + FAIL))-$RANDOM"
  mkdir -p "$GH_STATE/tags" "$GH_STATE/releases"
  : >"$GH_STATE/calls"
  unset GH_RACE_BODY GH_RACE_TAG_SHA
}

# run CONTAINER VERSION DIGEST PLATFORMS SHA -> sets RC and OUT
run() {
  set +e
  OUT=$(env PATH="$ROOT/bin:$PATH" GITHUB_REPOSITORY=dedsxc/labs GH_TOKEN=fake \
    CONTAINER="$1" IMAGE_VERSION="$2" IMAGE_DIGEST="$3" IMAGE_PLATFORMS="$4" TARGET_SHA="$5" \
    bash "$SCRIPT" 2>&1)
  RC=$?
  set -e
}

seed_release() { # TAG SHA BODY
  printf '%s\n' "$2" >"$GH_STATE/tags/$(enc "$1")"
  printf '%s\n' "$3" >"$GH_STATE/releases/$(enc "$1")"
}

body_of() { cat "$GH_STATE/releases/$(enc "$1")"; }
tag_of() { cat "$GH_STATE/tags/$(enc "$1")"; }
creates() { grep -c '^release create' "$GH_STATE/calls" || true; }

check() { # DESCRIPTION COMMAND...
  if "${@:2}"; then return 0; fi
  FAIL=$((FAIL + 1))
  printf '  FAIL [%s] %s\n' "$CURRENT" "$1"
  printf '    output: %s\n' "${OUT//$'\n'/$'\n    '}"
}
t() { CURRENT=$1; new_state; }
done_case() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$CURRENT"; }
# Each case counts as failed once if any check failed.
finish() {
  local before=$1
  if [[ $FAIL -eq $before ]]; then done_case; fi
}

# --- Cases ------------------------------------------------------------------
b=$FAIL; t "happy path: creates namespaced release, latest=false, pinned ref"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "one create" test "$(creates)" -eq 1
check "tag at target sha" test "$(tag_of container/ollama/0.40.20 2>/dev/null)" = "$SHA_A"
check "--latest=false" grep -q -- '^release create container/ollama/0.40.20 .*--latest=false' "$GH_STATE/calls"
check "title" grep -qF -- '--title ollama\ 0.40.20' "$GH_STATE/calls"
check "pinned ref line" grep -qxF "ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_A" <(body_of container/ollama/0.40.20)
check "fenced block" grep -qxF '```text' <(body_of container/ollama/0.40.20)
check "platforms" grep -qF '`linux/amd64`' <(body_of container/ollama/0.40.20)
check "source commit" grep -qF "commit/$SHA_A" <(body_of container/ollama/0.40.20)
check "digest row" grep -qF "| Digest | \`$DIGEST_A\` |" <(body_of container/ollama/0.40.20)
check "no latest alias" bash -c '! grep -q ":latest" "$1"' _ "$GH_STATE/releases/$(enc container/ollama/0.40.20)"
finish "$b"

for d in "" "sha256:" "sha256:ABC" "${DIGEST_A}0" "md5:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "$DIGEST_A
x" "${DIGEST_A^^}"; do
  b=$FAIL; t "missing/invalid digest refused: '${d//$'\n'/\\n}'"
  run ollama 0.40.20 "$d" linux/amd64 "$SHA_A"
  check "non-zero exit" test "$RC" -ne 0
  check "no gh call" test ! -s "$GH_STATE/calls"
  finish "$b"
done

for v in main dev latest MAIN Latest master edge nightly canary ""; do
  b=$FAIL; t "moving alias skipped: '$v'"
  run codesandbox "$v" "$DIGEST_A" linux/amd64,linux/arm64 "$SHA_A"
  check "exit 0" test "$RC" -eq 0
  check "no gh call" test ! -s "$GH_STATE/calls"
  check "notice" grep -q 'moving alias' <<<"$OUT"
  finish "$b"
done

b=$FAIL; t "moving alias skipped even with an empty digest"
run squoosh dev "" linux/amd64,linux/arm64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "no gh call" test ! -s "$GH_STATE/calls"
finish "$b"

b=$FAIL; t "idempotent re-run: same tag, digest and commit is a no-op"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
before=$(body_of container/ollama/0.40.20)
: >"$GH_STATE/calls"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "no create" test "$(creates)" -eq 0
check "no edit/delete/POST" bash -c '! grep -qE "^(release (edit|delete|upload)|api --method)" "$1"' _ "$GH_STATE/calls"
check "body unchanged" test "$(body_of container/ollama/0.40.20)" = "$before"
finish "$b"

b=$FAIL; t "rebuild with a new digest gets a disambiguated release, original untouched"
run cnpg 18.7-standard-trixie "$DIGEST_A" linux/amd64 "$SHA_A"
before=$(body_of container/cnpg/18.7-standard-trixie)
run cnpg 18.7-standard-trixie "$DIGEST_B" linux/amd64 "$SHA_B"
check "exit 0" test "$RC" -eq 0
check "original body unchanged" test "$(body_of container/cnpg/18.7-standard-trixie)" = "$before"
check "original tag unchanged" test "$(tag_of container/cnpg/18.7-standard-trixie)" = "$SHA_A"
check "rebuild tag at new sha" test "$(tag_of container/cnpg/18.7-standard-trixie-bbbbbbbbbbbb 2>/dev/null)" = "$SHA_B"
check "rebuild pinned ref" grep -qxF "ghcr.io/dedsxc/cnpg:18.7-standard-trixie@$DIGEST_B" <(body_of container/cnpg/18.7-standard-trixie-bbbbbbbbbbbb 2>/dev/null)
check "latest=false" grep -q -- '^release create container/cnpg/18.7-standard-trixie-bbbbbbbbbbbb .*--latest=false' "$GH_STATE/calls"
: >"$GH_STATE/calls"
run cnpg 18.7-standard-trixie "$DIGEST_B" linux/amd64 "$SHA_B"
check "re-run of rebuild exit 0" test "$RC" -eq 0
check "re-run of rebuild no create" test "$(creates)" -eq 0
check "no edit" bash -c '! grep -qE "^release (edit|delete)" "$1"' _ "$GH_STATE/calls"
finish "$b"

b=$FAIL; t "same digest from a different commit is still the same image (no-op)"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
: >"$GH_STATE/calls"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_B"
check "exit 0" test "$RC" -eq 0
check "no create" test "$(creates)" -eq 0
finish "$b"

b=$FAIL; t "both primary and disambiguated tags taken: fail without overwrite"
seed_release container/cnpg/18.7 "$SHA_A" "ghcr.io/dedsxc/cnpg:18.7@$DIGEST_A"
seed_release container/cnpg/18.7-bbbbbbbbbbbb "$SHA_A" "tampered"
run cnpg 18.7 "$DIGEST_B" linux/amd64 "$SHA_B"
check "non-zero" test "$RC" -ne 0
check "no create" test "$(creates)" -eq 0
check "clear error" grep -q 'refusing to overwrite' <<<"$OUT"
check "primary unchanged" test "$(body_of container/cnpg/18.7)" = "ghcr.io/dedsxc/cnpg:18.7@$DIGEST_A"
check "rebuild unchanged" test "$(body_of container/cnpg/18.7-bbbbbbbbbbbb)" = "tampered"
finish "$b"

b=$FAIL; t "existing tag without release at another commit: never retagged, disambiguated"
printf '%s\n' "$SHA_A" >"$GH_STATE/tags/$(enc container/ollama/0.40.20)"
run ollama 0.40.20 "$DIGEST_C" linux/amd64 "$SHA_B"
check "exit 0" test "$RC" -eq 0
check "tag not moved" test "$(tag_of container/ollama/0.40.20)" = "$SHA_A"
check "no release on foreign tag" test ! -f "$GH_STATE/releases/$(enc container/ollama/0.40.20)"
check "disambiguated release" grep -qxF "ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_C" <(body_of container/ollama/0.40.20-cccccccccccc 2>/dev/null)
check "tag moved message" grep -q 'will not be moved' <<<"$OUT"
finish "$b"

b=$FAIL; t "existing tag without release at the same commit: release attached to it"
printf '%s\n' "$SHA_A" >"$GH_STATE/tags/$(enc container/ollama/0.40.20)"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "no tag POST" bash -c '! grep -q "^api --method POST" "$1"' _ "$GH_STATE/calls"
check "release on tag" grep -qxF "ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_A" <(body_of container/ollama/0.40.20 2>/dev/null)
finish "$b"

b=$FAIL; t "multi-platform index and disjoint tags across images and Helm charts"
seed_release cnpg-cluster-5.0.0 "$SHA_A" "helm chart release"
run debian-tools trixie-slim "$DIGEST_A" linux/amd64,linux/arm64 "$SHA_A"
check "debian-tools exit 0" test "$RC" -eq 0
run mem0-server 1.0.0 "$DIGEST_A" linux/amd64,linux/arm64 "$SHA_A"
check "mem0-server exit 0" test "$RC" -eq 0
run mem0-dashboard 1.0.0 "$DIGEST_B" linux/amd64 "$SHA_A"
check "mem0-dashboard exit 0" test "$RC" -eq 0
check "3 creates" test "$(creates)" -eq 3
check "platforms listed" grep -qF '`linux/amd64, linux/arm64`' <(body_of container/debian-tools/trixie-slim)
check "index digest" grep -qxF "ghcr.io/dedsxc/debian-tools:trixie-slim@$DIGEST_A" <(body_of container/debian-tools/trixie-slim)
check "same version, distinct images" test -f "$GH_STATE/releases/$(enc container/mem0-server/1.0.0)" -a -f "$GH_STATE/releases/$(enc container/mem0-dashboard/1.0.0)"
check "helm release untouched" test "$(body_of cnpg-cluster-5.0.0)" = "helm chart release"
check "all container tags namespaced" bash -c '! grep "^release create" "$1" | grep -qv "^release create container/"' _ "$GH_STATE/calls"
finish "$b"

b=$FAIL; t "race: concurrent run published the same digest first -> no-op"
export GH_RACE_BODY="ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_A"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "re-checked" test "$(grep -c '^release view container/ollama/0.40.20 ' "$GH_STATE/calls")" -eq 2
check "no disambiguated release" test ! -f "$GH_STATE/releases/$(enc container/ollama/0.40.20-aaaaaaaaaaaa)"
finish "$b"

b=$FAIL; t "race: concurrent run published another digest first -> disambiguated, no overwrite"
export GH_RACE_BODY="ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_B"
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "winner kept" test "$(body_of container/ollama/0.40.20)" = "$GH_RACE_BODY"
check "ours disambiguated" grep -qxF "ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_A" <(body_of container/ollama/0.40.20-aaaaaaaaaaaa 2>/dev/null)
finish "$b"

b=$FAIL; t "race: concurrent run created the tag at another commit -> not moved"
export GH_RACE_TAG_SHA=$SHA_B
run ollama 0.40.20 "$DIGEST_A" linux/amd64 "$SHA_A"
check "exit 0" test "$RC" -eq 0
check "tag kept" test "$(tag_of container/ollama/0.40.20)" = "$SHA_B"
check "ours disambiguated" test "$(tag_of container/ollama/0.40.20-aaaaaaaaaaaa 2>/dev/null)" = "$SHA_A"
check "no release on foreign tag" test ! -f "$GH_STATE/releases/$(enc container/ollama/0.40.20)"
finish "$b"

b=$FAIL; t "unexpected gh failure is fatal"
cat >"$ROOT/bin/gh-broken" <<'EOF'
#!/usr/bin/env bash
echo "HTTP 500: boom" >&2; exit 1
EOF
chmod +x "$ROOT/bin/gh-broken"
mkdir -p "$ROOT/broken"; ln -sf "$ROOT/bin/gh-broken" "$ROOT/broken/gh"
set +e
OUT=$(env PATH="$ROOT/broken:$PATH" GITHUB_REPOSITORY=dedsxc/labs CONTAINER=ollama IMAGE_VERSION=1.0.0 \
  IMAGE_DIGEST="$DIGEST_A" IMAGE_PLATFORMS=linux/amd64 TARGET_SHA="$SHA_A" bash "$SCRIPT" 2>&1)
RC=$?
set -e
check "non-zero" test "$RC" -ne 0
check "error message" grep -q 'Unable to query release' <<<"$OUT"
finish "$b"

bad_input() { # DESCRIPTION CONTAINER VERSION PLATFORMS SHA
  b=$FAIL; t "input rejected: $1"
  run "$2" "$3" "$DIGEST_A" "$4" "$5"
  check "non-zero" test "$RC" -ne 0
  check "no gh call" test ! -s "$GH_STATE/calls"
  finish "$b"
}
bad_input "empty container" "" 1.0.0 linux/amd64 "$SHA_A"
bad_input "container with space" "oll ama" 1.0.0 linux/amd64 "$SHA_A"
bad_input "container with slash" "../ollama" 1.0.0 linux/amd64 "$SHA_A"
bad_input "container with uppercase" "Ollama" 1.0.0 linux/amd64 "$SHA_A"
bad_input "container with command substitution" '$(touch /tmp/pwned)' 1.0.0 linux/amd64 "$SHA_A"
bad_input "container with newline" $'ollama\nx' 1.0.0 linux/amd64 "$SHA_A"
bad_input "version with space" ollama "1.0 .0" linux/amd64 "$SHA_A"
bad_input "version with newline" ollama $'1.0.0\n' linux/amd64 "$SHA_A"
bad_input "version with semicolon" ollama "1.0;rm" linux/amd64 "$SHA_A"
bad_input "version with slash" ollama "1/0" linux/amd64 "$SHA_A"
bad_input "version with backtick" ollama '1`id`' linux/amd64 "$SHA_A"
bad_input "version with double dot" ollama "1..0" linux/amd64 "$SHA_A"
bad_input "version starting with dot" ollama ".1" linux/amd64 "$SHA_A"
bad_input "version null" ollama "null" linux/amd64 "$SHA_A"
bad_input "empty platforms" ollama 1.0.0 "" "$SHA_A"
bad_input "platforms with space" ollama 1.0.0 "linux/amd64, linux/arm64" "$SHA_A"
bad_input "non-linux platform" ollama 1.0.0 "windows/amd64" "$SHA_A"
bad_input "short sha" ollama 1.0.0 linux/amd64 "abc123"
bad_input "empty sha" ollama 1.0.0 linux/amd64 ""

printf '\n%d cases passed, %d checks failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
