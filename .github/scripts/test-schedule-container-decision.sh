#!/usr/bin/env bash
# Isolated tests for schedule-container-decision.sh and its wiring in
# release-containers-schedule.yaml.
# A fake `curl` on PATH serves canned GHCR responses and a fake `gh` (for the
# end-to-end retry flow) keeps releases/tags in a temp directory: no network
# access and no call to the real GitHub API.
#
# Usage: .github/scripts/test-schedule-container-decision.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/schedule-container-decision.sh"
PUBLISH="$HERE/publish-container-release.sh"
WORKFLOW="$HERE/../workflows/release-containers-schedule.yaml"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

RUN_ID=987654321
SHA_A=1111111111111111111111111111111111111111
SHA_B=2222222222222222222222222222222222222222
DIGEST_A=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
TOKEN=ghp_FAKEtokenForTests0123456789

# --- Fake curl --------------------------------------------------------------
# MOCK_STATUS: HTTP status printed by -w, MOCK_BODY: file written to -o,
# MOCK_RC: exit code (simulates network errors). Every argv is recorded.
mkdir -p "$ROOT/bin"
cat >"$ROOT/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%q ' "$@" >>"$STATE/curl-calls"
printf '\n' >>"$STATE/curl-calls"
out="" fmt="" auth=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -w) fmt=$2; shift 2 ;;
    -H) [[ "$2" == @* ]] && auth=$(<"${2#@}"); shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' "$auth" >"$STATE/curl-auth"
if [[ "${MOCK_RC:-0}" -ne 0 ]]; then
  echo "curl: (6) Could not resolve host: api.github.com" >&2
  exit "$MOCK_RC"
fi
[[ -n "$out" ]] && cp "$MOCK_BODY" "$out"
[[ "$fmt" == '%{http_code}' ]] && printf '%s' "$MOCK_STATUS"
exit 0
FAKE
chmod +x "$ROOT/bin/curl"

# --- Fake gh (minimal subset used by publish-container-release.sh) -----------
cat >"$ROOT/bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%q ' "$@" >>"$STATE/gh-calls"
printf '\n' >>"$STATE/gh-calls"
enc() { printf '%s' "${1//\//__}"; }
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in --repo) shift 2 ;; *) args+=("$1"); shift ;; esac
done
set -- "${args[@]}"
case "$1 $2" in
  "release view")
    f="$STATE/releases/$(enc "$3")"
    [[ -f "$f" ]] || { echo "release not found" >&2; exit 1; }
    jq -n --arg t "$3" --rawfile b "$f" '{tagName: $t, body: $b, url: ("https://example.invalid/" + $t)}'
    ;;
  "release create")
    if [[ -n "${GH_FAIL_CREATE:-}" ]]; then echo "HTTP 502: Bad Gateway" >&2; exit 1; fi
    tag=$3 notes=""
    while [[ $# -gt 0 ]]; do [[ "$1" == --notes-file ]] && notes=$2; shift; done
    cp "$notes" "$STATE/releases/$(enc "$tag")"
    ;;
  "api --method")
    shift 3
    ref="" sha=""
    while [[ $# -gt 0 ]]; do
      case "$1" in -f) case "$2" in ref=*) ref=${2#ref=} ;; sha=*) sha=${2#sha=} ;; esac; shift 2 ;; *) shift ;; esac
    done
    tag=${ref#refs/tags/}
    [[ ! -f "$STATE/tags/$(enc "$tag")" ]] || { echo "HTTP 422: Reference already exists" >&2; exit 1; }
    printf '%s\n' "$sha" >"$STATE/tags/$(enc "$tag")"
    ;;
  *)
    path=$2
    tag=${path#repos/*/git/ref/tags/}
    f="$STATE/tags/$(enc "$tag")"
    [[ -f "$f" ]] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    jq -n --arg s "$(<"$f")" '{object: {type: "commit", sha: $s}}' | jq -r "$4"
    ;;
esac
FAKE
chmod +x "$ROOT/bin/gh"

# --- Fake workspace ---------------------------------------------------------
WS="$ROOT/ws"
mkdir -p "$WS/containers/ollama" "$WS/containers/debian-tools"
printf '#!/usr/bin/env bash\nprintf "%%s" "0.40.20"\n' >"$WS/containers/ollama/VERSION"
printf 'linux/amd64' >"$WS/containers/ollama/PLATFORM"
printf '#!/usr/bin/env bash\nprintf "%%s" "trixie-slim"\n' >"$WS/containers/debian-tools/VERSION"
printf 'linux/amd64,\nlinux/arm64\n' >"$WS/containers/debian-tools/PLATFORM"
chmod +x "$WS/containers/"*/VERSION

# --- Harness ----------------------------------------------------------------
PASS=0 FAIL=0 CURRENT=""

new_state() {
  export STATE="$ROOT/state-$((PASS + FAIL))-$RANDOM"
  mkdir -p "$STATE/tags" "$STATE/releases"
  : >"$STATE/curl-calls"
  : >"$STATE/gh-calls"
  : >"$STATE/output"
  export MOCK_STATUS=200 MOCK_RC=0 MOCK_BODY="$STATE/body"
  printf '[]' >"$MOCK_BODY"
  META="$STATE/none/release-meta.json"
  ATTEMPT=1
}

body() { printf '%s' "$1" >"$MOCK_BODY"; }
tags_body() { # TAG... -> one package version per tag, plus an untagged one
  local t json='[{"metadata":{"container":{"tags":[]}}}'
  for t in "$@"; do json+=",{\"metadata\":{\"container\":{\"tags\":[\"$t\"]}}}"; done
  body "$json]"
}

# decide CONTAINER [SHA] [RUN_ID] -> sets RC and OUT, outputs in $STATE/output
decide() {
  set +e
  OUT=$(cd "$WS" && env PATH="$ROOT/bin:$PATH" GITHUB_OUTPUT="$STATE/output" \
    GITHUB_RUN_ID="${3:-$RUN_ID}" GITHUB_RUN_ATTEMPT="$ATTEMPT" TARGET_SHA="${2:-$SHA_A}" \
    GHCR_REGISTRY=ghcr.io GHCR_REGISTRY_REPO=dedsxc CI_BOT_TOKEN="${TOKEN_OVERRIDE-$TOKEN}" \
    CONTAINER="$1" RESTORED_META_PATH="$META" bash "$SCRIPT" decide 2>&1)
  RC=$?
  set -e
}

# persist CONTAINER VERSION DIGEST PLATFORMS PATH -> sets RC and OUT
persist() {
  set +e
  OUT=$(env CONTAINER="$1" IMAGE_VERSION="$2" IMAGE_DIGEST="$3" IMAGE_PLATFORMS="$4" \
    IMAGE_REGISTRY=ghcr.io IMAGE_NAMESPACE=dedsxc TARGET_SHA="$SHA_A" GITHUB_RUN_ID="$RUN_ID" \
    META_PATH="$5" bash "$SCRIPT" persist 2>&1)
  RC=$?
  set -e
}

output() { grep -E "^$1=" "$STATE/output" | tail -n1 | cut -d= -f2-; }
curl_calls() { wc -l <"$STATE/curl-calls" | tr -d ' '; }

check() { # DESCRIPTION COMMAND...
  if "${@:2}"; then return 0; fi
  FAIL=$((FAIL + 1))
  printf '  FAIL [%s] %s\n' "$CURRENT" "$1"
  printf '    output: %s\n' "${OUT//$'\n'/$'\n    '}"
}
t() { CURRENT=$1; new_state; }
finish() { [[ $FAIL -eq $1 ]] && PASS=$((PASS + 1)) && printf 'ok   %s\n' "$CURRENT"; return 0; }

no_token_leak() {
  ! grep -qF "$TOKEN" <<<"$OUT" && ! grep -qF "$TOKEN" "$STATE/curl-calls" && ! grep -qF "$TOKEN" "$STATE/output"
}

expect_fail() { # GREP_PATTERN
  check "non-zero exit" test "$RC" -ne 0
  check "no build=true" bash -c '! grep -q "^build=true" "$1"' _ "$STATE/output"
  check "no publish=true" bash -c '! grep -q "^publish=true" "$1"' _ "$STATE/output"
  check "::error:: message" grep -q '::error::' <<<"$OUT"
  [[ -z "${1-}" ]] || check "error mentions '$1'" grep -q -- "$1" <<<"$OUT"
  check "token not leaked" no_token_leak
}

write_meta() { # JSON
  META="$STATE/restored/release-meta.json"
  mkdir -p "${META%/*}"
  printf '%s' "$1" >"$META"
}
good_meta() { # [field=value ...] jq assignments applied on a valid file
  local json
  json=$(jq -n --arg run_id "$RUN_ID" --arg sha "$SHA_A" --arg digest "$DIGEST_A" \
    '{container: "ollama", version: "0.40.20", digest: $digest, platforms: "linux/amd64",
      image: "ghcr.io/dedsxc/ollama", registry: "ghcr.io", namespace: "dedsxc",
      target_sha: $sha, run_id: $run_id}')
  [[ -z "${1-}" ]] || json=$(jq "$1" <<<"$json")
  write_meta "$json"
}

# --- GHCR lookup ------------------------------------------------------------
b=$FAIL; t "HTTP 200, GHCR already has the upstream version -> no build, no publish (no backfill)"
tags_body 0.40.10 0.40.20 pr-12
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=false" test "$(output build)" = false
check "publish=false" test "$(output publish)" = false
check "one GHCR call" test "$(curl_calls)" -eq 1
check "token sent via header file" grep -qxF "Authorization: Bearer $TOKEN" "$STATE/curl-auth"
check "token not leaked" no_token_leak
finish "$b"

b=$FAIL; t "HTTP 200, only older tags -> build and publish"
tags_body 0.40.9 0.40.10 0.40.19
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
check "publish=true" test "$(output publish)" = true
check "version" test "$(output version)" = 0.40.20
check "platforms" test "$(output platforms)" = linux/amd64
check "image" test "$(output image)" = ghcr.io/dedsxc/ollama
check "no digest output" test -z "$(output digest)"
finish "$b"

b=$FAIL; t "HTTP 200, multi-platform PLATFORM file is normalized"
tags_body bookworm-slim
decide debian-tools
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
check "platforms" test "$(output platforms)" = linux/amd64,linux/arm64
finish "$b"

b=$FAIL; t "HTTP 200, empty array -> build and publish"
body '[]'
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
check "publish=true" test "$(output publish)" = true
finish "$b"

b=$FAIL; t "HTTP 200, only pr-* tags -> build and publish"
tags_body pr-1 pr-415 pr0.40.20
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
check "publish=true" test "$(output publish)" = true
finish "$b"

b=$FAIL; t "HTTP 200, versions without metadata.container.tags -> build and publish"
body '[{"id":1},{"metadata":{"container":{}}}]'
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
finish "$b"

b=$FAIL; t "HTTP 404, package not in GHCR yet -> build and publish"
export MOCK_STATUS=404
body '{"message":"Package not found."}'
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
check "publish=true" test "$(output publish)" = true
finish "$b"

for s in 401 403 429 500 502 301 000; do
  b=$FAIL; t "HTTP $s fails loudly"
  export MOCK_STATUS=$s
  body '{"message":"Bad credentials"}'
  decide ollama
  expect_fail "HTTP $s"
  finish "$b"
done

b=$FAIL; t "network failure (curl exit 6) fails loudly"
export MOCK_RC=6
decide ollama
expect_fail "curl exit code 6"
finish "$b"

for j in 'not json' '{"message":"error"}' '"string"' 'null' '' '[{"metadata":{"container":{"tags":"0.40.20"}}}]'; do
  b=$FAIL; t "HTTP 200 with invalid or unexpected JSON fails: '$j'"
  body "$j"
  decide ollama
  expect_fail ""
  finish "$b"
done

b=$FAIL; t "missing CI_BOT_TOKEN fails without calling GHCR"
TOKEN_OVERRIDE="" decide ollama
expect_fail "CI_BOT_TOKEN"
check "no GHCR call" test "$(curl_calls)" -eq 0
finish "$b"

b=$FAIL; t "invalid upstream version fails"
printf '#!/usr/bin/env bash\nprintf null\n' >"$WS/containers/ollama/VERSION.bad"
mv "$WS/containers/ollama/VERSION" "$WS/containers/ollama/VERSION.good"
mv "$WS/containers/ollama/VERSION.bad" "$WS/containers/ollama/VERSION"
chmod +x "$WS/containers/ollama/VERSION"
decide ollama
expect_fail "Invalid tag"
mv "$WS/containers/ollama/VERSION.good" "$WS/containers/ollama/VERSION"
finish "$b"

b=$FAIL; t "re-run attempt without restored metadata and up-to-date GHCR -> no publish, warning"
ATTEMPT=2
tags_body 0.40.20
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=false" test "$(output build)" = false
check "publish=false" test "$(output publish)" = false
check "warning" grep -q '::warning::' <<<"$OUT"
finish "$b"

b=$FAIL; t "re-run attempt without restored metadata, push never happened -> build and publish"
ATTEMPT=2
tags_body 0.40.19
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=true" test "$(output build)" = true
check "publish=true" test "$(output publish)" = true
finish "$b"

# --- Restored metadata ------------------------------------------------------
b=$FAIL; t "restored metadata from the same run -> publish only, GHCR not queried"
ATTEMPT=2
good_meta
tags_body 0.40.20
decide ollama
check "exit 0" test "$RC" -eq 0
check "build=false" test "$(output build)" = false
check "publish=true" test "$(output publish)" = true
check "version" test "$(output version)" = 0.40.20
check "digest" test "$(output digest)" = "$DIGEST_A"
check "platforms" test "$(output platforms)" = linux/amd64
check "image" test "$(output image)" = ghcr.io/dedsxc/ollama
check "curl not called" test "$(curl_calls)" -eq 0
check "resume notice" grep -q 'Resuming GitHub Release' <<<"$OUT"
finish "$b"

restored_bad() { # DESCRIPTION JQ_FILTER|RAW_JSON [CONTAINER] [SHA] [RUN_ID]
  b=$FAIL; t "restored metadata rejected: $1"
  ATTEMPT=2
  if [[ "$2" == raw:* ]]; then write_meta "${2#raw:}"; else good_meta "$2"; fi
  decide "${3:-ollama}" "${4:-$SHA_A}" "${5:-$RUN_ID}"
  expect_fail "metadata"
  check "curl not called" test "$(curl_calls)" -eq 0
  finish "$b"
}
restored_bad "mismatched run_id" '.run_id = "123"'
restored_bad "numeric run_id" ".run_id = $RUN_ID"
restored_bad "run_id of another run (env side)" '.' ollama "$SHA_A" 111
restored_bad "mismatched target_sha" ".target_sha = \"$SHA_B\""
restored_bad "commit of another run (env side)" '.' ollama "$SHA_B"
restored_bad "mismatched container" '.container = "debian-tools"'
restored_bad "file of another container" '.' debian-tools
restored_bad "mismatched image" '.image = "ghcr.io/evil/ollama"'
restored_bad "mismatched registry" '.registry = "docker.io"'
restored_bad "mismatched namespace" '.namespace = "evil"'
restored_bad "missing digest" 'del(.digest)'
restored_bad "empty digest" '.digest = ""'
restored_bad "short digest" '.digest = "sha256:abc"'
restored_bad "uppercase digest" ".digest = \"${DIGEST_A^^}\""
restored_bad "invalid version" '.version = "1.0;rm"'
restored_bad "null version" '.version = "null"'
restored_bad "missing version" 'del(.version)'
restored_bad "invalid platforms" '.platforms = "windows/amd64"'
restored_bad "corrupt JSON" 'raw:{"container":"ollama",'
restored_bad "empty file" 'raw:'
restored_bad "JSON array" 'raw:[]'

# --- persist ----------------------------------------------------------------
b=$FAIL; t "persist writes the metadata consumed by decide"
persist ollama 0.40.20 "$DIGEST_A" linux/amd64 "$STATE/meta.json"
check "exit 0" test "$RC" -eq 0
check "fields" jq -e --arg d "$DIGEST_A" --arg s "$SHA_A" --arg r "$RUN_ID" \
  '.container == "ollama" and .version == "0.40.20" and .digest == $d and .platforms == "linux/amd64"
   and .image == "ghcr.io/dedsxc/ollama" and .registry == "ghcr.io" and .namespace == "dedsxc"
   and .target_sha == $s and .run_id == $r' "$STATE/meta.json" >/dev/null
persist ollama 0.40.20 "$DIGEST_A" linux/amd64 "$STATE/meta.json"
check "refuses to overwrite" test "$RC" -ne 0
finish "$b"

for d in "" "sha256:" "md5:abc"; do
  b=$FAIL; t "persist refuses invalid digest '$d'"
  persist ollama 0.40.20 "$d" linux/amd64 "$STATE/meta.json"
  check "non-zero" test "$RC" -ne 0
  check "no file" test ! -e "$STATE/meta.json"
  finish "$b"
done

# --- End-to-end retry flow --------------------------------------------------
publish_release() { # reads outputs of the last decide, like the workflow step
  set +e
  OUT=$(env PATH="$ROOT/bin:$PATH" GITHUB_REPOSITORY=dedsxc/labs GH_TOKEN=fake \
    CONTAINER=ollama IMAGE_VERSION="$(output version)" IMAGE_DIGEST="${1:-$(output digest)}" \
    IMAGE_PLATFORMS="$(output platforms)" IMAGE_REGISTRY=ghcr.io IMAGE_NAMESPACE=dedsxc \
    TARGET_SHA="$SHA_A" bash "$PUBLISH" 2>&1)
  RC=$?
  set -e
}

b=$FAIL; t "end-to-end: push ok + release failed, re-run publishes pinned digest without pushing"
# Attempt 1: new version, build, push (digest from build-push-action), persist, release fails.
tags_body 0.40.19
decide ollama
check "attempt 1 build=true" test "$(output build)" = true
mkdir -p "$STATE/artifact"
persist ollama "$(output version)" "$DIGEST_A" "$(output platforms)" "$STATE/artifact/release-meta.json"
check "attempt 1 persisted" test "$RC" -eq 0 -a -f "$STATE/artifact/release-meta.json"
export GH_FAIL_CREATE=1
publish_release "$DIGEST_A"
unset GH_FAIL_CREATE
check "attempt 1 release failed" test "$RC" -ne 0
check "attempt 1 no release" test -z "$(ls "$STATE/releases")"
# The push succeeded: GHCR now has the version.
tags_body 0.40.19 0.40.20
# Attempt 2: download-artifact restores the file; decide must not rebuild.
ATTEMPT=2
: >"$STATE/output" && : >"$STATE/curl-calls"
META="$STATE/artifact/release-meta.json"
decide ollama
check "attempt 2 exit 0" test "$RC" -eq 0
check "attempt 2 build=false (no push)" test "$(output build)" = false
check "attempt 2 publish=true" test "$(output publish)" = true
check "attempt 2 GHCR not queried" test "$(curl_calls)" -eq 0
publish_release
check "attempt 2 release created" test "$RC" -eq 0
check "attempt 2 pinned ref" grep -qxF "ghcr.io/dedsxc/ollama:0.40.20@$DIGEST_A" "$STATE/releases/container__ollama__0.40.20"
check "attempt 2 tag at target" grep -qxF "$SHA_A" "$STATE/tags/container__ollama__0.40.20"
# Attempt 3: same artifact again, release already there -> no-op.
ATTEMPT=3
: >"$STATE/output" && : >"$STATE/gh-calls"
before=$(cat "$STATE/releases/container__ollama__0.40.20")
decide ollama
check "attempt 3 build=false" test "$(output build)" = false
check "attempt 3 publish=true" test "$(output publish)" = true
publish_release
check "attempt 3 exit 0" test "$RC" -eq 0
check "attempt 3 no create" bash -c '! grep -q "^release create" "$1"' _ "$STATE/gh-calls"
check "attempt 3 no tag POST" bash -c '! grep -q "^api --method" "$1"' _ "$STATE/gh-calls"
check "attempt 3 body unchanged" test "$(cat "$STATE/releases/container__ollama__0.40.20")" = "$before"
check "attempt 3 still one release" test "$(ls "$STATE/releases" | wc -l)" -eq 1
finish "$b"

b=$FAIL; t "end-to-end: next run (new run id) never backfills an image pushed earlier"
tags_body 0.40.20
decide ollama "$SHA_B" 111222333
check "exit 0" test "$RC" -eq 0
check "build=false" test "$(output build)" = false
check "publish=false" test "$(output publish)" = false
check "no gh call" test ! -s "$STATE/gh-calls"
finish "$b"

# --- Workflow wiring --------------------------------------------------------
b=$FAIL; CURRENT="workflow wiring of release-containers-schedule.yaml"
OUT="see $WORKFLOW"
# Steps of the workflow are "      - name: ..." blocks (6-space indent).
wf_names() { awk '/^      - name: /{sub(/^      - name: /, ""); print}' "$WORKFLOW"; }
idx() { wf_names | grep -nxF -- "$1" | cut -d: -f1; }
block() { # STEP_NAME -> prints the step block
  awk -v n="      - name: $1" '$0 == n {on=1; print; next} /^      - name: / {on=0} on' "$WORKFLOW"
}
has() { block "$1" | grep -qxF -- "$2"; } # STEP_NAME EXACT_LINE
UP="Upload release metadata" DL="Restore release metadata from an earlier attempt"
PUB="Publish GitHub Release" META_STEP="Check for a new version" PERSIST="Persist release metadata"
check "steps found" test -n "$(idx "$UP")" -a -n "$(idx "$DL")" -a -n "$(idx "$PUB")" -a -n "$(idx "$PERSIST")"
check "upload pinned by SHA" has "$UP" "        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2"
check "upload overwrite false" has "$UP" "          overwrite: false"
check "upload name" has "$UP" '          name: container-release-meta-${{ matrix.container }}'
check "upload path" has "$UP" '          path: ${{ runner.temp }}/release-meta.json'
check "upload retention" has "$UP" "          retention-days: 7"
check "upload gated on build" has "$UP" "        if: steps.meta.outputs.build == 'true'"
check "build before persist" test "$(idx Build-Push)" -lt "$(idx "$PERSIST")"
check "persist before upload" test "$(idx "$PERSIST")" -lt "$(idx "$UP")"
check "upload before publish" test "$(idx "$UP")" -lt "$(idx "$PUB")"
check "persist gated on build" has "$PERSIST" "        if: steps.meta.outputs.build == 'true'"
check "persist digest from build" has "$PERSIST" '          IMAGE_DIGEST: ${{ steps.build.outputs.digest }}'
check "download pinned by SHA" has "$DL" "        uses: actions/download-artifact@9000827ccba6bdab643e8b6fd33ac0654aef8333 # v8.0.2"
check "download gated on re-run" has "$DL" "        if: github.run_attempt > 1"
check "download soft-fails" has "$DL" "        continue-on-error: true"
check "download name" has "$DL" '          name: container-release-meta-${{ matrix.container }}'
check "download path" has "$DL" '          path: ${{ runner.temp }}/restored-release-meta'
check "download same run (no run-id/token)" bash -c '! grep -qE "run-id|github-token" <<<"$1"' _ "$(block "$DL")"
check "download before decision" test "$(idx "$DL")" -lt "$(idx "$META_STEP")"
check "decision uses restored path" has "$META_STEP" '          RESTORED_META_PATH: ${{ runner.temp }}/restored-release-meta/release-meta.json'
check "decision uses script" has "$META_STEP" "        run: bash .github/scripts/schedule-container-decision.sh decide"
check "publish gated on publish" has "$PUB" "        if: steps.meta.outputs.publish == 'true'"
check "publish digest fallback" has "$PUB" '          IMAGE_DIGEST: ${{ steps.build.outputs.digest || steps.meta.outputs.digest }}'
for s in "Set up Docker Buildx" "Configure Docker" Build-Push; do
  check "$s gated on build" has "$s" "        if: steps.meta.outputs.build == 'true'"
done
check "QEMU gated on build" bash -c 'grep -q "if: steps.meta.outputs.build == .true. &&" <<<"$1"' _ "$(block "Set up QEMU")"
check "no '|| true' in workflow" bash -c '! grep -qF "|| true" "$1"' _ "$WORKFLOW"
check "no '|| true' in decision script" bash -c '! grep -qF "|| true" "$1"' _ "$SCRIPT"
check "no set -x in decision script" bash -c '! grep -qE "set -[a-z]*x" "$1"' _ "$SCRIPT"
finish "$b"

printf '\n%d cases passed, %d checks failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
